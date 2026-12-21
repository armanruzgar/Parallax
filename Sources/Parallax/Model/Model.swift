import Foundation

/// How an app is isolated per space.
enum AppKind: String, Codable, CaseIterable, Sendable {
    case claude
    case codex
    case chromium
    case vscode
    case firefox
    case other

    var label: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .chromium: "Chromium browser or Electron app"
        case .vscode: "VS Code family"
        case .firefox: "Firefox"
        case .other: "Other (no isolation)"
        }
    }

    static func detect(bundleID: String?, bundleURL: URL? = nil) -> AppKind {
        let bundle = bundleID?.lowercased() ?? ""
        if bundle == "com.anthropic.claudefordesktop" || bundle.hasPrefix("com.anthropic.claudefordesktop.") { return .claude }
        if bundle == "com.openai.codex" || bundle.hasPrefix("com.openai.codex.") { return .codex }
        if bundle.hasPrefix("org.mozilla.") { return .firefox }
        if bundle == "company.thebrowser.browser" { return .other }
        if ["com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.vscodium",
            "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf"].contains(bundle) { return .vscode }
        if let url = bundleURL {
            let product = url.appendingPathComponent("Contents/Resources/app/product.json")
            if let data = try? Data(contentsOf: product),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               json["dataFolderName"] != nil, json["extensionsGallery"] != nil { return .vscode }
            let frameworks = url.appendingPathComponent("Contents/Frameworks")
            if FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path) { return .chromium }
            for framework in (try? FileManager.default.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)) ?? [] {
                if ["Versions/Current/Helpers/chrome_crashpad_handler", "Helpers/chrome_crashpad_handler"].contains(where: {
                    FileManager.default.fileExists(atPath: framework.appendingPathComponent($0).path)
                }) { return .chromium }
            }
        }
        let chromium = ["com.google.chrome", "org.chromium.chromium", "com.brave.browser", "com.microsoft.edgemac",
                        "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.operasoftware.operagx",
                        "com.operasoftware.operanext", "com.operasoftware.operadeveloper"]
        if chromium.contains(where: { bundle == $0 || bundle.hasPrefix($0 + ".") }) { return .chromium }
        return .other
    }
}

struct LimitReset: Codable, Hashable, Sendable {
    var kind: String
    var count: Int
    var expiresAt: Date?
}

// New stored properties must be Optional (or decoded with decodeIfPresent): an undecodable state.json hides every space.
struct ManagedApp: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var path: String
    var bundleID: String?
    var kind: AppKind
    /// Folder that holds this app's space folders.
    var dataFolder: String
    /// Codex only: open every account with the one main history in ~/.codex.
    var sharedCodexHistory = false
    var spaces: [Space] = []

    var includesNormalClaude: Bool { spaces.contains(where: \.isNormalClaude) }
    /// Other builds of Claude keep their data in folders of their own.
    var canIncludeNormalClaude: Bool { kind == .claude && bundleID?.lowercased() == "com.anthropic.claudefordesktop" }
}

// New stored properties must be Optional (or decoded with decodeIfPresent): an undecodable state.json hides every space.
struct Space: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    /// Root folder of this space's data. Never moved after creation.
    var folder: String
    var email = ""
    /// Extra launch arguments, written like a shell command line.
    var arguments = ""
    /// Extra environment, one KEY=VALUE per line. `unset KEY` removes a variable.
    var environment = ""
    /// Pass Parallax's own environment through instead of a minimal one.
    var inheritEnvironment = false
    var lastOpened: Date?
    /// Set for the Claude app as it opens without Parallax. `folder` is then Claude's own, and Parallax only carries chats there.
    var normal: Bool?

    var isNormalClaude: Bool { normal == true }

    /// There's only one, and it keeps its ID when it's taken out and added again, so its backups stay its own.
    static func normalClaude(home: String = NSHomeDirectory()) -> Space {
        Space(id: UUID(uuidString: "C1A0DE00-0000-4000-8000-000000000001")!, name: "Normal Claude",
              folder: home + "/Library/Application Support/Claude", normal: true)
    }
}

