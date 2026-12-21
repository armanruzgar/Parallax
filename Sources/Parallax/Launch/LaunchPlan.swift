import Foundation

/// Everything needed to open one app instance for one space.
struct LaunchPlan: Equatable {
    var arguments: [String]
    var environment: [String: String]
    /// Folders Parallax owns and creates (mode 0700) before opening.
    var folders: [String]
    var newInstance: Bool
}

enum LaunchPlanner {
    static let userDataOptions = ["--user-data-dir", "-user-data-dir"]
    static let firefoxProfileOptions = ["-profile", "--profile", "-P", "--P", "-ProfileManager", "--ProfileManager", "-CreateProfile", "--CreateProfile"]
    private static let localeKeys: Set<String> = [
        "LANG", "LC_ADDRESS", "LC_ALL", "LC_COLLATE", "LC_CTYPE", "LC_IDENTIFICATION", "LC_MEASUREMENT",
        "LC_MESSAGES", "LC_MONETARY", "LC_NAME", "LC_NUMERIC", "LC_PAPER", "LC_TELEPHONE", "LC_TIME",
        "__CF_USER_TEXT_ENCODING",
    ]
    /// Variables that would silently redirect an app's data away from its space.
    static func isInheritedIdentity(_ key: String) -> Bool {
        key == "XRE_PROFILE_PATH" || ["CLAUDE", "ANTHROPIC_", "CODEX_", "VSCODE_", "ELECTRON_", "DYLD_", "LD_", "__XPC_DYLD_"].contains { key.hasPrefix($0) }
    }

    static func dropInheritedIdentity() {
        for key in ProcessInfo.processInfo.environment.keys where isInheritedIdentity(key) { unsetenv(key) }
    }

