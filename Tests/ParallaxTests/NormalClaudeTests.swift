import AppKit
import XCTest
@testable import Parallax

/// Carries in whatever a test wants, and tells it when that starts and whether it was asked to stop.
private final class GatedSync: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let gate = SyncGate()
    private let lock = NSLock()
    private var calls: [(target: String, stopped: Bool)] = []
    var targets: [String] { lock.withLock { calls.map(\.target) } }
    var stopped: [Bool] { lock.withLock { calls.map(\.stopped) } }

    func sync(_ target: ClaudeChats.SpaceFolders) -> ClaudeChats.SyncResult {
        started.signal()
        gate.wait()
        let stopped = Task.isCancelled
        lock.withLock { calls.append((target.name, stopped)) }
        return .init(stopped: stopped)
    }

    func waitUntilStarted() async { await Task.detached { [started] in Self.wait(for: started) }.value }
    private static func wait(for semaphore: DispatchSemaphore) { semaphore.wait() }
}

/// The normal Claude app as a space. Its home folder is a temporary one here.
final class NormalClaudeTests: ChatFixture {
    private let normalChat = "local_55555555-5555-4555-8555-555555555555"
    private let normalSession = "22222222-2222-4222-8222-222222222222"
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }

    private struct Setup { var model: AppModel; var work: ClaudeChats.SpaceFolders; var normal: ClaudeChats.SpaceFolders; var appID: UUID }

    @MainActor
    private func start(including included: Bool = true) throws -> Setup {
        let app = root.appendingPathComponent("Synthetic.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let model = AppModel(support: root.appendingPathComponent("support"), defaults: MemoryDefaults(), startServices: false, hooks: testHooks())
        let work = Space(name: "Work", folder: root.appendingPathComponent("Work").path), normal = Space.normalClaude(home: home.path)
        model.apps = [ManagedApp(name: "Claude", path: app.path, kind: .claude, dataFolder: root.path, spaces: included ? [work, normal] : [work])]
        model.openInstance = { _, _, _ in throw LaunchError.appMissing("Synthetic launch") }
        return Setup(model: model, work: ClaudeChats.folders(for: work), normal: ClaudeChats.folders(for: normal), appID: model.apps[0].id)
    }

    @MainActor
    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting until \(what)")
    }

    private func writeNormalChat(_ normal: ClaudeChats.SpaceFolders, lastActivity: Double = 1_000) throws {
        try writeNativeChat(in: normal, lines: [line("user", "from the Dock", sessionID: normalSession)], lastActivity: lastActivity,
                            chatID: normalChat, cliSessionID: normalSession, title: "From the Dock")
    }

    private func has(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func testItUsesClaudesOwnFoldersAndOtherSpacesStillCannot() throws {
        let normal = ClaudeChats.folders(for: .normalClaude(home: home.path))
        XCTAssertEqual(normal.sessions.path, home.path + "/Library/Application Support/Claude/claude-code-sessions")
        XCTAssertEqual(normal.config.path, home.path + "/.claude")
        var space = Space(name: "Custom", folder: root.appendingPathComponent("Custom").path)
        space.arguments = "'--user-data-dir=\(home.path)/Library/Application Support/Claude'"
        space.environment = "CLAUDE_CONFIG_DIR=\(home.path)/.claude"
        let custom = ClaudeChats.folders(for: space)
        XCTAssertEqual(custom.sessions.path, normal.sessions.path)
        for url in [normal.sessions, normal.config.appendingPathComponent("projects")] {
            XCTAssertTrue(custom.refuses(url, home: home.path))
            XCTAssertFalse(normal.refuses(url, home: home.path))
        }
    }

    @MainActor
    func testItOpensAndIsRecognizedWithoutFolderSettings() throws {
        let work = Space(name: "Work", folder: root.appendingPathComponent("Work").path), normal = Space.normalClaude(home: home.path)
        var app = ManagedApp(name: "Claude", path: "/Applications/Claude.app", kind: .claude, dataFolder: root.path, spaces: [work, normal])
        for kind in AppKind.allCases where kind != .codex {
            app.kind = kind
            let plan = try LaunchPlanner.plan(app: app, space: normal, parentEnvironment: ["CLAUDE_CONFIG_DIR": "/elsewhere"], home: home.path)
            XCTAssertEqual(plan.arguments, [])
            XCTAssertNil(plan.environment["CLAUDE_CONFIG_DIR"])
            XCTAssertEqual(plan.folders, [], "Nothing is created in Claude's own folders")
            XCTAssertTrue(plan.newInstance, "macOS would only bring a space's window to the front")
        }
        app.kind = .claude
        XCTAssertEqual(Launcher.spaces(of: app, using: ["Claude"]), [normal.id])
        XCTAssertEqual(Launcher.spaces(of: app, using: ["Claude", "--user-data-dir=\(normal.folder)"]), [normal.id])
        XCTAssertEqual(Launcher.spaces(of: app, using: ["Claude", "--user-data-dir=\(work.folder)/UserData"]), [work.id])
        XCTAssertEqual(Launcher.spaces(of: app, using: ["Claude", "--user-data-dir=/elsewhere"]), [])
        app.spaces = [work]
        XCTAssertEqual(Launcher.spaces(of: app, using: ["Claude"]), [], "Without it, that Claude is still outside every space")
    }

    func testOnlyTheOfficialClaudeOffersIt() {
        func offers(_ bundleID: String?, _ kind: AppKind) -> Bool {
            ManagedApp(name: "App", path: "/Applications/App.app", bundleID: bundleID, kind: kind, dataFolder: "/data").canIncludeNormalClaude
        }
        XCTAssertTrue(offers("com.anthropic.claudefordesktop", .claude))
        XCTAssertFalse(offers("com.anthropic.claudefordesktop.beta", .claude))
        XCTAssertFalse(offers("com.anthropic.claudefordesktop", .chromium))
        XCTAssertFalse(offers(nil, .claude))
    }

    @MainActor
    func testNothingHappensToItUnlessItIsIncluded() async throws {
        let setup = try start(including: false)
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        try writeNormalChat(setup.normal)
        let before = try FileManager.default.subpathsOfDirectory(atPath: home.path).sorted()
        XCTAssertNil(setup.model.normalClaude)
        await setup.model.updateNormalClaude()
        await setup.model.openClaudeSpace(setup.work.spaceID)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: home.path).sorted(), before)
        XCTAssertFalse(has(try recordURL(setup.work, id: normalChat)))
        XCTAssertNil(setup.model.lastSync)
    }

    @MainActor
    func testReopeningTheSpaceUsedLastChecksNoChats() async throws {
        let setup = try start(), model = setup.model
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        _ = try namespace(setup.normal)
        let sync = GatedSync(), real = model.syncChats
        model.syncChats = { target, spaces, backups, cache, progress in
            sync.gate.release()
            _ = sync.sync(target)
            return real(target, spaces, backups, &cache, progress)
        }
        var opens = 0
        model.openInstance = { _, _, _ in opens += 1; throw LaunchError.appMissing("Synthetic") }
        await model.openClaudeSpace(setup.work.spaceID)
        try await until("normal Claude updated") { !model.updatingNormalClaude }
        try append("more", to: native(setup.work))
        try writeNativeChat(in: setup.work, lines: [line("user", "new")], lastActivity: 3_000, chatID: "local_new", cliSessionID: "new")
        await model.updateNormalClaude()
        await model.openClaudeSpace(setup.work.spaceID)
        try await until("normal Claude updated again") { !model.updatingNormalClaude }
        XCTAssertEqual(opens, 2)
        XCTAssertFalse(sync.targets.isEmpty)
        XCTAssertTrue(sync.targets.allSatisfy { $0 == "Normal Claude" })
    }

    @MainActor
    func testItIsRememberedAndLeavesItsFilesWhenTakenOut() async throws {
        let setup = try start(including: false), model = setup.model
        model.save()
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        _ = try namespace(setup.normal)
        model.includeNormalClaude(true, in: setup.appID, home: home.path)
        model.includeNormalClaude(true, in: setup.appID, home: home.path)
        XCTAssertEqual(model.apps[0].spaces.map(\.name), ["Work", "Normal Claude"])
        try await until("its chats arrived") { !model.updatingNormalClaude && model.lastSync != nil }
        XCTAssertTrue(has(native(setup.normal)))

        let reopened = AppModel(support: root.appendingPathComponent("support"), defaults: MemoryDefaults(), startServices: false, hooks: testHooks())
        XCTAssertEqual(reopened.normalClaude?.folder, setup.normal.root.path)
        model.includeNormalClaude(false, in: setup.appID, home: home.path)
        XCTAssertEqual(model.apps[0].spaces.map(\.name), ["Work"])
        XCTAssertTrue(has(native(setup.normal)))
        XCTAssertNil(model.notice)
    }

    @MainActor
    func testIncludingItSaysWhenItHasNoChatFolder() async throws {
        let setup = try start(including: false), model = setup.model
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        model.includeNormalClaude(true, in: setup.appID, home: home.path)
        try await until("the notice shows") { model.notice != nil }
        XCTAssertEqual(model.notice, ChatError.noChatFolder("Normal Claude").localizedDescription)
        XCTAssertFalse(has(home))
        model.notice = nil
        await model.updateNormalClaude()
        XCTAssertNil(model.notice, "Later updates don't repeat it")
    }

    @MainActor
    func testChatsGoBothWaysOnceItIsClosed() async throws {
        let setup = try start(), model = setup.model, (work, normal) = (setup.work, setup.normal)
        try writeNativeChat(in: work, lines: [line("user", "one"), line("assistant", "two")], lastActivity: 2_000)
        try writeNormalChat(normal)
        var open = true
        model.hooks.discoverRunningSpaces = { _ in open ? [normal.spaceID: .current] : [:] }
        model.hooks.isTerminated = { _ in !open }
        await model.updateNormalClaude()
        XCTAssertNotNil(model.running[normal.spaceID])
        XCTAssertFalse(has(native(normal)), "Claude is open there")

        open = false
        model.refreshRunning()
        try await until("its chats arrived") { !model.updatingNormalClaude && model.lastSync != nil }
        XCTAssertEqual(try Data(contentsOf: native(normal)), try Data(contentsOf: native(work)))
        XCTAssertEqual(try record(normal)["title"] as? String, "Fix the build")
        XCTAssertEqual(model.lastSync?.result.transferred, 1)
        XCTAssertNil(model.notice)

        let last = model.lastSync?.date
        await model.updateNormalClaude()
        XCTAssertEqual(model.lastSync?.date, last, "Nothing changed since")

        let result = ClaudeChats.syncAll(to: work, spaces: [work, normal], backups: backups)
        XCTAssertEqual(result.transferred, 1)
        XCTAssertEqual(try record(work, id: normalChat)["title"] as? String, "From the Dock")
        XCTAssertTrue(has(native(work, cli: normalSession)))
    }

    @MainActor
    func testDeletedChatsAreMatchedWithoutAnAlertButProblemsRaiseOne() async throws {
        let setup = try start(), model = setup.model, (work, normal) = (setup.work, setup.normal)
        for space in [work, normal] { try writeNativeChat(in: space, lines: [line("user", "same")], lastActivity: 1_000) }
        try deleteInClaude(work, at: 5_000)
        await model.updateNormalClaude()
        XCTAssertFalse(has(try recordURL(normal)))
        XCTAssertEqual(model.lastSync?.result.deleted, 1)
        XCTAssertNil(model.notice)
        await model.reloadChatBackups()
        XCTAssertEqual(model.chatBackups.map(\.spaceID), [normal.spaceID], "It can still be restored")
        for included in [false, true] { model.includeNormalClaude(included, in: setup.appID, home: home.path) }
        XCTAssertEqual(model.chatBackups.map(\.spaceID), [model.normalClaude?.id], "Its backups are still its own")
        try await until("the update is done") { !model.updatingNormalClaude }
        model.notice = nil

        try writeNormalChat(work, lastActivity: 3_000)
        try writeNormalChat(normal, lastActivity: 2_000)
        for (space, text) in [(work, "only at work"), (normal, "only from the Dock")] { try append(text, to: native(space, cli: normalSession)) }
        await model.updateNormalClaude()
        XCTAssertEqual(model.notice, "From the Dock: " + ChatError.continuedSeparately("Normal Claude").localizedDescription)
        model.notice = nil
        try append("more at work", to: native(work, cli: normalSession))
        await model.updateNormalClaude()
        XCTAssertNil(model.notice, "The same problem is only reported once")
        XCTAssertEqual(model.lastSync?.result.issues.count, 1)
    }

    @MainActor
    func testItStopsWhenThatClaudeOpens() async throws {
        let setup = try start(), model = setup.model, sync = GatedSync()
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        _ = try namespace(setup.normal)
        model.syncChats = { target, _, _, _, _ in sync.sync(target) }
        let update = Task { await model.updateNormalClaude() }
        await sync.waitUntilStarted()
        XCTAssertTrue(model.updatingNormalClaude)
        XCTAssertFalse(model.syncingClaudeChats, "The window stays usable")
        model.hooks.discoverRunningSpaces = { [id = setup.normal.spaceID] _ in [id: .current] }
        model.refreshRunning()
        sync.gate.release()
        await update.value
        XCTAssertEqual(sync.stopped, [true])
        XCTAssertFalse(model.updatingNormalClaude)
        await model.updateNormalClaude()
        XCTAssertEqual(sync.targets, ["Normal Claude"], "Not while it's open")
    }

    @MainActor
    func testItNoticesThatClaudeAfterEachChat() async throws {
        let setup = try start(), model = setup.model, sync = GatedSync()
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        _ = try namespace(setup.normal)
        model.syncChats = { target, _, _, _, progress in
            for chat in 1...500 where !Task.isCancelled { progress(chat, 500); usleep(10_000) }
            sync.gate.release()
            return sync.sync(target)
        }
        let update = Task { await model.updateNormalClaude() }
        try await until("the update runs") { model.updatingNormalClaude }
        // It's starting up, and macOS hasn't announced it yet.
        model.hooks.runningInstances = { _ in [.current] }
        model.hooks.processArguments = { _ in (["Claude", "--user-data-dir=" + setup.normal.root.path], [:]) }
        await update.value
        XCTAssertEqual(sync.stopped, [true])
    }

    func testAStoppedUpdateDeletesAndArchivesNothing() async throws {
        let work = space("Work"), normal = ClaudeChats.folders(for: .normalClaude(home: home.path))
        for space in [work, normal] {
            try writeNativeChat(in: space, lines: [line("user", "deleted")], lastActivity: 1_000)
            try writeNormalChat(space)
        }
        try deleteInClaude(work, at: 5_000)
        try editRecord(work, id: normalChat) { $0["isArchived"] = true; $0["lastActivityAt"] = 5_000.0 }
        let backups = backups
        let update = Task.detached {
            while !Task.isCancelled { usleep(1_000) }
            return ClaudeChats.syncAll(to: normal, spaces: [work, normal], backups: backups)
        }
        update.cancel()
        let stopped = await update.value
        XCTAssertTrue(stopped.stopped)
        XCTAssertEqual(stopped.deleted + stopped.archived, 0)
        XCTAssertTrue(has(try recordURL(normal)))
        XCTAssertNotEqual(try record(normal, id: normalChat)["isArchived"] as? Bool, true)
        let result = ClaudeChats.syncAll(to: normal, spaces: [work, normal], backups: backups)
        XCTAssertEqual([result.deleted, result.archived], [1, 1])
    }

    @MainActor
    func testTheRegularCheckOnlyCopiesWhenSomethingChanged() async throws {
        let setup = try start(), model = setup.model, sync = GatedSync()
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        _ = try namespace(setup.normal)
        await model.updateNormalClaude(periodic: true)
        XCTAssertTrue(has(native(setup.normal)))
        let last = model.lastSync?.date
        let real = model.syncChats
        model.syncChats = { target, spaces, backups, cache, progress in
            sync.gate.release()
            _ = sync.sync(target)
            return real(target, spaces, backups, &cache, progress)
        }
        await model.updateNormalClaude(periodic: true)
        XCTAssertEqual(sync.targets, [])
        XCTAssertEqual(model.lastSync?.date, last)

        // A chat that's open in a terminal is tried every time, but that's only news once.
        let sessions = setup.normal.config.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": cli]).write(to: sessions.appendingPathComponent("\(getpid()).json"))
        try append("more", to: native(setup.work))
        await model.updateNormalClaude(periodic: true)
        let blocked = try XCTUnwrap(model.lastSync)
        XCTAssertEqual(blocked.result.issues, ["Fix the build: " + ChatError.openInTerminal.localizedDescription])
        XCTAssertEqual(model.notice, blocked.result.issues[0])
        model.notice = nil
        await model.updateNormalClaude(periodic: true)
        XCTAssertEqual(sync.targets.count, 2)
        XCTAssertEqual(model.lastSync?.date, blocked.date)
        XCTAssertNil(model.notice)
    }

    @MainActor
    func testAClaudeThatClosesDuringAnUpdateGetsAnotherOne() async throws {
        let setup = try start(), model = setup.model, sync = GatedSync()
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        _ = try namespace(setup.normal)
        var open = true
        model.hooks.discoverRunningSpaces = { [id = setup.work.spaceID] _ in open ? [id: .current] : [:] }
        model.hooks.isTerminated = { _ in !open }
        model.hooks.processArguments = { [folder = setup.work.root.path] _ in
            (["Claude", "--user-data-dir=\(folder)/UserData"], ["CLAUDE_CONFIG_DIR": "\(folder)/UserData/ClaudeConfig"])
        }
        model.syncChats = { target, _, _, _, _ in sync.sync(target) }
        let update = Task { await model.updateNormalClaude() }
        await sync.waitUntilStarted()
        // Its last messages may have been written after this update looked at them.
        open = false
        model.refreshRunning()
        sync.gate.release()
        await update.value
        try await until("the second update is done") { sync.targets.count == 2 && !model.updatingNormalClaude }
        XCTAssertEqual(sync.targets, ["Normal Claude", "Normal Claude"])
        XCTAssertEqual(sync.stopped, [false, false])
    }

    @MainActor
    func testOpeningASpaceGoesFirstAndTheRestFollows() async throws {
        let setup = try start(), model = setup.model, sync = GatedSync()
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        try writeNormalChat(setup.normal)
        model.syncChats = { target, _, _, _, _ in sync.sync(target) }
        var opened: [LaunchPlan] = []
        model.openInstance = { _, plan, _ in opened.append(plan); throw LaunchError.appMissing("Synthetic launch") }
        let update = Task { await model.updateNormalClaude() }
        await sync.waitUntilStarted()
        let opening = Task { await model.openClaudeSpace(setup.work.spaceID) }
        try await until("the space is opening") { model.syncingClaudeChats }
        XCTAssertEqual(opened, [])
        sync.gate.release()
        await opening.value
        await update.value
        XCTAssertEqual(opened.count, 1)
        try await until("the update went on") { sync.targets.count == 3 && !model.updatingNormalClaude }
        XCTAssertEqual(sync.targets, ["Normal Claude", "Work", "Normal Claude"])
        XCTAssertEqual(sync.stopped, [true, false, false])
    }

    @MainActor
    func testQuittingParallaxWaitsForTheCurrentChat() async throws {
        let setup = try start(), model = setup.model, sync = GatedSync()
        try writeNativeChat(in: setup.work, lines: [line("user", "work")], lastActivity: 2_000)
        _ = try namespace(setup.normal)
        model.syncChats = { target, _, _, _, _ in sync.sync(target) }
        XCTAssertFalse(model.quitRequested())
        let update = Task { await model.updateNormalClaude() }
        await sync.waitUntilStarted()
        var replies = 0
        model.hooks.replyToTermination = { replies += 1 }
        XCTAssertTrue(model.quitRequested())
        XCTAssertEqual(replies, 0)
        sync.gate.release()
        await update.value
        XCTAssertEqual(replies, 1)
        XCTAssertEqual(sync.stopped, [true])
        await model.updateNormalClaude()
        XCTAssertEqual(sync.targets.count, 1)
    }

    func testAChatOpenInATerminalIsLeftAloneUntilItCloses() throws {
        let work = space("Work"), normal = ClaudeChats.folders(for: .normalClaude(home: home.path))
        try writeNativeChat(in: normal, lines: [line("user", "one")], lastActivity: 1_000)
        try writeNativeChat(in: work, lines: [line("user", "one"), line("assistant", "two")], lastActivity: 2_000)
        let sessions = normal.config.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        func write(_ session: [String: Any], pid: Int32) throws {
            try JSONSerialization.data(withJSONObject: session).write(to: sessions.appendingPathComponent("\(pid).json"))
        }
        // Not a running process, and one of the Claude app's own.
        try write(["sessionId": cli], pid: 999_999)
        try write(["sessionId": normalSession, "hostSessionId": normalChat], pid: getppid())
        XCTAssertEqual(ClaudeChats.terminalSessions(in: normal.config), [])
        try write(["sessionId": cli], pid: getpid())
        XCTAssertEqual(ClaudeChats.terminalSessions(in: normal.config), [cli])

        let before = try Data(contentsOf: native(normal))
        var cache = ChatSyncCache()
        let blocked = ClaudeChats.syncAll(to: normal, spaces: [work, normal], backups: backups, cache: &cache)
        XCTAssertEqual(blocked.transferred, 0)
        XCTAssertEqual(blocked.issues, ["Fix the build: " + ChatError.openInTerminal.localizedDescription])
        XCTAssertEqual(try Data(contentsOf: native(normal)), before)
        XCTAssertEqual(try savedFiles(), [])

        try FileManager.default.removeItem(at: sessions.appendingPathComponent("\(getpid()).json"))
        XCTAssertEqual(try pending(normal, [work, normal], &cache, confirming: false).chats, 1, "It's tried again although no chat changed")
        XCTAssertEqual(ClaudeChats.syncAll(to: normal, spaces: [work, normal], backups: backups, cache: &cache).transferred, 1)
        XCTAssertEqual(try Data(contentsOf: native(normal)), try Data(contentsOf: native(work)))
    }

    @MainActor
    func testCleanupAndDeletionLeaveItsFoldersAlone() async throws {
        let setup = try start(), model = setup.model
        let old = Date(timeIntervalSinceNow: -90 * 86_400)
        func builds(_ space: ClaudeChats.SpaceFolders) -> URL { space.sessions.deletingLastPathComponent().appendingPathComponent("simulator-builds/old") }
        for space in [setup.work, setup.normal] {
            try FileManager.default.createDirectory(at: builds(space), withIntermediateDirectories: true)
            try Data("build".utf8).write(to: builds(space).appendingPathComponent("app"))
            for url in [builds(space).appendingPathComponent("app"), builds(space), builds(space).deletingLastPathComponent()] {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
        }
        await model.cleanUpLeftovers().value
        XCTAssertFalse(has(builds(setup.work)))
        XCTAssertTrue(has(builds(setup.normal)))
        XCTAssertThrowsError(try model.deleteSpace(setup.normal.spaceID, in: setup.appID, moveDataToTrash: true)) {
            guard case SpaceError.unusualFolder = $0 else { return XCTFail("Expected unusual folder") }
        }
        XCTAssertNotNil(model.normalClaude)
    }

    func testItsEmailIsOnlyShownForTheAccountTheAppUses() throws {
        let normal = ClaudeChats.folders(for: .normalClaude(home: home.path))
        try FileManager.default.createDirectory(at: normal.root, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"accountUuid":"terminal","emailAddress":"terminal@example.com"}}"#.utf8).write(to: home.appendingPathComponent(".claude.json"))
        XCTAssertNil(ClaudeProvider.signedInEmail(in: normal), "Nothing says which account the app uses")
        try Data(#"{"lastKnownAccountUuid":"app"}"#.utf8).write(to: normal.root.appendingPathComponent("config.json"))
        XCTAssertNil(ClaudeProvider.signedInEmail(in: normal), "Claude Code in the terminal uses another account")
        try Data(#"{"lastKnownAccountUuid":"terminal"}"#.utf8).write(to: normal.root.appendingPathComponent("config.json"))
        XCTAssertEqual(ClaudeProvider.signedInEmail(in: normal), "terminal@example.com")
    }
}