enum Provider: String, Codable, CaseIterable, Sendable {
    case claude
    case codex

    var label: String { self == .claude ? "Claude" : "Codex" }
}

struct UsageWindow: Codable, Hashable, Sendable {
    var title: String
    var percent: Int
    var resetsAt: Date?

    func percent(at now: Date) -> Int { resetsAt.map { $0 <= now } == true ? 0 : percent }
}

enum RenewalDate {
    static func parse(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    static func nextMonthlyAnniversary(from start: Date, now: Date) -> Date? {
        if start > now { return start }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var months = max(0, calendar.dateComponents([.month], from: start, to: now).month ?? 0)
        // Always add to the original date so a short month doesn't shift later anniversaries.
        while let date = calendar.date(byAdding: .month, value: months, to: start) {
            if date > now { return date }
            months += 1
        }
        return nil
    }
}

// New stored properties must be Optional (or decoded with decodeIfPresent): an undecodable state.json hides every space.
struct UsageAccount: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var provider: Provider
    var label: String
    var email = ""
    var plan = ""
    var windows: [UsageWindow] = []
    var lastRefreshed: Date?
    var lastError: String?
    var signedIn = false
    var renewsAt: Date?
    var renewalEstimated: Bool?
    var resets: [LimitReset]?

    /// Only Codex reports these. Older versions of Parallax also saved some for Claude accounts.
    func availableResets(at now: Date) -> [LimitReset] {
        guard signedIn, provider == .codex else { return [] }
        return (resets ?? []).filter { $0.expiresAt.map { $0 > now } ?? true }
    }

    func renewal(at now: Date) -> (date: Date, estimated: Bool)? {
        guard signedIn, let renewsAt else { return nil }
        guard renewsAt <= now else { return (renewsAt, renewalEstimated ?? false) }
        guard let date = RenewalDate.nextMonthlyAnniversary(from: renewsAt, now: now) else { return nil }
        return (date, true)
    }

    /// The window closest to its limit.
    func headline(at now: Date) -> UsageWindow? {
        windows.map { UsageWindow(title: $0.title, percent: $0.percent(at: now), resetsAt: $0.resetsAt) }.max { $0.percent < $1.percent }
    }

    enum BadgeState { case hidden, stale, live }
    func badgeState(at now: Date) -> BadgeState {
        guard signedIn, !windows.isEmpty else { return .hidden }
        guard let lastRefreshed, now.timeIntervalSince(lastRefreshed) <= 1800 else { return .stale }
        return .live
    }

    /// The CLI hashes this exact path string into its Keychain item name, so it must never change.
    var homeFolder: URL {
        Paths.support
            .appendingPathComponent("AccountSessions", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(provider == .claude ? "ClaudeConfig" : "CodexHome", isDirectory: true)
    }

    var sessionFolder: URL { homeFolder.deletingLastPathComponent() }
}

// New stored properties must be Optional (or decoded with decodeIfPresent): an undecodable state.json hides every space.
struct SavedState: Codable, Sendable {
    var version = 1
    var apps: [ManagedApp] = []
    var accounts: [UsageAccount] = []
}

enum Paths {
    /// `PARALLAX_SUPPORT_DIR` points a development run at a scratch folder instead of real data.
    static var support: URL {
        if let override = ProcessInfo.processInfo.environment["PARALLAX_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Parallax", isDirectory: true)
    }

    static var defaultSpacesRoot: URL {
        support.appendingPathComponent("Profiles/.parallax/Applications", isDirectory: true)
    }

    static func newAppFolder(id: UUID) -> String {
        defaultSpacesRoot.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true).path
    }

    static func newSpaceFolder(app: ManagedApp, spaceID: UUID) -> String {
        URL(fileURLWithPath: app.dataFolder)
            .appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(spaceID.uuidString.lowercased(), isDirectory: true).path
    }
}

/// "1 chat", "3 chats".
func countText(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