    static func pathProblems(app: ManagedApp, space: Space, home: String = NSHomeDirectory()) -> [String] {
        guard app.kind != .other, !(app.kind == .codex && app.sharedCodexHistory) else { return [] }
        var problems: [String] = []
        let words = Array(((try? LaunchText.words(space.arguments)) ?? []).prefix { $0 != "--" })
        let options = userDataOptions + ["--extensions-dir"] + (app.kind == .firefox ? ["-profile", "--profile"] : [])
        for (index, word) in words.enumerated() {
            for option in options where word == option || word.hasPrefix(option + "=") {
                let value = word == option ? (index + 1 < words.count ? words[index + 1] : "") : String(word.dropFirst(option.count + 1))
                if value.isEmpty || !expandTilde(value, home: home).hasPrefix("/") {
                    problems.append("\(option) needs an absolute folder path.")
                }
            }
        }
        let values = LaunchText.environment(space.environment).values
        for key in ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "XRE_PROFILE_PATH", "CODEX_ELECTRON_USER_DATA_PATH"] {
            if let value = values[key], !expandTilde(value, home: home).hasPrefix("/") {
                problems.append("\(key) needs an absolute folder path.")
            }
        }
        return problems
    }

    /// Builds the launch for a space. Pass `space: nil` to open the app with its own folders.
    static func plan(
        app: ManagedApp,
        space: Space?,
        parentEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) throws -> LaunchPlan {
        // The normal Claude app opens the way it does without Parallax. Setting its folders would lose its sign-in.
        let space = space?.isNormalClaude == true ? nil : space
        if let space, let problem = pathProblems(app: app, space: space, home: home).first {
            throw LaunchError.invalidSetting(problem)
        }
        var words = try LaunchText.words(space?.arguments ?? "")
        for index in words.indices {
            if words[index] == "--" { break }
            words[index] = expandPathTilde(words[index], home: home)
            if (userDataOptions + ["--extensions-dir", "-profile", "--profile"]).contains(words[index]), index + 1 < words.count {
                words[index + 1] = expandTilde(words[index + 1], home: home)
            }
        }
        if app.kind != .firefox && app.kind != .other {
            var index = 0
            while index < words.count, words[index] != "--" {
                if (userDataOptions + ["--extensions-dir"]).contains(words[index]), index + 1 < words.count {
                    words[index] += "=" + words.remove(at: index + 1)
                }
                index += 1
            }
        }
        let custom = LaunchText.environment(space?.environment ?? "")

        var environment: [String: String]
        if space?.inheritEnvironment == true {
            environment = parentEnvironment.filter { key, _ in
                !isInheritedIdentity(key)
            }
            if environment["PATH"] == nil { environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin" }
        } else {
            environment = parentEnvironment.filter { localeKeys.contains($0.key) }
            environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        environment["HOME"] = home
        environment["USER"] = NSUserName()
        environment["LOGNAME"] = NSUserName()
        environment["TMPDIR"] = NSTemporaryDirectory()
        for (key, value) in custom.values {
            environment[key] = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "XRE_PROFILE_PATH", "CODEX_ELECTRON_USER_DATA_PATH"].contains(key) ? expandTilde(value, home: home) : value
        }
        for key in custom.unset { environment[key] = parentEnvironment[key] == nil ? nil : "" }

        var folders: [String] = []
        var newInstance = true

        if app.kind == .codex && app.sharedCodexHistory {
            words = words.removingOption(userDataOptions)
            environment["CODEX_HOME"] = (home as NSString).appendingPathComponent(".codex")
            environment["CODEX_SQLITE_HOME"] = nil
            environment["CODEX_ELECTRON_USER_DATA_PATH"] = nil
            return LaunchPlan(arguments: words, environment: environment, folders: [], newInstance: false)
        }

        guard let space else {
            return LaunchPlan(arguments: words, environment: environment, folders: [], newInstance: newInstance)
        }
        let root = URL(fileURLWithPath: space.folder, isDirectory: true)
        let userData = root.appendingPathComponent("UserData").path

        func addUserData() {
            guard !words.containsOption(userDataOptions) else { return }
            insert("--user-data-dir=\(userData)", into: &words)
            folders.append(userData)
        }

        switch app.kind {
        case .claude:
            addUserData()
            if custom.values["CLAUDE_CONFIG_DIR"] == nil {
                let config = root.appendingPathComponent("UserData/ClaudeConfig").path
                environment["CLAUDE_CONFIG_DIR"] = config
                if !folders.contains(userData) { folders.append(userData) }
                folders.append(config)
            }
        case .codex:
            addUserData()
            let key = "CODEX_ELECTRON_USER_DATA_PATH"
            if custom.values[key] == nil, !custom.unset.contains(key),
               let dir = words.optionValue(userDataOptions), dir.hasPrefix("/") { environment[key] = dir }
            if custom.values["CODEX_HOME"] == nil {
                let codexHome = root.appendingPathComponent("CodexHome").path
                environment["CODEX_HOME"] = codexHome
                folders.append(codexHome)
            }
        case .chromium:
            addUserData()
        case .vscode:
            addUserData()
            if !words.containsOption(["--extensions-dir"]) {
                let extensions = root.appendingPathComponent("Extensions").path
                insert("--extensions-dir=\(extensions)", into: &words)
                folders.append(extensions)
            }
        case .firefox:
            if !words.containsOption(firefoxProfileOptions) && environment["XRE_PROFILE_PATH"] == nil {
                let profile = root.appendingPathComponent("FirefoxProfile").path
                insert("-profile", into: &words)
                insert(profile, into: &words)
                folders.append(profile)
            }
            if !words.contains("-no-remote") && !words.contains("--no-remote") { insert("-no-remote", into: &words) }
        case .other:
            newInstance = !words.isEmpty || !custom.values.isEmpty || !custom.unset.isEmpty
        }
        return LaunchPlan(arguments: words, environment: environment, folders: folders, newInstance: newInstance)
    }

    /// The data folder a running instance of this space would be using, for matching processes.
    static func isolationMarker(app: ManagedApp, space: Space) -> String? {
        if space.isNormalClaude { return space.folder }
        guard let words = try? LaunchText.words(space.arguments) else { return nil }
        let root = URL(fileURLWithPath: space.folder, isDirectory: true)
        let value: String
        switch app.kind {
        case .firefox:
            if let profile = words.optionValue(["-profile", "--profile"]) {
                value = profile
            } else if let profile = LaunchText.environment(space.environment).values["XRE_PROFILE_PATH"] {
                value = profile
            } else {
                guard !words.containsOption(firefoxProfileOptions) else { return nil }
                value = root.appendingPathComponent("FirefoxProfile").path
            }
        case .other:
            return nil
        default:
            value = words.optionValue(userDataOptions) ?? root.appendingPathComponent("UserData").path
        }
        return expandTilde(value, home: NSHomeDirectory())
    }

    private static func insert(_ word: String, into words: inout [String]) {
        if let separator = words.firstIndex(of: "--") { words.insert(word, at: separator) } else { words.append(word) }
    }

    static func expandTilde(_ value: String, home: String) -> String {
        if value == "~" { return home }
        if value.hasPrefix("~/") { return home + value.dropFirst() }
        return value
    }

    private static func expandPathTilde(_ word: String, home: String) -> String {
        for option in userDataOptions + ["--extensions-dir", "-profile", "--profile"] where word.hasPrefix(option + "=~") {
            return option + "=" + expandTilde(String(word.dropFirst(option.count + 1)), home: home)
        }
        return word
    }
}
