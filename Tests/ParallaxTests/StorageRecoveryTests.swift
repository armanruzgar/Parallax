import AppKit
import XCTest
@testable import Parallax

@MainActor
final class StorageRecoveryTests: ChatFixture {
    private func model(_ folder: URL) -> AppModel {
        AppModel(support: folder, defaults: MemoryDefaults(), startServices: false, hooks: testHooks())
    }

    func testLastGoodRecoveryKeepsDamagedStateAndResumesSaving() throws {
        let support = root.appendingPathComponent("support")
        let original = model(support)
        original.apps = [ManagedApp(name: "Saved", path: "/tmp/app", kind: .claude, dataFolder: root.path)]
        original.save()
        _ = model(support)
        let state = support.appendingPathComponent("state.json")
        let broken = Data("{broken".utf8)
        try broken.write(to: state)
        let restored = model(support)
        XCTAssertNotNil(restored.recoveryDate)
        restored.restoreState()
        XCTAssertEqual(restored.apps.first?.name, "Saved")
        let files = try FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
        let damaged = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("state.damaged-") })
        XCTAssertEqual(try Data(contentsOf: damaged), broken)
        restored.apps[0].name = "Changed"
        restored.save()
        XCTAssertEqual(model(support).apps.first?.name, "Changed")
    }

    func testNewestValidBackupAndNotNow() throws {
        let support = root.appendingPathComponent("support")
        let first = model(support)
        first.apps = [ManagedApp(name: "First", path: "/tmp/app", kind: .claude, dataFolder: root.path)]
        first.save()
        _ = model(support)
        let state = support.appendingPathComponent("state.json")
        first.apps[0].name = "Second"
        first.save()
        let backup = support.appendingPathComponent("state.backup.json")
        try Data(contentsOf: state).write(to: backup)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: support.appendingPathComponent("state.last-good.json").path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 20)], ofItemAtPath: backup.path)
        let broken = Data("broken".utf8)
        try broken.write(to: state)
        let pending = model(support)
        XCTAssertNotNil(pending.recoveryDate)
        pending.dismissRecovery()
        pending.save()
        XCTAssertEqual(try Data(contentsOf: state), broken)
        let restored = model(support)
        restored.restoreState()
        XCTAssertEqual(restored.apps.first?.name, "Second")
    }

    func testFailedRestoreLeavesDamagedStateUntouched() throws {
        let support = root.appendingPathComponent("support")
        let initial = model(support)
        initial.save()
        _ = model(support)
        let state = support.appendingPathComponent("state.json")
        let damaged = Data("bad".utf8)
        try damaged.write(to: state)
        let pending = model(support)
        try FileManager.default.removeItem(at: support.appendingPathComponent("state.last-good.json"))
        pending.restoreState()
        XCTAssertEqual(try Data(contentsOf: state), damaged)
        pending.save()
        XCTAssertEqual(try Data(contentsOf: state), damaged)
        XCTAssertNotNil(pending.notice)
    }

    func testExistingClaudeFolderUsesAccountName() throws {
        let m = model(root.appendingPathComponent("support"))
        let app = ManagedApp(name: "Claude", path: "/tmp/app", kind: .claude, dataFolder: root.path)
        m.apps = [app]
        let folder = root.appendingPathComponent("saved")
        let config = folder.appendingPathComponent("UserData/ClaudeConfig")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("{\"oauthAccount\":{\"emailAddress\":\"person@example.com\"}}".utf8).write(to: config.appendingPathComponent(".claude.json"))
        let space = try m.addExistingFolder(folder, to: app.id)
        XCTAssertEqual(space.name, "person@example.com")
    }

    func testNoRecoveryForUnusableCopyOrOtherVersion() throws {
        let support = root.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let state = support.appendingPathComponent("state.json")
        try Data("bad".utf8).write(to: state)
        try Data("bad".utf8).write(to: support.appendingPathComponent("state.backup.json"))
        XCTAssertNil(model(support).recoveryDate)
        try JSONEncoder().encode(SavedState()).write(to: support.appendingPathComponent("state.backup.json"))
        for other in ["{\"version\":2,\"apps\":[],\"accounts\":[]}", "{\"version\":2,\"spaces\":{}}"] {
            try Data(other.utf8).write(to: state)
            XCTAssertNil(model(support).recoveryDate, "Another version's file isn't damaged")
        }
        for damaged in ["{\"version\":1,\"spaces\":{}}", "{\"apps\":[]}", "{"] {
            try Data(damaged.utf8).write(to: state)
            XCTAssertNotNil(model(support).recoveryDate, damaged)
        }
    }

    func testRestoredSpacesThatAreOpenShowAsRunning() throws {
        let support = root.appendingPathComponent("support")
        let space = Space(name: "Open", folder: root.appendingPathComponent("open").path)
        let original = model(support)
        original.apps = [ManagedApp(name: "Saved", path: "/tmp/app", kind: .claude, dataFolder: root.path, spaces: [space])]
        original.save()
        _ = model(support)
        try Data("{broken".utf8).write(to: support.appendingPathComponent("state.json"))
        let restored = model(support)
        let instance = NSRunningApplication.current
        restored.hooks.isTerminated = { _ in false }
        restored.hooks.discoverRunningSpaces = { apps in Dictionary(uniqueKeysWithValues: apps.flatMap(\.spaces).map { ($0.id, instance) }) }
        restored.restoreState()
        XCTAssertEqual(Array(restored.running.keys), [space.id])
    }

    func testAskingWhetherAFolderIsClosedDoesNotUpdateTheWindow() {
        let m = model(root.appendingPathComponent("support"))
        let open = UUID(), instance = NSRunningApplication.current
        m.hooks.isTerminated = { _ in false }
        m.hooks.discoverRunningSpaces = { _ in [open: instance] }
        _ = m.cleanupBlockerNames(for: root)
        XCTAssertEqual(Array(m.running.keys), [open])
        let assigned = expectation(description: "running was assigned")
        assigned.isInverted = true
        withObservationTracking { _ = m.running } onChange: { assigned.fulfill() }
        XCTAssertEqual(m.cleanupBlockerNames(for: root), [])
        wait(for: [assigned], timeout: 0.1)
    }

    func testStorageCountsACustomFolderOfAnyApp() async throws {
        let m = model(root.appendingPathComponent("support"))
        let custom = root.appendingPathComponent("custom")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100_000).write(to: custom.appendingPathComponent("History"))
        let space = Space(name: "Browser", folder: root.appendingPathComponent("space").path, arguments: "--user-data-dir=\(custom.path)")
        m.apps = [ManagedApp(name: "Browser", path: "/tmp/app", kind: .chromium, dataFolder: root.path, spaces: [space])]
        await m.measureStorage()
        XCTAssertGreaterThanOrEqual(m.storage[space.id]?.total ?? 0, 100_000)
    }

    func testAddingExistingFolderAndRejectingOverlaps() throws {
        let support = root.appendingPathComponent("support")
        let m = model(support)
        let app = ManagedApp(name: "App", path: "/tmp/app", kind: .claude, dataFolder: root.path)
        m.apps = [app]
        let folder = root.appendingPathComponent("saved")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("UserData"), withIntermediateDirectories: true)
        let added = try m.addExistingFolder(folder, to: app.id)
        XCTAssertEqual(added.name, "Restored space")
        XCTAssertEqual(added.folder, folder.path)
        XCTAssertThrowsError(try m.addExistingFolder(folder, to: app.id))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("UserData"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try m.addExistingFolder(root, to: app.id))
        let nested = folder.appendingPathComponent("UserData/nested")
        try FileManager.default.createDirectory(at: nested.appendingPathComponent("UserData"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try m.addExistingFolder(nested, to: app.id))
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        XCTAssertThrowsError(try m.addExistingFolder(alias, to: app.id))
        XCTAssertThrowsError(try m.addExistingFolder(root.appendingPathComponent("missing"), to: app.id))
        XCTAssertThrowsError(try m.addExistingFolder(support, to: app.id))
    }
}

