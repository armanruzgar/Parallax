import AppKit
import SQLite3
import XCTest
@testable import Parallax

private final class SyncGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    func wait() {
        condition.lock()
        while !released { condition.wait() }
        condition.unlock()
    }
    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

final class OpenFlowTests: ChatFixture {
    private func writeCookies(in space: ClaudeChats.SpaceFolders, rows: String = "('.claude.ai', 'sessionKey', 0)") throws {
        let cookies = space.sessions.deletingLastPathComponent().appendingPathComponent("Cookies")
        try FileManager.default.createDirectory(at: cookies.deletingLastPathComponent(), withIntermediateDirectories: true)
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_open(cookies.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "CREATE TABLE cookies (host_key TEXT, name TEXT, expires_utc INTEGER)", nil, nil, nil), SQLITE_OK)
        if !rows.isEmpty {
            XCTAssertEqual(sqlite3_exec(database, "INSERT INTO cookies VALUES \(rows)", nil, nil, nil), SQLITE_OK)
        }
    }

    @MainActor
    private func model(_ spaces: [ClaudeChats.SpaceFolders]) throws -> AppModel {
        for space in spaces where !ClaudeChats.namespaces(in: space).isEmpty && ClaudeChats.hasSignIn(space) != true { try writeCookies(in: space) }
        let appURL = root.appendingPathComponent("Synthetic.app")
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let model = AppModel(support: root.appendingPathComponent("support"), defaults: MemoryDefaults(), startServices: false, hooks: testHooks())
        model.apps = [ManagedApp(name: "Claude", path: appURL.path, kind: .claude, dataFolder: root.path,
                                 spaces: spaces.map { Space(id: $0.spaceID, name: $0.name, folder: $0.sessions.deletingLastPathComponent().deletingLastPathComponent().path) })]
        model.openInstance = { _, _, _ in throw LaunchError.appMissing("Synthetic launch") }
        return model
    }

    func testClaudeSignInWithoutCookieStoreOrWithUnreadableStore() throws {
        let space = space("Old Account")
        _ = try namespace(space)
        let cookies = space.sessions.deletingLastPathComponent().appendingPathComponent("Cookies")
        XCTAssertEqual(ClaudeChats.hasSignIn(space), false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cookies.path))
        try Data("Not a SQLite database".utf8).write(to: cookies)
        XCTAssertNil(ClaudeChats.hasSignIn(space))
        try Data().write(to: cookies)
        XCTAssertNil(ClaudeChats.hasSignIn(space), "A database without a cookies table cannot be queried")
    }

    func testClaudeSignInCookieMetadata() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cases: [(String, Bool)] = [
            ("", false),
            ("('.claude.ai', 'sessionKey', 13344473601000000)", true),
            ("('claude.ai', 'sessionKey', 13344473601000000)", true),
            ("('.claude.ai', 'sessionKey', 13344473599000000)", false),
            ("('.claude.ai', 'sessionKey', 13344473600000000)", false),
            ("('.claude.ai', 'sessionKey', 0)", true),
            ("('other.example', 'sessionKey', 0)", false),
            ("('.claude.ai', 'otherCookie', 0)", false),
            ("('.claude.ai', 'sessionKey', 1), ('claude.ai', 'sessionKey', 0)", true),
        ]
        for (index, test) in cases.enumerated() {
            let space = space("Account \(index)")
            try writeCookies(in: space, rows: test.0)
            XCTAssertEqual(ClaudeChats.hasSignIn(space, now: now), test.1, test.0)
        }
    }

    func testClaudeSignInReadsLockedStoreInCustomUserDataFolder() throws {
        var space = space("Account")
        space.userData = root.appendingPathComponent("Custom User Data ? # %")
        try writeCookies(in: space)
        let cookies = space.sessions.deletingLastPathComponent().appendingPathComponent("Cookies")
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_open(cookies.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(ClaudeChats.hasSignIn(space), true)
    }

    @MainActor
    func testSignedOutSpaceWithOldChatsAsksToQuitOtherClaude() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        try FileManager.default.removeItem(at: b.sessions.deletingLastPathComponent().appendingPathComponent("Cookies"))
        model.running[a.spaceID] = .current
        model.openInstance = { _, _, _ in XCTFail("Must ask before launching"); throw LaunchError.appMissing("Synthetic") }
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.pendingClaudeOpen?.firstSignIn, true)
        XCTAssertEqual(model.pendingClaudeOpen?.quitting, ["A"])
        XCTAssertEqual(model.pendingClaudeOpen?.pending, 1)
        XCTAssertEqual(model.syncsStarted, 0)
        var terminated = false
        model.hooks.terminate = { _ in terminated = true }
        model.hooks.isTerminated = { _ in terminated }
        model.openInstance = { _, _, _ in throw LaunchError.appMissing("Synthetic") }
        await model.openClaudeSpace(b.spaceID, choice: .quit(model.pendingClaudeOpen!.pids))
        XCTAssertTrue(terminated)
        XCTAssertEqual(model.syncsStarted, 1)
        XCTAssertEqual(ClaudeChats.records(in: try namespace(b), spaceID: b.spaceID).count, 1)
    }

    @MainActor
    func testUnreadableCookieStoreFallsBackToChatFolders() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        try Data("Not a SQLite database".utf8).write(to: b.sessions.deletingLastPathComponent().appendingPathComponent("Cookies"))
        model.running[a.spaceID] = .current
        await model.openClaudeSpace(b.spaceID)
        XCTAssertNil(model.pendingClaudeOpen)
        XCTAssertEqual(model.syncsStarted, 1)
    }

    @MainActor
    func testSignedInSpaceWithoutChatsOpensWithoutSyncing() async throws {
        let a = space("A"), b = space("B")
        let model = try model([a, b])
        try writeCookies(in: b)
        model.running[a.spaceID] = .current
        var launches = 0
        model.openInstance = { _, _, _ in launches += 1; throw LaunchError.appMissing("Synthetic") }
        await model.openClaudeSpace(b.spaceID)
        XCTAssertNil(model.pendingClaudeOpen)
        XCTAssertEqual(model.syncsStarted, 0)
        XCTAssertEqual(launches, 1)
    }

    @MainActor
    func testClaudeOpenDecisionTable() {
        let cases: [(ClaudeOpenChoice, Bool, Int, Set<pid_t>, Set<pid_t>, ClaudeOpenStep)] = [
            (.ask, false, 0, [], [], .showOrLaunch),
            (.ask, false, 0, [], [1], .ask(firstSignIn: true)),
            (.withoutQuitting, false, 1, [1], [2], .showOrLaunch),
            (.quit([1]), false, 0, [], [1], .quitThenLaunch),
            (.quit([1]), false, 0, [], [1, 2], .ask(firstSignIn: true)),
            (.ask, true, 0, [1], [2], .showOrLaunch),
            (.withoutQuitting, true, 3, [1], [], .showOrLaunch),
            (.ask, true, 3, [], [2], .sync(quitFirst: false)),
            (.ask, true, 3, [1], [], .ask(firstSignIn: false)),
            (.quit([1]), true, 3, [1], [], .sync(quitFirst: true)),
            (.quit([1]), true, 3, [1, 2], [], .ask(firstSignIn: false)),
        ]
        for (choice, signedIn, pending, blockers, others, expected) in cases {
            for running in [false, true] {
                XCTAssertEqual(AppModel.claudeOpenStep(choice: choice, signedIn: signedIn, pending: pending,
                    folderProblem: pending == 0 ? "folder" : nil, targetRunning: running,
                    blockerPIDs: blockers, otherPIDs: others), expected)
            }
        }
        // Signed out with an old chat folder: carry chats unless the target itself is running.
        let signedOut: [(ClaudeOpenChoice, Set<pid_t>, Set<pid_t>, ClaudeOpenStep, ClaudeOpenStep)] = [
            (.ask, [], [], .sync(quitFirst: false), .showOrLaunch),
            (.withoutQuitting, [], [2], .sync(quitFirst: false), .showOrLaunch),
            (.quit([1]), [1], [1], .sync(quitFirst: true), .quitThenLaunch),
            (.ask, [1], [1], .ask(firstSignIn: true), .ask(firstSignIn: true)),
        ]
        for (choice, blockers, others, stopped, running) in signedOut {
            for (targetRunning, expected) in [(false, stopped), (true, running)] {
                XCTAssertEqual(AppModel.claudeOpenStep(choice: choice, signedIn: false, pending: 2, folderProblem: nil,
                    targetRunning: targetRunning, blockerPIDs: blockers, otherPIDs: others), expected)
            }
        }
    }

    @MainActor
    func testSignedOutSpaceWithOldChatFolderReceivesChatsBeforeSignIn() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        try FileManager.default.removeItem(at: b.sessions.deletingLastPathComponent().appendingPathComponent("Cookies"))
        var launches = 0
        model.openInstance = { _, _, _ in launches += 1; throw LaunchError.appMissing("Synthetic") }
        await model.openClaudeSpace(b.spaceID)
        XCTAssertNil(model.pendingClaudeOpen)
        XCTAssertEqual(model.syncsStarted, 1)
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(ClaudeChats.records(in: try namespace(b), spaceID: b.spaceID).count, 1)
    }

    @MainActor
    func testUnchangedOpenLaunchesWithoutSyncingAndChangedOpenAsks() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        var launches = 0, activations = 0
        model.openInstance = { _, _, _ in launches += 1; throw LaunchError.appMissing("Synthetic") }
        model.hooks.activate = { _ in activations += 1 }
        await model.open(b.spaceID, in: model.apps[0].id)
        XCTAssertEqual(model.syncsStarted, 1)
        XCTAssertEqual(launches, 1)
        XCTAssertNil(model.pendingClaudeOpen)
        let bytes = try Data(contentsOf: recordURL(b))
        await model.open(b.spaceID, in: model.apps[0].id)
        XCTAssertEqual(model.syncsStarted, 1)
        XCTAssertEqual(launches, 2)
        XCTAssertEqual(try Data(contentsOf: recordURL(b)), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("support/ChatBackups").path))
        model.running[b.spaceID] = .current
        await model.open(b.spaceID, in: model.apps[0].id)
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(model.syncsStarted, 1)
        try append("two", to: native(a))
        await model.open(b.spaceID, in: model.apps[0].id)
        XCTAssertEqual(model.pendingClaudeOpen?.quitting, ["B"])
        XCTAssertEqual(model.pendingClaudeOpen?.targetRunning, true)
        XCTAssertEqual(model.syncsStarted, 1)
        await model.openClaudeSpace(b.spaceID, choice: .withoutQuitting)
        XCTAssertEqual(activations, 2)
        XCTAssertEqual(launches, 2)
        XCTAssertEqual(model.syncsStarted, 1)
        model.running.removeAll()
        await model.open(b.spaceID, in: model.apps[0].id)
        XCTAssertEqual(model.syncsStarted, 2)
    }

    @MainActor
    func testBrandNewSpaceAndFirstSignInRouting() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        let model = try model([a, b])
        var launches = 0
        model.openInstance = { _, _, _ in launches += 1; throw LaunchError.appMissing("Synthetic") }
        await model.open(b.spaceID, in: model.apps[0].id)
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(model.syncsStarted, 0)
        XCTAssertNil(model.pendingClaudeOpen)
        XCTAssertTrue(model.notice?.contains("After you sign in, open the Code tab once in B") == true)
        model.running[a.spaceID] = .current
        await model.open(b.spaceID, in: model.apps[0].id)
        XCTAssertEqual(model.pendingClaudeOpen?.firstSignIn, true)
        XCTAssertEqual(model.pendingClaudeOpen?.quitting, ["A"])
        await model.openClaudeSpace(b.spaceID, choice: .withoutQuitting)
        XCTAssertEqual(launches, 2)
        XCTAssertEqual(model.syncsStarted, 0)
    }

    @MainActor
    func testChangedOpenQuitsOnlyPolicyBlockersAndRequiresConfirmedPIDs() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        let target = model.apps[0].spaces[1]
        model.running[a.spaceID] = .current
        XCTAssertTrue(model.claudeBlockers(writingInto: target).isEmpty)
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.syncsStarted, 1)
        XCTAssertNotNil(model.running[a.spaceID])
        try append("two", to: native(a))
        model.running.removeAll()
        model.running[b.spaceID] = .current
        await model.openClaudeSpace(b.spaceID, choice: .quit([]))
        XCTAssertEqual(model.pendingClaudeOpen?.quitting, ["B"])
        var terminated = false
        model.hooks.terminate = { _ in terminated = true }
        model.hooks.isTerminated = { _ in terminated }
        await model.openClaudeSpace(b.spaceID, choice: .quit([NSRunningApplication.current.processIdentifier]))
        XCTAssertTrue(terminated)
        XCTAssertEqual(model.syncsStarted, 2)
    }

    @MainActor
    func testUnmanagedClaudeBlocksBeforeAnythingIsQuit() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        model.hooks.runningInstances = { _ in [.current] }
        model.hooks.processArguments = { _ in nil }
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.pendingClaudeOpen?.quitting, ["Claude without a space"])
        XCTAssertEqual(model.syncsStarted, 0)
        XCTAssertTrue(ClaudeChats.records(in: try namespace(b), spaceID: b.spaceID).isEmpty)
    }

    @MainActor
    func testSharedFoldersAndContinueRunningTargetAreBlocked() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        model.running[a.spaceID] = .current
        var transfer = try transfer(to: b, spaces: [a, b])
        XCTAssertTrue(model.instancesBlocking(transfer).isEmpty)
        model.apps[0].spaces[0].environment = "CLAUDE_CONFIG_DIR=\(b.config.path)"
        XCTAssertEqual(model.instancesBlocking(transfer).map(\.name), ["A"])
        transfer.kind = .upToDate
        XCTAssertTrue(model.instancesBlocking(transfer).isEmpty)
        model.running[b.spaceID] = .current
        XCTAssertEqual(model.instancesBlocking(transfer).map(\.name), ["B"])
        model.openInstance = { _, _, _ in XCTFail("Must not launch"); return .current }
        do {
            try await model.launch(model.apps[0].spaces[1], in: model.apps[0], continueURL: ClaudeChats.continueURL(chatID: chatID))
            XCTFail("Must refuse a second process")
        } catch LaunchError.alreadyRunning { }
    }

    @MainActor
    func testQuitWaitHonorsStopAndTerminationRepliesOnce() async throws {
        for terminateApp in [false, true] {
            let a = space("A-\(terminateApp)"), b = space("B-\(terminateApp)")
            try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
            _ = try namespace(b)
            let model = try model([a, b])
            XCTAssertFalse(model.quitRequested())
            model.running[b.spaceID] = .current
            var replies = 0, opens = 0
            model.hooks.replyToTermination = { replies += 1 }
            model.openInstance = { _, _, _ in opens += 1; throw LaunchError.appMissing("Synthetic") }
            model.hooks.terminate = { _ in
                if terminateApp { XCTAssertTrue(model.quitRequested()); XCTAssertTrue(model.quitRequested()) }
                else { model.stopWaitingForQuit() }
            }
            await model.openClaudeSpace(b.spaceID, choice: .quit([NSRunningApplication.current.processIdentifier]))
            XCTAssertEqual(replies, terminateApp ? 1 : 0)
            XCTAssertEqual(opens, 0)
            XCTAssertEqual(model.syncsStarted, 0)
            XCTAssertFalse(model.waitingForQuit)
            XCTAssertFalse(model.syncingClaudeChats)
        }
    }

    @MainActor
    func testQuitWaitActivatesOnceAfterTwoSecondsAndNeverForcesQuit() async throws {
        let model = try model([])
        var elapsed: Duration = .zero
        var activations = 0, terminations = 0
        model.hooks.elapsed = { elapsed }
        model.hooks.sleep = { elapsed += $0 }
        model.hooks.activate = { _ in activations += 1 }
        model.hooks.terminate = { _ in terminations += 1 }
        let quit = await model.quitAndWait([.current, .current], timeout: .seconds(3))
        XCTAssertFalse(quit)
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(terminations, 1)
        XCTAssertEqual(elapsed, .seconds(3))
    }

    @MainActor
    func testStoppedSyncRecordsNoWatermarkAndQuitNeverLaunches() async throws {
        for quit in [false, true] {
            let a = space("A-\(quit)"), b = space("B-\(quit)")
            for index in 0..<3 {
                try writeNativeChat(in: a, lines: [line("user", "\(index)")], lastActivity: Double(index),
                                    chatID: "local_\(index)", cliSessionID: "cli-\(index)")
            }
            _ = try namespace(b)
            let model = try model([a, b])
            let gate = SyncGate()
            var work: Task<Void, Never>?
            var opens = 0, replies = 0
            model.openInstance = { _, _, _ in opens += 1; throw LaunchError.appMissing("Synthetic") }
            model.hooks.replyToTermination = { replies += 1 }
            await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
                model.syncChats = { target, spaces, backups, cache, progress in
                    ClaudeChats.syncAll(to: target, spaces: spaces, backups: backups, cache: &cache, progress: { done, total in
                        progress(done, total)
                        if done == 1 { started.resume(); gate.wait() }
                    })
                }
                work = Task { await model.openClaudeSpace(b.spaceID) }
            }
            if quit { XCTAssertTrue(model.quitRequested()); XCTAssertTrue(model.quitRequested()) }
            else { model.stopSync() }
            gate.release()
            await work?.value
            XCTAssertEqual(model.lastSync?.result.checked, 1)
            XCTAssertEqual(model.lastSync?.result.stopped, true)
            XCTAssertEqual(opens, quit ? 0 : 1)
            XCTAssertEqual(replies, quit ? 1 : 0)
            XCTAssertEqual(ClaudeChats.records(in: try namespace(b), spaceID: b.spaceID).count, 1)
            XCTAssertNil(model.syncProgress)
            if !quit {
                model.syncChats = { ClaudeChats.syncAll(to: $0, spaces: $1, backups: $2, cache: &$3, progress: $4) }
                await model.openClaudeSpace(b.spaceID)
                XCTAssertEqual(model.syncsStarted, 2)
                XCTAssertEqual(ClaudeChats.records(in: try namespace(b), spaceID: b.spaceID).count, 3)
            }
        }
    }

    @MainActor
    func testFailedChatRetriesWhenChangedAndNewNamespaceForcesSync() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: ["broken"], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.lastSync?.result.issues.count, 1)
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.syncsStarted, 1, "Unchanged failures must not cause every open to sync")
        try Data((line("user", "fixed") + "\n").utf8).write(to: native(a))
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.syncsStarted, 2)
        _ = try namespace(b, account: "new")
        try Data(#"{"lastKnownAccountUuid":"new"}"#.utf8).write(to: b.sessions.deletingLastPathComponent().appendingPathComponent("config.json"))
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.syncsStarted, 3)
        XCTAssertEqual(ClaudeChats.records(in: try namespace(b, account: "new"), spaceID: b.spaceID).count, 1)
    }

    @MainActor
    func testRepeatedSyncIssueAlertsOnceAndLaunchErrorKeepsEarlierNotice() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: ["broken"], lastActivity: 100)
        try writeNativeChat(in: a, lines: [line("user", "good")], lastActivity: 200, chatID: "local_good", cliSessionID: "good")
        _ = try namespace(b)
        let model = try model([a, b])
        model.report("Earlier notice")
        await model.openClaudeSpace(b.spaceID)
        XCTAssertTrue(model.notice?.contains("Earlier notice") == true)
        XCTAssertTrue(model.notice?.contains("Fix the build") == true)
        XCTAssertTrue(model.notice?.contains("Synthetic launch") == true)
        XCTAssertFalse(model.chats.isEmpty)
        model.notice = nil
        try append("changed", to: native(a, cli: "good"))
        model.openInstance = { _, _, _ in .current }
        await model.openClaudeSpace(b.spaceID)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.lastSync?.result.issues.count, 1)
    }

    @MainActor
    func testOldProblemsAreNotAnnouncedAgainAfterARestart() async throws {
        let a = space("A"), b = space("B"), c = space("C")
        try writeNativeChat(in: a, lines: ["broken"], lastActivity: 100, title: "Old chat")
        for space in [b, c] { _ = try namespace(space) }
        for run in 0..<3 {
            try writeNativeChat(in: a, lines: [line("user", "new")], lastActivity: 1_000, chatID: "local_\(run)", cliSessionID: "new-\(run)")
            let model = try model([a, b, c])
            model.openInstance = { _, _, _ in .current }
            await model.openClaudeSpace(run == 1 ? c.spaceID : b.spaceID)
            XCTAssertEqual(model.lastSync?.result.transferred, run == 2 ? 2 : run + 1)
            XCTAssertEqual(model.lastSync?.result.issues.count, 1, "It stays listed")
            XCTAssertEqual(model.notice?.contains("Old chat: ") == true, run == 0, model.notice ?? "none")
        }
        // Once it's gone it would be news again.
        try Data((line("user", "fixed") + "\n").utf8).write(to: native(a))
        for (contents, announced) in [(nil, false), ("broken again", true)] {
            if let contents { try writeNativeChat(in: a, lines: [contents], lastActivity: 2_000, chatID: "local_other", cliSessionID: "other", title: "Old chat") }
            let model = try model([a, b, c])
            model.openInstance = { _, _, _ in .current }
            for target in [b, c] { await model.openClaudeSpace(target.spaceID) }
            XCTAssertEqual(model.notice?.contains("Old chat: ") == true, announced, model.notice ?? "none")
        }
    }

    @MainActor
    func testChatLeftAloneIsReportedOnceWithoutQuittingClaude() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "in A")], lastActivity: 200)
        try writeNativeChat(in: b, lines: [line("user", "hi"), line("user", "in B")], lastActivity: 100)
        let model = try model([a, b])
        model.running[b.spaceID] = .current
        for change in 0..<3 {
            if change > 0 { try append("more \(change)", to: native(a)) }
            await model.openClaudeSpace(b.spaceID)
            XCTAssertNil(model.pendingClaudeOpen)
            XCTAssertEqual(model.syncsStarted, 0)
            XCTAssertEqual(model.notice?.contains("continued separately") == true, change == 0, model.notice ?? "none")
            XCTAssertEqual(model.lastSync?.result.issues.count, 1)
            model.notice = nil
        }
        // With something to bring in as well, it asks as usual.
        try writeNativeChat(in: a, lines: [line("user", "new")], lastActivity: 300, chatID: "local_new", cliSessionID: "new")
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.pendingClaudeOpen?.pending, 1)
        XCTAssertEqual(model.pendingClaudeOpen?.confirmed, true)
    }

    @MainActor
    func testOpenSpaceIsNotInterruptedForItsOwnChats() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let model = try model([a, b])
        model.openInstance = { _, _, _ in .current }
        await model.openClaudeSpace(b.spaceID)
        model.running[a.spaceID] = .current
        await model.openClaudeSpace(a.spaceID)
        XCTAssertNil(model.pendingClaudeOpen)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.syncsStarted, 1)
    }

    @MainActor
    func testGroupChangesAreCarriedOnlyWhenNothingHasToQuit() async throws {
        let a = space("A"), b = space("B")
        for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "one")], lastActivity: 100) }
        func write(_ space: ClaudeChats.SpaceFolders, _ scope: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: ["preferences": ["epitaxyPrefs": ["dframe-group-scopes": ["acct/org": scope]]]])
                .write(to: ClaudeChats.desktopConfig(space))
        }
        let group = ["id": "cg", "name": "FLOW", "mode": "code"]
        try write(b, ["groups": [group]])
        let model = try model([a, b])
        model.openInstance = { _, _, _ in .current }
        await model.openClaudeSpace(b.spaceID)
        try write(a, ["groups": [group], "assignments": ["code:" + chatID: "cg"]])
        let started = model.syncsStarted
        model.running[b.spaceID] = .current
        await model.openClaudeSpace(b.spaceID)
        XCTAssertNil(model.pendingClaudeOpen)
        XCTAssertEqual(model.syncsStarted, started)
        model.running = [:]
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.syncsStarted, started + 1)
        XCTAssertEqual(model.lastSync?.result.overview, "1 chat added to a group")
        XCTAssertNil(model.notice)
    }

    @MainActor
    func testSpaceWithoutAChatFolderSaysHowToGetChats() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        let model = try model([a, b])
        model.openInstance = { _, _, _ in .current }
        model.apps[0].spaces[1].lastOpened = Date()
        try writeCookies(in: b)
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.notice, "Open the Code tab once in B, then open this space again here to bring in chats from your other spaces.")
        model.notice = nil
        await model.openClaudeSpace(b.spaceID)
        XCTAssertNil(model.notice, "Once is enough")
        model.running = [:]
        _ = try namespace(b)
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.lastSync?.result.transferred, 1)
    }

    @MainActor
    func testContinueChatReportsBusyMissingAndBlockingSpaces() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100)
        _ = try namespace(b)
        let transfer = try transfer(to: b, spaces: [a, b])
        let model = try model([a, b])
        model.syncingClaudeChats = true
        await model.continueChat(transfer)
        XCTAssertTrue(model.notice?.contains("still carrying") == true)
        model.syncingClaudeChats = false
        model.running[b.spaceID] = .current
        await model.continueChat(transfer)
        XCTAssertTrue(model.notice?.contains("Quit Claude in B") == true)
        XCTAssertTrue(ClaudeChats.records(in: try namespace(b), spaceID: b.spaceID).isEmpty)
        model.apps = []
        await model.continueChat(transfer)
        XCTAssertTrue(model.notice?.contains("no longer in Parallax") == true)
        var fresh = transfer
        XCTAssertFalse(fresh.needsReconfirmation(after: transfer, blockers: []))
        XCTAssertTrue(fresh.needsReconfirmation(after: transfer, blockers: [123]))
        fresh.kind = .replaceDiverged
        XCTAssertTrue(fresh.needsReconfirmation(after: transfer, blockers: []))
    }

    @MainActor
    func testContinueHereWithAChosenVersion() async throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "from A")], lastActivity: 100)
        try writeNativeChat(in: b, lines: [line("user", "hi"), line("user", "from B")], lastActivity: 200)
        let replaced = try Data(contentsOf: native(b))
        let model = try model([a, b])
        var opened: [URL?] = []
        model.openInstance = { _, _, url in opened.append(url); return .current }
        await model.reloadChats()
        let chat = try XCTUnwrap(model.chats.first)
        let offered = try await model.prepareContinue(chat, in: b.spaceID)
        XCTAssertEqual(offered.kind, .upToDate)
        XCTAssertEqual(offered.versions.count, 2)
        let chosen = try await model.prepareContinue(chat, in: b.spaceID, version: offered.versions[1].copies[0])
        XCTAssertEqual(chosen.kind, .replaceDiverged)
        XCTAssertTrue(chosen.needsReconfirmation(after: offered, blockers: []), "Something would be replaced now")
        var plain = offered
        plain.versions = []
        XCTAssertTrue(offered.needsReconfirmation(after: plain, blockers: []), "There's a choice now")
        XCTAssertFalse(offered.needsReconfirmation(after: offered, blockers: []))
        await model.continueChat(chosen)
        XCTAssertNil(model.notice)
        XCTAssertEqual(opened, [ClaudeChats.continueURL(chatID: chatID)])
        XCTAssertEqual(try Data(contentsOf: native(b)), try Data(contentsOf: native(a)))
        let saved = root.appendingPathComponent("support/ChatBackups")
        XCTAssertTrue(try FileManager.default.subpathsOfDirectory(atPath: saved.path).contains { (try? Data(contentsOf: saved.appendingPathComponent($0))) == replaced })
    }

    @MainActor
    func testRestoringADeletedChatOpensClaudeWithIt() async throws {
        let a = space("A"), b = space("B")
        for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "one")], lastActivity: 100) }
        let model = try model([a, b])
        var opened: [URL?] = []
        model.openInstance = { _, _, url in opened.append(url); return .current }
        try deleteInClaude(a, at: 200)
        await model.openClaudeSpace(b.spaceID)
        XCTAssertEqual(model.notice, "Deleted 1 chat to match your other spaces. Deleted chats stay under Backups on the Chats page for 14 days.")
        XCTAssertTrue(model.chats.isEmpty)
        model.notice = nil
        model.running = [:]
        await model.reloadChatBackups()
        let backup = try XCTUnwrap(model.chatBackups.first)
        let transfer = try await model.prepareRestore(backup, in: b.spaceID)
        XCTAssertEqual(transfer.backup, backup)
        await model.continueChat(transfer)
        XCTAssertNil(model.notice)
        XCTAssertEqual(opened, [nil, ClaudeChats.continueURL(chatID: chatID)])
        XCTAssertEqual(model.chats.map(\.id), [chatID])
        model.running = [:]
        await model.openClaudeSpace(b.spaceID)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.chats.count, 1, "The deletion in A doesn't take it away again")
    }
}
