import XCTest
@testable import Parallax

@MainActor
final class AccountRegressionTests: XCTestCase {
    func testRemovalSignsOutAndTrashesPrivateFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); unsetenv("PARALLAX_SUPPORT_DIR") }
        setenv("PARALLAX_SUPPORT_DIR", root.path, 1)
        var hooks = testHooks()
        var trashed: URL?
        hooks.trash = { trashed = $0 }
        let model = AppModel(support: root, defaults: MemoryDefaults(), startServices: false, hooks: hooks)
        let account = UsageAccount(provider: .codex, label: "Work")
        model.accounts = [account]
        try FileManager.default.createDirectory(at: account.homeFolder, withIntermediateDirectories: true)
        var loggedOut = false
        model.logout = { _ in loggedOut = true }
        await model.removeAccount(account.id)
        XCTAssertTrue(loggedOut)
        XCTAssertEqual(trashed, account.homeFolder.deletingLastPathComponent())
        XCTAssertTrue(model.accounts.isEmpty)
    }

    func testWrongAndFailedSignIns() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); unsetenv("PARALLAX_SUPPORT_DIR") }
        setenv("PARALLAX_SUPPORT_DIR", root.path, 1)
        let model = AppModel(support: root, defaults: MemoryDefaults(), startServices: false, hooks: testHooks())
        model.signInStatus = { _ in ProviderStatus(email: "other@example.com", windows: []) }
        await model.addAccount(provider: .claude, label: "Work", email: "work@example.com")
        XCTAssertTrue(model.notice?.contains("other@example.com, not work@example.com") == true)
        await model.addAccount(provider: .claude, label: "Work", email: "other@example.com")
        XCTAssertEqual(model.accounts.count, 1)
        model.signInStatus = { _ in throw CancellationError() }
        await model.addAccount(provider: .codex, label: "Other", email: "new@example.com")
        XCTAssertEqual(model.accounts.count, 1)
    }

    func testFailedAttemptIsNotRetriedUntilStale() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(support: root, defaults: MemoryDefaults(), startServices: false, hooks: testHooks())
        let now = Date()
        model.now = { now }
        model.accounts = [UsageAccount(provider: .codex, label: "Work", lastRefreshed: now.addingTimeInterval(-1000), signedIn: true)]
        var calls = 0
        model.readStatus = { _ in calls += 1; throw ProviderError.timedOut }
        await model.refreshAllAccounts(onlyIfStale: true)
        await model.refreshAllAccounts(onlyIfStale: true)
        XCTAssertEqual(calls, 1)
    }

    func testPercentDoesNotRoundUpToFull() {
        XCTAssertEqual(usagePercent(99.6), 99)
        XCTAssertEqual(usagePercent(100), 100)
    }
}

final class ProviderRegressionTests: XCTestCase {
    func testVersionBeatsFileDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func tool(_ version: String, _ date: Date) throws -> URL {
            let folder = root.appendingPathComponent("claude/versions/\(version)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("claude")
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755, .modificationDate: date], ofItemAtPath: file.path)
            return file
        }
        let old = try tool("2.1.9", Date())
        let new = try tool("2.1.10", Date(timeIntervalSince1970: 1))
        XCTAssertEqual(ProviderCLI.locate("claude", home: root.path, directories: [old.deletingLastPathComponent().path, new.deletingLastPathComponent().path]), new)
    }

    func testCodexCloseAllowsProcessToFinish() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("server")
        let marker = root.appendingPathComponent("done")
        try Data("#!/bin/sh\ncat >/dev/null\ndd if=/dev/zero bs=65536 count=32 2>/dev/null\nsleep 1\ntouch '\(marker.path)'\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let session = try CodexSession(codexHome: root, executable: script)
        session.close()
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }
}

@MainActor
final class AccountCleanupTests: XCTestCase {
    func withModel(_ body: (AppModel, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("PARALLAX_SUPPORT_DIR", root.path, 1)
        defer { unsetenv("PARALLAX_SUPPORT_DIR"); try? FileManager.default.removeItem(at: root) }
        try await body(AppModel(support: root, defaults: MemoryDefaults(), startServices: false, hooks: testHooks()), root)
    }

    func testSpaceUsesSessionFolder() async throws {
        try await withModel { model, root in
            let account = UsageAccount(provider: .codex, label: "Work")
            try FileManager.default.createDirectory(at: account.homeFolder, withIntermediateDirectories: true)
            let login = account.homeFolder.appendingPathComponent("auth.json")
            try Data("{}".utf8).write(to: login)
            var space = Space(name: "Space", folder: root.appendingPathComponent("space").path)
            space.environment = "CODEX_HOME=\(account.homeFolder.path)"
            model.apps = [ManagedApp(name: "Codex", path: root.path, kind: .codex, dataFolder: root.path, spaces: [space])]
            model.accounts = [account]
            var logout = 0, trash = 0
            model.logout = { _ in logout += 1 }
            model.hooks.trash = { _ in trash += 1 }
            await model.removeAccount(account.id)
            XCTAssertEqual(logout, 0); XCTAssertEqual(trash, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: login.path))
            XCTAssertTrue(model.accounts.isEmpty); XCTAssertNil(model.notice)
        }
    }