private actor FirstOnly {
    private var calls = 0
    func check() -> Bool { calls += 1; return calls == 1 }
}

extension StorageRecoveryTests {
    func testCleanupRechecksBeforeEachDeletion() async throws {
        let data = root.appendingPathComponent("custom")
        for name in ["one", "two"] {
            let folder = data.appendingPathComponent("vm_bundles/\(name)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 20_000).write(to: folder.appendingPathComponent("disk"))
            let old = Date(timeIntervalSinceNow: -30 * 86_400)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.appendingPathComponent("disk").path)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.path)
        }
        let gate = FirstOnly()
        let freed = await Housekeeping.pruneCaches(userData: [data, data], now: Date(), isClosed: { _ in await gate.check() })
        XCTAssertGreaterThan(freed, 0)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: data.appendingPathComponent("vm_bundles").path)
        XCTAssertEqual(remaining.count, 1)
    }

    func testSharedFolderAndOutsideClaudeBlockCleanupAndVMRemoval() async throws {
        let support = root.appendingPathComponent("support")
        var hooks = testHooks()
        let instance = NSRunningApplication.current
        hooks.isTerminated = { _ in false }
        let m = AppModel(support: support, defaults: MemoryDefaults(), startServices: false, hooks: hooks)
        let data = root.appendingPathComponent("custom")
        let config = root.appendingPathComponent("config")
        let image = data.appendingPathComponent("vm_bundles/image")
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100_000).write(to: image.appendingPathComponent("disk"))
        let old = Date(timeIntervalSinceNow: -30 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: image.appendingPathComponent("disk").path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: image.path)
        let first = Space(name: "First", folder: root.appendingPathComponent("first").path, arguments: "--user-data-dir=\(data.path)", environment: "CLAUDE_CONFIG_DIR=\(config.path)")
        let second = Space(name: "Second", folder: root.appendingPathComponent("second").path, arguments: first.arguments, environment: first.environment)
        m.apps = [ManagedApp(name: "Claude", path: "/tmp/app", kind: .claude, dataFolder: root.path, spaces: [first, second])]
        m.launching.insert(second.id)
        _ = await m.cleanUpNow()
        await m.removeVMImage(first.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
        XCTAssertTrue(m.notice?.contains("Second") == true)
        m.launching.remove(second.id)
        m.hooks.discoverRunningSpaces = { _ in [second.id: instance] }
        _ = await m.cleanUpNow()
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
        m.hooks.discoverRunningSpaces = { _ in [:] }
        m.running = [:]
        m.hooks.runningInstances = { _ in [instance] }
        m.hooks.processArguments = { _ in (arguments: ["--user-data-dir=\(data.path)"], environment: ["CLAUDE_CONFIG_DIR": config.path]) }
        XCTAssertEqual(m.cleanupBlockerNames(for: data), ["Claude without a space"])
        _ = await m.cleanUpNow()
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
        m.hooks.runningInstances = { _ in [] }
    }
}

