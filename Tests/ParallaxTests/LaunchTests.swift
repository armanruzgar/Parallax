import XCTest
@testable import Parallax

final class LaunchTextTests: XCTestCase {
    func testWordsFollowShellQuoting() throws {
        XCTAssertEqual(try LaunchText.words(#"--a=1 'two words' "x\"y" C:\\dir"#), ["--a=1", "two words", #"x"y"#, #"C:\dir"#])
        XCTAssertEqual(try LaunchText.words(#""C:\dir" "a\$b""#), [#"C:\dir"#, "a$b"])
        XCTAssertEqual(try LaunchText.words("  "), [])
        XCTAssertEqual(try LaunchText.words("''"), [""])
        XCTAssertThrowsError(try LaunchText.words("'open"))
        XCTAssertThrowsError(try LaunchText.words("\"open"))
    }

    func testQuoteRoundTrips() throws {
        let words = ["plain", "with space", "it's", "", "--user-data-dir=/Library/Application Support/X"]
        XCTAssertEqual(try LaunchText.words(LaunchText.join(words)), words)
    }

    func testEnvironmentParsing() {
        let parsed = LaunchText.environment("""
        # comment
        A=1
        B=two=parts
        unset C
        A=3
        bad-key=x
        """)
        XCTAssertEqual(parsed.values, ["A": "3", "B": "two=parts"])
        XCTAssertEqual(parsed.unset, ["C"])
    }

    func testQuotedEnvironmentValues() {
        let values = LaunchText.environment("A=\"some value\"\nB='\"text\"'\nC='single'").values
        XCTAssertEqual(values["A"], "some value")
        XCTAssertEqual(values["B"], "\"text\"")
        XCTAssertEqual(values["C"], "single")
    }

    func testBundleDetectionUsesContents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        XCTAssertEqual(AppKind.detect(bundleID: "notion.id", bundleURL: root), .chromium)
        XCTAssertEqual(AppKind.detect(bundleID: "example.operator"), .other)
        XCTAssertEqual(AppKind.detect(bundleID: "com.google.chrome.fake"), .chromium)
        XCTAssertEqual(AppKind.detect(bundleID: "com.google.chromefake"), .other)
    }

    func testRemovingOption() {
        XCTAssertEqual(["--user-data-dir=/x", "--keep", "--user-data-dir", "/y", "z"].removingOption(["--user-data-dir"]), ["--keep", "z"])
        XCTAssertEqual(LaunchText.removingEnvironment(["CODEX_HOME"], from: "CODEX_HOME=/x\nKEEP=1\nunset CODEX_HOME"), "KEEP=1")
    }
}

final class LaunchPlanTests: XCTestCase {
    private let parent = ["PATH": "/opt/bin", "LANG": "en_US.UTF-8", "SECRET": "s", "CODEX_HOME": "/leak", "VSCODE_PORTABLE": "/p", "DYLD_X": "1"]

    private func app(_ kind: AppKind, shared: Bool = false) -> ManagedApp {
        ManagedApp(name: "App", path: "/Applications/App.app", bundleID: "com.example.app", kind: kind, dataFolder: "/data/app", sharedCodexHistory: shared)
    }

    private func space(arguments: String = "", environment: String = "", inherit: Bool = false) -> Space {
        Space(name: "Work", folder: "/data/app/Profiles/s1", arguments: arguments, environment: environment, inheritEnvironment: inherit)
    }

    func testUnsetOverridesParentEnvironment() throws {
        let plan = try LaunchPlanner.plan(app: app(.other), space: space(environment: "unset SECRET\nunset ABSENT"), parentEnvironment: parent, home: "/tmp")
        XCTAssertEqual(plan.environment["SECRET"], "")
        XCTAssertNil(plan.environment["ABSENT"])
    }

    func testClaudeGetsUserDataAndConfigFolder() throws {
        let plan = try LaunchPlanner.plan(app: app(.claude), space: space(arguments: "--flag"), parentEnvironment: parent, home: "/Users/me")
        XCTAssertEqual(plan.arguments, ["--flag", "--user-data-dir=/data/app/Profiles/s1/UserData"])
        XCTAssertEqual(plan.environment["CLAUDE_CONFIG_DIR"], "/data/app/Profiles/s1/UserData/ClaudeConfig")
        XCTAssertEqual(plan.folders, ["/data/app/Profiles/s1/UserData", "/data/app/Profiles/s1/UserData/ClaudeConfig"])
        XCTAssertTrue(plan.newInstance)
        XCTAssertEqual(plan.environment["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        XCTAssertEqual(plan.environment["LANG"], "en_US.UTF-8")
        XCTAssertNil(plan.environment["SECRET"])
        XCTAssertNil(plan.environment["CODEX_HOME"])
        XCTAssertEqual(plan.environment["HOME"], "/Users/me")
    }

    func testExplicitSettingsWin() throws {
        let plan = try LaunchPlanner.plan(
            app: app(.claude),
            space: space(arguments: "--user-data-dir=~/Custom", environment: "CLAUDE_CONFIG_DIR=~/Config"),
            parentEnvironment: parent, home: "/Users/me"
        )
        XCTAssertEqual(plan.arguments, ["--user-data-dir=/Users/me/Custom"])
        XCTAssertEqual(plan.environment["CLAUDE_CONFIG_DIR"], "/Users/me/Config")
        XCTAssertEqual(plan.folders, [])
    }

    func testCodexSeparateAndShared() throws {
        let separate = try LaunchPlanner.plan(app: app(.codex), space: space(environment: "CODEX_HOME=/accounts/a"), parentEnvironment: parent)
        XCTAssertEqual(separate.environment["CODEX_HOME"], "/accounts/a")
        XCTAssertEqual(separate.arguments, ["--user-data-dir=/data/app/Profiles/s1/UserData"])

        let generated = try LaunchPlanner.plan(app: app(.codex), space: space(), parentEnvironment: parent)
        XCTAssertEqual(generated.environment["CODEX_HOME"], "/data/app/Profiles/s1/CodexHome")

        let shared = try LaunchPlanner.plan(
            app: app(.codex, shared: true),
            space: space(arguments: "--user-data-dir=/x", environment: "CODEX_HOME=/accounts/a\nCODEX_SQLITE_HOME=/s"),
            parentEnvironment: parent, home: "/Users/me"
        )
        XCTAssertEqual(shared.arguments, [])
        XCTAssertEqual(shared.environment["CODEX_HOME"], "/Users/me/.codex")
        XCTAssertNil(shared.environment["CODEX_SQLITE_HOME"])
        XCTAssertFalse(shared.newInstance)
        XCTAssertEqual(shared.folders, [])
    }

    func testVSCodeAndFirefox() throws {
        let code = try LaunchPlanner.plan(app: app(.vscode), space: space(arguments: "-- file"), parentEnvironment: parent)
        XCTAssertEqual(code.arguments, ["--user-data-dir=/data/app/Profiles/s1/UserData", "--extensions-dir=/data/app/Profiles/s1/Extensions", "--", "file"])

        let firefox = try LaunchPlanner.plan(app: app(.firefox), space: space(), parentEnvironment: parent)
        XCTAssertEqual(firefox.arguments, ["-profile", "/data/app/Profiles/s1/FirefoxProfile", "-no-remote"])

        let chosen = try LaunchPlanner.plan(app: app(.firefox), space: space(arguments: "-P work"), parentEnvironment: parent)
        XCTAssertEqual(chosen.arguments, ["-P", "work", "-no-remote"])
    }

    func testInheritedEnvironmentDropsRedirectingVariables() throws {
        let plan = try LaunchPlanner.plan(app: app(.vscode), space: space(inherit: true), parentEnvironment: parent)
        XCTAssertEqual(plan.environment["SECRET"], "s")
        XCTAssertEqual(plan.environment["PATH"], "/opt/bin")
        XCTAssertNil(plan.environment["VSCODE_PORTABLE"])
        XCTAssertNil(plan.environment["CODEX_HOME"])
        XCTAssertNil(plan.environment["DYLD_X"])
    }

    func testUnsetRemovesVariable() throws {
        let plan = try LaunchPlanner.plan(app: app(.chromium), space: space(environment: "LANG=fr\nunset LANG"), parentEnvironment: parent)
        XCTAssertEqual(plan.environment["LANG"], "")
    }

    func testIsolationMarker() {
        XCTAssertEqual(LaunchPlanner.isolationMarker(app: app(.claude), space: space()), "/data/app/Profiles/s1/UserData")
        XCTAssertEqual(LaunchPlanner.isolationMarker(app: app(.chromium), space: space(arguments: "--user-data-dir=/other")), "/other")
        XCTAssertNil(LaunchPlanner.isolationMarker(app: app(.other), space: space()))
    }

    @MainActor
    func testSplitPathsAndFirefoxAliasesMatchRunningArguments() throws {
        for (kind, option) in [(AppKind.chromium, "--user-data-dir"), (.firefox, "--profile")] {
            let args = [option, "/custom profile"]
            XCTAssertEqual(LaunchPlanner.isolationMarker(app: app(kind), space: space(arguments: LaunchText.join(args))), "/custom profile")
            XCTAssertEqual(Launcher.folderArguments(args, kind: kind), ["/custom profile"])
            let plan = try LaunchPlanner.plan(app: app(kind), space: space(arguments: "\(option) ~/custom"), parentEnvironment: parent, home: "/Users/me")
            XCTAssertTrue(plan.arguments.contains(kind == .firefox ? "/Users/me/custom" : "\(option)=/Users/me/custom"))
            let equals = try LaunchPlanner.plan(app: app(kind), space: space(arguments: "\(option)=~/custom"), parentEnvironment: parent, home: "/Users/me")
            XCTAssertTrue(equals.arguments.contains("\(option)=/Users/me/custom"))
        }
        XCTAssertNil(LaunchPlanner.isolationMarker(app: app(.firefox), space: space(arguments: "-P named")))
    }

    @MainActor
    func testInstancesOutsideSpacesRequireReadableArgumentsWithoutUserData() {
        XCTAssertTrue(Launcher.isOutsideSpaces(["Claude", "--flag"], kind: .claude))
        XCTAssertFalse(Launcher.isOutsideSpaces(["Claude", "--user-data-dir=/space/UserData"], kind: .claude))
        XCTAssertFalse(Launcher.isOutsideSpaces(["Claude", "--user-data-dir", "/space/UserData"], kind: .claude))
        XCTAssertFalse(Launcher.isOutsideSpaces(nil, kind: .claude))
    }

    func testOptionsAfterSeparatorArePositional() throws {
        let words = ["--", "--user-data-dir=~/operand"]
        XCTAssertFalse(words.containsOption(LaunchPlanner.userDataOptions))
        XCTAssertNil(words.optionValue(LaunchPlanner.userDataOptions))
        XCTAssertEqual(words.removingOption(LaunchPlanner.userDataOptions), words)
        let plan = try LaunchPlanner.plan(app: app(.chromium), space: space(arguments: LaunchText.join(words)), parentEnvironment: parent)
        XCTAssertEqual(plan.arguments, ["--user-data-dir=/data/app/Profiles/s1/UserData"] + words)
    }

    func testDetection() {
        XCTAssertEqual(AppKind.detect(bundleID: "com.openai.codex"), .codex)
        XCTAssertEqual(AppKind.detect(bundleID: "com.anthropic.claudefordesktop"), .claude)
        XCTAssertEqual(AppKind.detect(bundleID: "com.google.Chrome"), .chromium)
        XCTAssertEqual(AppKind.detect(bundleID: "com.todesktop.230313mzl4w4u92"), .vscode)
        XCTAssertEqual(AppKind.detect(bundleID: "org.mozilla.firefox"), .firefox)
        XCTAssertEqual(AppKind.detect(bundleID: "company.thebrowser.Browser"), .other)
    }
}

final class ModelLaunchTests: XCTestCase {
    @MainActor
    func testConcurrentLaunchesOnlyOpenOnceAndFailureAllowsRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parallax-launch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = MemoryDefaults()
        let model = AppModel(support: root, defaults: defaults, startServices: false, hooks: testHooks())
        let space = Space(name: "Test", folder: root.appendingPathComponent("space").path)
        let app = ManagedApp(name: "Test", path: root.appendingPathComponent("Missing.app").path,
                             kind: .chromium, dataFolder: root.path, spaces: [space])
        model.apps = [app]
        var calls = 0
        var finish: CheckedContinuation<Void, Never>?
        var first: Task<Void, Never>?
        await withCheckedContinuation { started in
            model.openInstance = { _, _, _ in
                calls += 1
                await withCheckedContinuation { continuation in
                    finish = continuation
                    started.resume()
                }
                throw LaunchError.appMissing("Synthetic app")
            }
            first = Task { await model.open(space.id, in: app.id) }
        }
        await model.open(space.id, in: app.id)
        await model.open(space.id, in: app.id, continueURL: URL(string: "claude://synthetic"))
        XCTAssertEqual(calls, 1)
        finish?.resume()
        await first?.value
        model.openInstance = { _, _, _ in
            calls += 1
            throw LaunchError.appMissing("Synthetic app")
        }
        await model.open(space.id, in: app.id)
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testEmptyQuitWaitAndStopWaiting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parallax-quit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = MemoryDefaults()
        let model = AppModel(support: root, defaults: defaults, startServices: false, hooks: testHooks())
        let result = await model.quitAndWait([], timeout: .zero)
        XCTAssertTrue(result)
        XCTAssertFalse(model.waitingForQuit)
        model.waitingForQuit = true
        model.stopWaitingForQuit()
        XCTAssertFalse(model.waitingForQuit)
    }
}