    func testRemovalFailuresAndAbsentFolder() async throws {
        try await withModel { model, _ in
            let account = UsageAccount(provider: .claude, label: "Work")
            try FileManager.default.createDirectory(at: account.homeFolder, withIntermediateDirectories: true)
            model.accounts = [account]
            var trash = 0
            model.logout = { _ in throw ProviderError.failed("logout failed") }
            model.hooks.trash = { _ in trash += 1; throw ProviderError.failed("trash failed") }
            await model.removeAccount(account.id)
            XCTAssertEqual(trash, 1); XCTAssertTrue(model.accounts.isEmpty)
            XCTAssertTrue(model.notice?.contains("logout failed") == true)
            XCTAssertTrue(model.notice?.contains("Keychain") == true)
            XCTAssertTrue(model.notice?.contains("trash failed") == true)
            try FileManager.default.removeItem(at: account.sessionFolder)
            model.notice = nil; model.accounts = [account]
            var calls = 0
            model.logout = { _ in calls += 1 }
            await model.removeAccount(account.id)
            XCTAssertEqual(calls, 0); XCTAssertNil(model.notice); XCTAssertTrue(model.accounts.isEmpty)
        }
    }

    func testRemovalWaitsForCheckAndOnlyRunsOnce() async throws {
        try await withModel { model, _ in
            let account = UsageAccount(provider: .codex, label: "Work", signedIn: true)
            try FileManager.default.createDirectory(at: account.homeFolder, withIntermediateDirectories: true)
            model.accounts = [account]
            var continuation: CheckedContinuation<ProviderStatus, Error>?
            var cancelled = false, logouts = 0
            model.readStatus = { _ in
                let status = try await withCheckedThrowingContinuation { continuation = $0 }
                cancelled = Task.isCancelled
                return status
            }
            model.logout = { _ in logouts += 1 }
            model.hooks.trash = { _ in }
            let check = Task { await model.refresh(account.id) }
            while continuation == nil { await Task.yield() }
            let first = Task { await model.removeAccount(account.id) }
            try await Task.sleep(for: .milliseconds(100))
            let second = Task { await model.removeAccount(account.id) }
            first.cancel()
            await second.value
            XCTAssertEqual(logouts, 0); XCTAssertFalse(cancelled)
            continuation?.resume(returning: ProviderStatus(windows: []))
            await check.value; await first.value
            XCTAssertEqual(logouts, 1); XCTAssertFalse(cancelled); XCTAssertTrue(model.accounts.isEmpty)
        }
    }

    func testAddingAndAutomaticCleanup() async throws {
        try await withModel { model, root in
            var continuation: CheckedContinuation<ProviderStatus, Error>?
            var calls = 0
            model.signInStatus = { _ in calls += 1; return try await withCheckedThrowingContinuation { continuation = $0 } }
            let first = Task { await model.addAccount(provider: .codex, label: "One", email: "a@example.com") }
            while continuation == nil { await Task.yield() }
            await model.addAccount(provider: .codex, label: "Two", email: " A@example.com ")
            XCTAssertEqual(calls, 1); XCTAssertEqual(model.accounts.count, 1)
            continuation?.resume(returning: ProviderStatus(email: "a@example.com", windows: [], usageError: "check failed"))
            await first.value
            XCTAssertTrue(model.accounts[0].signedIn); XCTAssertEqual(model.accounts[0].lastError, "check failed")
            await model.addAccount(provider: .codex, label: "Two", email: "a@example.com")
            XCTAssertEqual(calls, 1); XCTAssertTrue(model.notice?.contains("already") == true)
            model.signInStatus = { account in
                try FileManager.default.createDirectory(at: account.homeFolder, withIntermediateDirectories: true)
                return ProviderStatus(email: "a@example.com", windows: [])
            }
            var logouts = 0, trashes = 0
            model.logout = { _ in logouts += 1 }
            model.hooks.trash = { _ in trashes += 1 }
            let backup = root.appendingPathComponent("state.backup.json")
            try Data("backup".utf8).write(to: backup)
            await model.addAccount(provider: .codex, label: "Duplicate", email: "b@example.com")
            XCTAssertEqual(model.accounts.count, 1); XCTAssertEqual(logouts, 1); XCTAssertEqual(trashes, 1)
            XCTAssertEqual(try Data(contentsOf: backup), Data("backup".utf8))
            model.signInStatus = { account in
                try FileManager.default.createDirectory(at: account.homeFolder, withIntermediateDirectories: true)
                throw ProviderError.failed("login failed")
            }
            await model.addAccount(provider: .claude, label: "Fail")
            XCTAssertEqual(model.accounts.count, 1); XCTAssertEqual(model.notice, "login failed")
            XCTAssertEqual(logouts, 2); XCTAssertEqual(trashes, 2)
            XCTAssertEqual(try Data(contentsOf: backup), Data("backup".utf8))
            model.notice = "previous"
            model.signInStatus = { account in
                try FileManager.default.createDirectory(at: account.homeFolder, withIntermediateDirectories: true)
                throw CancellationError()
            }
            await model.addAccount(provider: .claude, label: "Cancel")
            XCTAssertEqual(model.notice, "previous"); XCTAssertEqual(model.accounts.count, 1)
            XCTAssertEqual(logouts, 3); XCTAssertEqual(trashes, 3)
            model.signInStatus = { _ in throw ProviderError.failed("again failed") }
            await model.signIn(model.accounts[0].id)
            XCTAssertEqual(model.accounts.count, 1); XCTAssertEqual(model.accounts[0].lastError, "again failed")
        }
    }