extension StorageRecoveryTests {
    func testCustomFoldersAreCleanedSharedAndVMRemoved() async throws {
        let m = model(root.appendingPathComponent("support"))
        let userData = root.appendingPathComponent("custom-data")
        let config = root.appendingPathComponent("custom-config")
        let otherConfig = root.appendingPathComponent("other-config")
        let image = userData.appendingPathComponent("vm_bundles/image")
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 100_000).write(to: image.appendingPathComponent("disk"))
        let old = Date(timeIntervalSinceNow: -30 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: image.appendingPathComponent("disk").path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: image.path)
        for folder in [config, otherConfig] {
            let file = folder.appendingPathComponent("projects/chat")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 9, count: 300_000).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
        let first = Space(name: "First", folder: root.appendingPathComponent("one").path, arguments: "--user-data-dir=\(userData.path)", environment: "CLAUDE_CONFIG_DIR=\(config.path)")
        let second = Space(name: "Second", folder: root.appendingPathComponent("two").path, environment: "CLAUDE_CONFIG_DIR=\(otherConfig.path)")
        m.apps = [ManagedApp(name: "Claude", path: "/tmp/app", kind: .claude, dataFolder: root.path, spaces: [first, second])]
        let freed = await m.cleanUpNow()
        XCTAssertGreaterThan(freed, 300_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
        let original = config.appendingPathComponent("projects/chat")
        let other = otherConfig.appendingPathComponent("projects/chat")
        XCTAssertEqual(Housekeeping.firstBlock(original), Housekeeping.firstBlock(other))
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        try Data([1]).write(to: image.appendingPathComponent("disk"))
        await m.removeVMImage(first.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
    }
}