    func testResetText() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(resetText(now.addingTimeInterval(7200), now: now), "Resets in 2 hours")
        XCTAssertEqual(resetText(now.addingTimeInterval(-7200), now: now), "Reset 2 hours ago")
        XCTAssertEqual(relativeTime(now.addingTimeInterval(-7200), now: now), "2 hours ago")
        XCTAssertEqual(relativeTime(now.addingTimeInterval(40), now: now), "now", "Pages update once a minute")
    }
}

extension ProviderRegressionTests {
    func testToolLayoutsAndFallbacks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func file(_ path: String, date: TimeInterval = 1) throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755, .modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
            return url
        }
        func link(_ target: URL, _ path: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            return url
        }
        func package(_ folder: String, name: String, version: String) throws {
            let url = root.appendingPathComponent(folder).appendingPathComponent("package.json")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["name": name, "version": version]).write(to: url)
        }
        let unknown = try file("unknown/claude", date: 1000)
        let native = try file(".local/share/claude/versions/2.1.325")
        let nativeLink = try link(native, ".local/bin/claude")
        let caskFile = try file("opt/homebrew/Caskroom/claude/2.1.400/claude")
        let caskLink = try link(caskFile, "cask-bin/claude")
        let npmFile = try file(".nvm/versions/node/v24.0.0/lib/node_modules/@anthropic-ai/claude-code/cli.js")
        try package(".nvm/versions/node/v24.0.0/lib/node_modules/@anthropic-ai/claude-code", name: "@anthropic-ai/claude-code", version: "2.1.500-alpha.3")
        let npmLink = try link(npmFile, "nvm-bin/claude")
        let bunFile = try file(".bun/install/global/node_modules/@anthropic-ai/claude-code/cli.js")
        try package(".bun/install/global/node_modules/@anthropic-ai/claude-code", name: "@anthropic-ai/claude-code", version: "2.1.600+build")
        let bunLink = try link(bunFile, ".bun/bin/claude")
        func pick(_ candidates: [URL]) -> URL? {
            ProviderCLI.locate("claude", home: root.path, directories: candidates.map { $0.deletingLastPathComponent().path })
        }
        XCTAssertEqual(pick([unknown, nativeLink]), nativeLink)
        XCTAssertEqual(pick([nativeLink, caskLink]), caskLink)
        XCTAssertEqual(pick([caskLink, npmLink]), npmLink)
        XCTAssertEqual(pick([npmLink, bunLink]), bunLink)
        let nodeFile = try file(".nvm/versions/node/99.0.0/bin/claude", date: 2)
        XCTAssertEqual(pick([nodeFile, nativeLink]), nativeLink)
        let unknownOld = try file("unknown-old/claude", date: 5)
        XCTAssertEqual(pick([unknownOld, unknown]), unknown)
        let homebrew = try file("opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js")
        try package("opt/homebrew/lib/node_modules/@openai/codex", name: "@openai/codex", version: "0.161.0-alpha.3")
        let homebrewLink = try link(homebrew, "brew-bin/codex")
        let older = try file("opt/homebrew/Caskroom/codex/0.160.1/codex", date: 100)
        XCTAssertEqual(ProviderCLI.locate("codex", home: root.path, directories: [older.deletingLastPathComponent().path, homebrewLink.deletingLastPathComponent().path]), homebrewLink)
    }
}
