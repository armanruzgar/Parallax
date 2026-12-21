import AppKit
import Foundation
import Observation

struct ClaudeBlocker {
    var name: String
    var instance: NSRunningApplication
}

struct PendingClaudeOpen: Identifiable {
    var space: Space
    var quitting: [String]
    var pids: Set<pid_t>
    var pending = 0
    /// Whether the changed chats were read. Otherwise some may turn out to need nothing.
    var confirmed = true
    var firstSignIn = false
    var targetRunning = false
    var id: UUID { space.id }

    var message: String {
        let names = quitting.joined(separator: ", ")
        if firstSignIn {
            return "\(space.name) isn't signed in. While another Claude window is open, the sign-in link opens there instead, so Claude will close in \(names) first."
                + (pending > 0 && !targetRunning ? " Chats that changed in your other spaces are carried over before it opens." : "")
        }
        return "\(countText(pending, "chat")) \(confirmed ? "changed" : "may have changed") in your other spaces. Claude will be closed in \(names) so their files can be updated safely. Finish any reply in progress first. Replaced copies are backed up."
    }
}

enum ClaudeOpenChoice: Equatable { case ask, quit(Set<pid_t>), withoutQuitting }
enum ClaudeOpenStep: Equatable { case showOrLaunch, ask(firstSignIn: Bool), quitThenLaunch, sync(quitFirst: Bool) }
struct SyncProgress: Equatable { var done = 0; var total = 0 }

@MainActor
struct AppHooks {
    var discoverRunningSpaces: ([ManagedApp]) -> [UUID: NSRunningApplication] = { Launcher.discoverRunningSpaces(apps: $0) }
    var runningInstances: (ManagedApp) -> [NSRunningApplication] = { Launcher.runningInstances(of: $0) }
    var processArguments: (pid_t) -> (arguments: [String], environment: [String: String])? = { ProcessArguments.read($0) }
    var activate: (NSRunningApplication) -> Void = { $0.activate() }
    var terminate: (NSRunningApplication) -> Void = { $0.terminate() }
    var isTerminated: (NSRunningApplication) -> Bool = { $0.isTerminated }
    var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    var replyToTermination: () -> Void = { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
    var locateCLI: (String) -> URL? = { ProviderCLI.locate($0) }
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var elapsed: () -> Duration = { .seconds(ProcessInfo.processInfo.systemUptime) }
}

@MainActor
@Observable
final class AppModel {
    var apps: [ManagedApp] = []
    var accounts: [UsageAccount] = []
    /// Running instance per space.
    var running: [UUID: NSRunningApplication] = [:]
    var claudeOutsideSpaces: [pid_t] = []
    var busyAccounts: Set<UUID> = []
    var signingIn: Set<UUID> = []
    var chats: [Chat] = []
    var chatBackups: [ChatBackup] = []
    var loadingChats = false
    var syncingClaudeChats = false
    var waitingForQuit = false
    var pendingClaudeOpen: PendingClaudeOpen?
    var syncProgress: SyncProgress?
    var launching: Set<UUID> = []
    var cliPaths: [Provider: String] = [:]
    var lastSync: (date: Date, result: ClaudeChats.SyncResult)?
    /// Disk use per space, filled in when the Storage page measures it.
    var storage: [UUID: SpaceStorage] = [:]
    /// The account each Claude space is signed in to, read from its data folder.
    var detectedEmails: [UUID: String] = [:]
    var backupStorage: Int64?
    private(set) var terminationRequested = false
    var notice: String?
    var recoveryDate: Date?
    @ObservationIgnored private var recoveryURL: URL?
    var importedFromPreviousVersion = false

    @ObservationIgnored private var canSave = true
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private var chatSyncCache = ChatSyncCache()
    @ObservationIgnored private let chatSyncCacheURL: URL
    @ObservationIgnored private let backupsURL: URL
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private var cleanupTimer: Timer?
    @ObservationIgnored private var lastAttempt: [UUID: Date] = [:]
    @ObservationIgnored var hooks: AppHooks
    @ObservationIgnored var usagePageVisible = false
    @ObservationIgnored private var signOutStrikes: Set<UUID> = []
    @ObservationIgnored var readDetectedEmail: @Sendable (ClaudeChats.SpaceFolders) -> String? = { ClaudeProvider.signedInEmail(in: $0) }
    @ObservationIgnored private var emailTask: Task<Void, Never>?
    @ObservationIgnored private var emailGeneration = 0
    @ObservationIgnored private var removingAccounts: Set<UUID> = []
    @ObservationIgnored var logout: @MainActor (UsageAccount) async throws -> Void = { account in
        let result: CLIResult
        switch account.provider {
        case .claude: result = try await ProviderCLI.run("claude", ["auth", "logout"], environment: ClaudeProvider.environment(account.homeFolder), timeout: 30)
        case .codex: result = try await ProviderCLI.run("codex", ["logout"], environment: ["CODEX_HOME": account.homeFolder.path], timeout: 30)
        }
        if result.status != 0 { throw ProviderError.failed("The sign-out command failed.") }
    }
    @ObservationIgnored private var signInTasks: [UUID: Task<ProviderStatus, Error>] = [:]
    @ObservationIgnored private var syncTask: Task<(ClaudeChats.SyncResult, ChatSyncCache), Never>?
    /// The carry-over into the normal Claude app, which goes on while the user does other things.
    private var normalClaudeSync: Task<Void, Never>?
    @ObservationIgnored private var openClaudes: Set<pid_t> = []
    /// Spaces whose user was already told to open the Code tab.
    @ObservationIgnored private var codeTabHints: Set<UUID> = []
    @ObservationIgnored private var terminationReplied = false
    @ObservationIgnored private var reloadGeneration = 0
    @ObservationIgnored private var cleanupBlockers: [String: (Date, [String])] = [:]
    @ObservationIgnored private var savedDate: Date?
    @ObservationIgnored private var warnedCannotSave = false
    @ObservationIgnored private(set) var syncsStarted = 0
    @ObservationIgnored var signInStatus: @MainActor (UsageAccount) async throws -> ProviderStatus = { account in
        switch account.provider {
        case .claude: try await ClaudeProvider.signIn(configFolder: account.homeFolder)
        case .codex: try await CodexProvider.signIn(codexHome: account.homeFolder)
        }
    }
    @ObservationIgnored var syncChats: @Sendable (ClaudeChats.SpaceFolders, [ClaudeChats.SpaceFolders], URL, inout ChatSyncCache, @Sendable (Int, Int) -> Void) -> ClaudeChats.SyncResult = {
        ClaudeChats.syncAll(to: $0, spaces: $1, backups: $2, cache: &$3, progress: $4)
    }
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored var readStatus: @MainActor (UsageAccount) async throws -> ProviderStatus = { account in
        switch account.provider {
        case .claude: try await ClaudeProvider.status(configFolder: account.homeFolder)
        case .codex: try await CodexProvider.status(codexHome: account.homeFolder)
        }
    }
    @ObservationIgnored var openInstance: @MainActor (ManagedApp, LaunchPlan, URL?) async throws -> NSRunningApplication = {
        try await Launcher.open(app: $0, plan: $1, continueURL: $2)
    }

    /// - Parameters:
    ///   - support: Folder holding the saved state, chat backups, and the previous version's files.
    ///   - defaults: Where the previous version kept its usage accounts.
    init(support: URL = Paths.support, defaults: UserDefaults = .standard, startServices: Bool = true, hooks: AppHooks = AppHooks()) {
        self.hooks = hooks
        stateURL = support.appendingPathComponent("state.json")
        chatSyncCacheURL = support.appendingPathComponent("ChatSyncCache.json")
        backupsURL = support.appendingPathComponent("ChatBackups", isDirectory: true)
        load(previousVersion: { LegacyImport.load(support: support, defaults: defaults) })
        chatSyncCache = ChatSyncCache.load(from: chatSyncCacheURL)
        if startServices { start() }
    }

    // MARK: Saving

    private func load(previousVersion: () -> LegacyImport.Result) {
        do {
            let data = try Data(contentsOf: stateURL)
            do {
                let state = try JSONDecoder().decode(SavedState.self, from: data)
                guard state.version == 1 else { throw CocoaError(.coderReadCorrupt) }
                apps = state.apps
                accounts = state.accounts
                savedDate = stateModificationDate()
                let lastGood = stateURL.deletingLastPathComponent().appendingPathComponent("state.last-good.json")
                if (try? Data(contentsOf: lastGood)) != data { try? data.write(to: lastGood, options: .atomic) }
            } catch {
                // Another version's file isn't damaged, so don't offer to replace it.
                let version = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["version"] as? Int
                if (version ?? 1) == 1 { offerRecovery() }
                canSave = false
                report("Parallax couldn't read its saved spaces (\(error.localizedDescription)). Nothing was changed on disk.")
            }
            return
        } catch {
            guard (error as? CocoaError)?.code == .fileReadNoSuchFile else {
                canSave = false
                report("Parallax couldn't read its saved spaces (\(error.localizedDescription)). Nothing was changed on disk.")
                return
            }
        }
        let previous = previousVersion()
        apps = previous.apps
        accounts = previous.accounts
        importedFromPreviousVersion = !previous.apps.isEmpty || !previous.accounts.isEmpty
        if previous.libraryProblem {
            report("Parallax couldn't read the previous version's library.json, so your spaces weren't brought over. It tries again the next time it starts unless you make changes now.")
        } else { save() }
    }

    private func offerRecovery() {
        let directory = stateURL.deletingLastPathComponent()
        let candidates = ["state.last-good.json", "state.backup.json"].compactMap { name -> (URL, Date)? in
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(SavedState.self, from: data),
                  state.version == 1, let date = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date else { return nil }
            return (url, date)
        }
        if let newest = candidates.max(by: { $0.1 < $1.1 }) { recoveryURL = newest.0; recoveryDate = newest.1 }
    }

    func dismissRecovery() { recoveryDate = nil }

    func restoreState() {
        guard let copy = recoveryURL else { return }
        do {
            let data = try Data(contentsOf: copy)
            let state = try JSONDecoder().decode(SavedState.self, from: data)
            guard state.version == 1 else { throw CocoaError(.coderReadCorrupt) }
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            var damaged = stateURL.deletingLastPathComponent().appendingPathComponent("state.damaged-\(stamp).json")
            if FileManager.default.fileExists(atPath: damaged.path) {
                damaged = stateURL.deletingLastPathComponent().appendingPathComponent("state.damaged-\(stamp)-\(UUID().uuidString).json")
            }
            try FileManager.default.moveItem(at: stateURL, to: damaged)
            do { try data.write(to: stateURL, options: .atomic) }
            catch {
                try? FileManager.default.moveItem(at: damaged, to: stateURL)
                throw error
            }
            apps = state.apps
            accounts = state.accounts
            savedDate = stateModificationDate()
            canSave = true
            warnedCannotSave = false
            dismissRecovery()
            recoveryURL = nil
            notice = nil
            let lastGood = stateURL.deletingLastPathComponent().appendingPathComponent("state.last-good.json")
            if (try? Data(contentsOf: lastGood)) != data { try? data.write(to: lastGood, options: .atomic) }
            save()
            refreshRunning()
        } catch { report("Couldn't restore the saved spaces: \(error.localizedDescription)") }
    }

    func report(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        if let current = notice, !current.isEmpty {
            if !current.contains(message) { notice = current + "\n\n" + message }
        } else { notice = message }
    }

    private func stateModificationDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: stateURL.path)[.modificationDate]) as? Date
    }

    func save(backup: Bool = false) {
        guard canSave else {
            if !warnedCannotSave {
                warnedCannotSave = true
                report("Parallax couldn't read state.json, so it isn't saving changes. Changes made now are lost when Parallax quits.")
            }
            return
        }
        if FileManager.default.fileExists(atPath: stateURL.path), stateModificationDate() != savedDate {
            canSave = false
            warnedCannotSave = true
            report("state.json was changed by another copy of Parallax. Quit the other copy and reopen Parallax; this copy stopped saving.")
            return
        }
        do {
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(SavedState(apps: apps, accounts: accounts))
            if backup, FileManager.default.fileExists(atPath: stateURL.path) {
                let backup = stateURL.deletingPathExtension().appendingPathExtension("backup.json")
                _ = try? FileManager.default.removeItem(at: backup)
                try? FileManager.default.copyItem(at: stateURL, to: backup)
            }
            try data.write(to: stateURL, options: .atomic)
            savedDate = stateModificationDate()
        } catch {
            report("Couldn't save: \(error.localizedDescription)")
        }
    }

    private func start() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshRunning() }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(10))
                await self?.refreshAllAccounts(onlyIfStale: true)
            }
        })
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.updateNormalClaude(periodic: true) }
            Task { @MainActor in await self?.refreshAllAccounts(onlyIfStale: true) }
        }
        refreshRunning()
        Task { await updateNormalClaude(periodic: true) }
        Task { await refreshAllAccounts(onlyIfStale: true) }
        cleanUpLeftovers()
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.cleanUpLeftovers() }
        }
    }

    private func spacesUsingCleanupFolder(_ folder: URL) -> [Space] {
        let path = Self.resolvedPath(folder.path)
        return apps.filter { $0.kind == .claude }.flatMap(\.spaces).filter { space in
            let folders = ClaudeChats.folders(for: space)
            return [folders.sessions.deletingLastPathComponent(), folders.config].contains { Self.resolvedPath($0.path) == path }
        }
    }

    func cleanupBlockerNames(for folder: URL) -> [String] {
        var current = running.filter { !hooks.isTerminated($0.value) }
        for (id, instance) in hooks.discoverRunningSpaces(apps) where !hooks.isTerminated(instance) { current[id] = instance }
        // Asked for every file the cleanup looks at, and each assignment updates the window.
        if current != running { running = current }
        let spaces = spacesUsingCleanupFolder(folder)
        if syncingClaudeChats { return ["Claude"] }
        let active = spaces.filter { launching.contains($0.id) || running[$0.id] != nil }.map(\.name)
        if !active.isEmpty { return active }
        let key = Self.resolvedPath(folder.path)
        let date = Date()
        if let cached = cleanupBlockers[key], date.timeIntervalSince(cached.0) < 1 { return cached.1 }
        let names = Array(Set(spaces.flatMap { claudeBlockers(writingInto: $0).map(\.name) })).sorted()
        cleanupBlockers[key] = (date, names)
        return names
    }

    @discardableResult
    func cleanUpLeftovers() -> Task<Int64, Never> {
        let backups = backupsURL, now = now()
        // The normal Claude app looks after its own folders.
        let folders = claudeSpaces.map(\.space).filter { !$0.isNormalClaude }.map { ClaudeChats.folders(for: $0) }
        let userData = folders.map { $0.sessions.deletingLastPathComponent() }
        let configs = folders.map(\.config)
        let closed: @Sendable (URL) async -> Bool = { [weak self] folder in
            await self?.cleanupBlockerNames(for: folder).isEmpty ?? false
        }
        return Task.detached(priority: .background) {
            let backupsFreed = Housekeeping.pruneBackups(in: backups, now: now)
            let cachesFreed = await Housekeeping.pruneCaches(userData: userData, now: now, isClosed: closed)
            let shared = await Housekeeping.shareIdenticalFiles(userData: userData, configs: configs, now: now, isClosed: closed)
            return backupsFreed + cachesFreed + shared
        }
    }

    // MARK: Storage

    func measureStorage() async {
        let spaces = apps.flatMap { app in
            app.spaces.map { space in
                let folders = ClaudeChats.folders(for: space)
                return (space.id, folders.root, folders.userData, app.kind == .claude ? folders.config : nil)
            }
        }
        let backups = backupsURL
        let (measured, backupSize) = await Task.detached(priority: .utility) {
            (spaces.map { SpaceStorage.measure(spaceID: $0.0, folder: $0.1, userData: $0.2, config: $0.3) }, Housekeeping.size(of: backups))
        }.value
        storage = Dictionary(measured.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        backupStorage = backupSize
    }

    @discardableResult
    func cleanUpNow() async -> Int64 {
        let freed = await cleanUpLeftovers().value
        await measureStorage()
        return freed
    }

    func removeVMImage(_ spaceID: UUID) async {
        guard let space = apps.flatMap(\.spaces).first(where: { $0.id == spaceID }) else { return }
        let folder = ClaudeChats.folders(for: space).sessions.deletingLastPathComponent()
        let blockers = cleanupBlockerNames(for: folder)
        guard blockers.isEmpty else {
            report("Quit \(blockers.joined(separator: ", ")) before removing its VM image.")
            return
        }
        do {
            try await Housekeeping.removeVMImage(userData: folder) { [weak self] folder in
                await self?.cleanupBlockerNames(for: folder).isEmpty ?? false
            }
        } catch {
            report("Couldn't remove \(space.name)'s VM image: \(error.localizedDescription)")
        }
        await measureStorage()
    }

    // MARK: Apps

    func app(_ id: UUID?) -> ManagedApp? { apps.first { $0.id == id } }

    func addApp(at url: URL) {
        let bundle = Bundle(url: url)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let bundleID = bundle?.bundleIdentifier
        if let existing = apps.first(where: { $0.bundleID != nil && $0.bundleID == bundleID }) {
            report("\(existing.name) is already in Parallax.")
            return
        }
        let id = UUID()
        let kind = AppKind.detect(bundleID: bundleID, bundleURL: url)
        apps.append(ManagedApp(
            id: id, name: name, path: url.path, bundleID: bundleID,
            kind: kind, dataFolder: Paths.newAppFolder(id: id), sharedCodexHistory: kind == .codex
        ))
        save()
    }

    func updateApp(_ app: ManagedApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[index] = app
        save()
    }

    /// Removes the app from Parallax. Space data folders stay on disk.
    func removeApp(_ id: UUID) {
        refreshRunning()
        guard let app = app(id), !app.spaces.contains(where: { running[$0.id] != nil }) else {
            report("Quit this app's spaces before removing it.")
            return
        }
        apps.removeAll { $0.id == id }
        save(backup: true)
    }

    // MARK: Spaces

    @discardableResult
    func addSpace(to appID: UUID, name: String, email: String, codexAccount: UsageAccount?) -> Space? {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return nil }
        let id = UUID()
        var space = Space(id: id, name: name, folder: Paths.newSpaceFolder(app: apps[index], spaceID: id), email: email)
        if let codexAccount { space.environment = "CODEX_HOME=\(codexAccount.homeFolder.path)" }
        apps[index].spaces.append(space)
        save()
        return space
    }

    func addExistingFolder(_ folder: URL, to appID: UUID) throws -> Space {
        guard let index = apps.firstIndex(where: { $0.id == appID }), apps[index].kind != .other,
              !(apps[index].kind == .codex && apps[index].sharedCodexHistory) else {
            throw ExistingFolderError.unavailable
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue else {
            throw ExistingFolderError.missing
        }
        guard ["UserData", "FirefoxProfile", "CodexHome"].contains(where: {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path, isDirectory: &isDirectory) && isDirectory.boolValue
        }) else { throw ExistingFolderError.invalid }
        let path = Self.resolvedPath(folder.path)
        guard !apps.flatMap(\.spaces).contains(where: { space in
            let other = Self.resolvedPath(space.folder)
            return path == other || path.hasPrefix(other + "/") || other.hasPrefix(path + "/")
        }) else { throw ExistingFolderError.overlap }
        var space = Space(name: "Restored space", folder: folder.path)
        if apps[index].kind == .claude {
            let config = ClaudeChats.folders(for: space).config
            if let email = ClaudeProvider.signedInEmail(configFolder: config), !email.isEmpty { space.name = email; space.email = email }
        }
        apps[index].spaces.append(space)
        save()
        return space
    }

    func updateSpace(_ space: Space, in appID: UUID) {
        guard let appIndex = apps.firstIndex(where: { $0.id == appID }),
              let index = apps[appIndex].spaces.firstIndex(where: { $0.id == space.id }) else { return }
        apps[appIndex].spaces[index] = space
        save()
    }

    nonisolated static func resolvedPath(_ path: String) -> String {
        var url = URL(fileURLWithPath: LaunchPlanner.expandTilde(path, home: NSHomeDirectory())).standardizedFileURL
        var suffix: [String] = []
        while url.path != "/", !FileManager.default.fileExists(atPath: url.path) {
            suffix.insert(url.lastPathComponent, at: 0)
            url.deleteLastPathComponent()
        }
        url = url.resolvingSymlinksInPath()
        for component in suffix { url.appendPathComponent(component) }
        return url.path
    }

    static func sharesChatFolders(userData: String, config: String, with target: ClaudeChats.SpaceFolders) -> Bool {
        resolvedPath(userData + "/claude-code-sessions") == resolvedPath(target.sessions.path)
            || resolvedPath(config) == resolvedPath(target.config.path)
    }

    /// Include ancestors too: moving a nested space can remove data another space uses.
    func spacesDepending(on space: Space) -> [Space] {
        spacesDepending(onFolder: space.folder).filter { $0.id != space.id }
    }

    func spacesDepending(onFolder path: String) -> [Space] {
        let folder = Self.resolvedPath(path)
        return apps.flatMap(\.spaces).filter { other in
            let words = ((try? LaunchText.words(other.arguments)) ?? []).map { word in
                if word.hasPrefix("-"), let equals = word.firstIndex(of: "=") { return String(word[word.index(after: equals)...]) }
                return word
            }
            let paths = [other.folder] + words + Array(LaunchText.environment(other.environment).values.values)
            return paths.filter { $0.hasPrefix("/") || $0.hasPrefix("~") }.contains {
                let path = Self.resolvedPath($0)
                return path == folder || path.hasPrefix(folder + "/") || folder.hasPrefix(path + "/")
            }
        }
    }

    func deleteSpace(_ spaceID: UUID, in appID: UUID, moveDataToTrash: Bool) throws {
        guard let appIndex = apps.firstIndex(where: { $0.id == appID }),
              let space = apps[appIndex].spaces.first(where: { $0.id == spaceID }) else { return }
        refreshRunning()
        guard running[spaceID] == nil else { throw SpaceError.running(space.name) }
        if moveDataToTrash {
            let folder = URL(fileURLWithPath: space.folder).standardizedFileURL
            let profiles = URL(fileURLWithPath: apps[appIndex].dataFolder).appendingPathComponent("Profiles").standardizedFileURL
            guard folder.deletingLastPathComponent().path == profiles.path, UUID(uuidString: folder.lastPathComponent) != nil else {
                throw SpaceError.unusualFolder(space.name)
            }
            let dependents = spacesDepending(on: space)
            guard dependents.isEmpty else { throw SpaceError.inUse(space.name, dependents.map(\.name)) }
            if FileManager.default.fileExists(atPath: space.folder) {
                try hooks.trash(URL(fileURLWithPath: space.folder))
            }
        }
        apps[appIndex].spaces.removeAll { $0.id == spaceID }
        save(backup: true)
    }

    // MARK: Running instances

    func refreshRunning() {
        Task { await refreshDetectedEmails() }
        running = running.filter { !hooks.isTerminated($0.value) }
        for (spaceID, instance) in hooks.discoverRunningSpaces(apps) where running[spaceID] == nil && !hooks.isTerminated(instance) {
            running[spaceID] = instance
        }
        claudeOutsideSpaces = Array(Set(apps.filter { $0.kind == .claude }
            .flatMap { instancesOutsideSpaces(of: $0).map(\.processIdentifier) })).sorted()
        followClaude()
    }

    func instancesOutsideSpaces(of app: ManagedApp) -> [NSRunningApplication] {
        hooks.runningInstances(app).filter { instance in
            !hooks.isTerminated(instance) && Launcher.isOutsideSpaces(hooks.processArguments(instance.processIdentifier)?.arguments, kind: app.kind)
                && !running.values.contains(where: { $0.processIdentifier == instance.processIdentifier })
        }
    }

    func open(_ spaceID: UUID, in appID: UUID, continueURL: URL? = nil) async {
        guard let app = app(appID), let space = app.spaces.first(where: { $0.id == spaceID }) else { return }
        if app.kind == .claude {
            guard !syncingClaudeChats else { return }
            if continueURL == nil {
                await openClaudeSpace(spaceID)
                return
            }
        }
        if let instance = running[spaceID], !hooks.isTerminated(instance), continueURL == nil {
            hooks.activate(instance)
            return
        }
        do {
            try await launch(space, in: app, continueURL: continueURL)
        } catch {
            report(error.localizedDescription)
        }
    }

    func launch(_ space: Space, in app: ManagedApp, continueURL: URL? = nil) async throws {
        guard !terminationRequested, launching.insert(space.id).inserted else { return }
        defer { launching.remove(space.id) }
        cleanupBlockers.removeAll()
        refreshRunning()
        if let instance = running[space.id], !hooks.isTerminated(instance) {
            if continueURL != nil { throw LaunchError.alreadyRunning(space.name) }
            hooks.activate(instance)
            return
        }
        let plan = try LaunchPlanner.plan(app: app, space: space)
        let instance = try await openInstance(app, plan, continueURL)
        if !(app.kind == .codex && app.sharedCodexHistory) { running[space.id] = instance }
        guard var updated = self.app(app.id)?.spaces.first(where: { $0.id == space.id }) else { return }
        updated.lastOpened = now()
        updateSpace(updated, in: app.id)
    }

    static func claudeOpenStep(choice: ClaudeOpenChoice, signedIn: Bool, pending: Int, folderProblem: String?,
                               targetRunning: Bool, blockerPIDs: Set<pid_t>, otherPIDs: Set<pid_t>) -> ClaudeOpenStep {
        if !signedIn {
            let quitOthers: Bool
            if otherPIDs.isEmpty || choice == .withoutQuitting { quitOthers = false }
            else if case .quit(let confirmed) = choice, otherPIDs.isSubset(of: confirmed) { quitOthers = true }
            else { return .ask(firstSignIn: true) }
            // An ended login keeps its account's chat folder, so fill it before the user signs back in.
            if pending > 0, !targetRunning, quitOthers || blockerPIDs.isEmpty { return .sync(quitFirst: quitOthers) }
            return quitOthers ? .quitThenLaunch : .showOrLaunch
        }
        if pending == 0 || choice == .withoutQuitting { return .showOrLaunch }
        if blockerPIDs.isEmpty { return .sync(quitFirst: false) }
        if case .quit(let confirmed) = choice, blockerPIDs.isSubset(of: confirmed) { return .sync(quitFirst: true) }
        return .ask(firstSignIn: false)
    }

    private func allClaudeInstances() -> [ClaudeBlocker] {
        var result: [ClaudeBlocker] = []
        var seen: Set<pid_t> = []
        for pair in claudeSpaces {
            if let instance = running[pair.space.id], !hooks.isTerminated(instance) {
                if seen.insert(instance.processIdentifier).inserted {
                    result.append(ClaudeBlocker(name: pair.space.name, instance: instance))
                } else if let index = result.firstIndex(where: { $0.instance.processIdentifier == instance.processIdentifier }) {
                    result[index].name += " / " + pair.space.name
                }
            }
        }
        for app in apps where app.kind == .claude {
            for instance in hooks.runningInstances(app) where !hooks.isTerminated(instance) && seen.insert(instance.processIdentifier).inserted {
                result.append(ClaudeBlocker(name: "Claude without a space", instance: instance))
            }
        }
        return result
    }

    func otherClaudeInstances(except id: UUID) -> [ClaudeBlocker] {
        let own = running[id]?.processIdentifier
        return allClaudeInstances().filter { $0.instance.processIdentifier != own }
    }

    func claudeBlockers(writingInto target: Space) -> [ClaudeBlocker] {
        let folders = ClaudeChats.folders(for: target)
        return allClaudeInstances().filter { blocker in
            let pid = blocker.instance.processIdentifier
            // Unreadable arguments always block, including managed instances.
            guard let process = hooks.processArguments(pid) else { return true }
            if running[target.id]?.processIdentifier == pid { return true }
            let managed = claudeSpaces.filter { running[$0.space.id]?.processIdentifier == pid }
            if managed.contains(where: {
                let own = ClaudeChats.folders(for: $0.space)
                return Self.sharesChatFolders(userData: own.sessions.deletingLastPathComponent().path, config: own.config.path, with: folders)
            }) { return true }
            // Check actual process folders too, in case settings changed since it launched.
            let userData = process.arguments.optionValue(LaunchPlanner.userDataOptions) ?? "~/Library/Application Support/Claude"
            let config = process.environment["CLAUDE_CONFIG_DIR"] ?? "~/.claude"
            return Self.sharesChatFolders(userData: userData, config: config, with: folders)
        }
    }

    func openClaudeSpace(_ spaceID: UUID, choice: ClaudeOpenChoice = .ask) async {
        guard !syncingClaudeChats, !terminationRequested,
              let target = claudeSpaces.first(where: { $0.space.id == spaceID }) else { return }
        pendingClaudeOpen = nil
        do { _ = try Launcher.validate(app: target.app, plan: LaunchPlanner.plan(app: target.app, space: target.space)) }
        catch { report(error.localizedDescription); return }
        syncingClaudeChats = true
        defer { finishClaudeWork() }
        await stopUpdatingNormalClaude()
        refreshRunning()
        let folders = claudeSpaces.map { ClaudeChats.folders(for: $0.space) }
        let destination = ClaudeChats.folders(for: target.space)
        // Before asking to quit anything, make sure there is something to bring in.
        let confirming = !claudeBlockers(writingInto: target.space).isEmpty
        let saved = chatSyncCache
        let cacheURL = chatSyncCacheURL
        let (signedIn, needsCodeTab, pending, folderProblem, initial): (Bool, Bool, ClaudeChats.Pending, String?, ChatSyncCache) = await Task.detached {
            let hasChats = !ClaudeChats.namespaces(in: destination).isEmpty
            let signedIn = ClaudeChats.hasSignIn(destination) ?? hasChats
            guard hasChats, folders.count > 1 else {
                return (signedIn, !hasChats && !ClaudeChats.scan(folders).isEmpty, .init(), nil, saved)
            }
            var cache = saved
            do {
                let pending = try ClaudeChats.pending(to: destination, spaces: folders, cache: &cache, confirming: confirming)
                if cache != saved { cache.save(to: cacheURL) }
                return (signedIn, false, pending, nil, cache)
            } catch { return (signedIn, false, .init(), signedIn ? error.localizedDescription : nil, saved) }
        }.value
        chatSyncCache = initial
        guard !terminationRequested else { return }
        refreshRunning()
        let writers = claudeBlockers(writingInto: target.space)
        let blockers = signedIn ? writers : otherClaudeInstances(except: spaceID)
        let pids = Set(blockers.map { $0.instance.processIdentifier })
        // Sidebar groups alone aren't worth quitting Claude for. They come along the next time.
        let work = pending.chats == 0 && writers.isEmpty ? pending.grouped : pending.chats
        let step = Self.claudeOpenStep(choice: choice, signedIn: signedIn, pending: work, folderProblem: folderProblem,
                                      targetRunning: running[spaceID] != nil,
                                      blockerPIDs: Set(writers.map { $0.instance.processIdentifier }), otherPIDs: pids)
        if case .ask(let firstSignIn) = step {
            pendingClaudeOpen = PendingClaudeOpen(space: target.space, quitting: blockers.map(\.name), pids: pids, pending: pending.chats,
                                                  confirmed: pending.confirmed, firstSignIn: firstSignIn, targetRunning: running[spaceID] != nil)
            return
        }
        if step == .quitThenLaunch || step == .sync(quitFirst: true) {
            guard await quitAndWait(blockers.map(\.instance)) else {
                if !terminationRequested { report(Self.quitFailure(blockers.map(\.name))) }
                return
            }
            let remaining = signedIn ? claudeBlockers(writingInto: target.space) : otherClaudeInstances(except: spaceID)
            guard remaining.isEmpty else {
                report("Claude is still open in \(remaining.map(\.name).joined(separator: ", ")). Quit it there, then open this space again.")
                return
            }
        }
        guard !terminationRequested else { return }
        guard claudeSpaces.contains(where: { $0.space == target.space && $0.app == target.app }) else {
            report("This space changed while Claude was closing. Open it again to carry over its chats.")
            return
        }
        if case .sync = step {
            // Re-check immediately before handing the destination to the writer.
            refreshRunning()
            let remaining = claudeBlockers(writingInto: target.space)
            guard remaining.isEmpty else { report("Quit Claude in \(remaining.map(\.name).joined(separator: ", ")), then try again."); return }
            syncProgress = .init(total: work)
            syncsStarted += 1
            let generation = syncsStarted
            let reportProgress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
                guard done == total || done % max(1, total / 50) == 0 else { return }
                Task { @MainActor in
                    if self?.syncsStarted == generation, self?.syncProgress != nil { self?.syncProgress = .init(done: done, total: total) }
                }
            }
            let backups = backupsURL
            let sync = syncChats
            let task = Task.detached {
                var cache = initial
                let result = sync(destination, folders, backups, &cache, reportProgress)
                cache.save(to: cacheURL)
                return (result, cache)
            }
            syncTask = task
            let (result, cache) = await task.value
            chatSyncCache = cache
            syncProgress = nil
            lastSync = (now(), result)
            guard !terminationRequested else { return }
            reportCarryOver(result, to: spaceID, complete: !result.stopped)
            if result.stopped {
                report("Stopped after \(result.checked) of \(result.total) chats. The rest carry over the next time you open \(target.space.name).")
            }
            guard claudeSpaces.contains(where: { $0.space == target.space && $0.app == target.app }) else {
                report("The space changed while chats were being carried over. Open it again to continue.")
                await reloadChats()
                return
            }
        } else {
            report(folderProblem)
            if !pending.issues.isEmpty {
                var last = lastSync ?? (now(), ClaudeChats.SyncResult())
                last.result.issues += pending.issues.filter { !last.result.issues.contains($0) }
                lastSync = last
                reportCarryOver(.init(issues: pending.issues), to: spaceID, complete: false)
            }
            if needsCodeTab, codeTabHints.insert(spaceID).inserted {
                report("\(signedIn ? "Open" : "After you sign in, open") the Code tab once in \(target.space.name), then open this space again here to bring in chats from your other spaces.")
            }
        }
        do { try await launch(target.space, in: target.app) }
        catch { report(error.localizedDescription) }
        if case .sync = step { await reloadChats() }
    }

    /// Alerts about what's new. A problem that was reported before only stays listed under Last carry-over.
    private func reportCarryOver(_ result: ClaudeChats.SyncResult, to spaceID: UUID, complete: Bool) {
        report(result.summary(excluding: Set(chatSyncCache.reported.values.joined())))
        let key = spaceID.uuidString
        // Only a complete carry-over shows which earlier problems are gone.
        let earlier = complete ? [] : chatSyncCache.reported[key] ?? []
        chatSyncCache.reported[key] = earlier + result.issues.filter { !earlier.contains($0) }
        chatSyncCache.save(to: chatSyncCacheURL)
    }

    func stopSync() { syncTask?.cancel() }

    // MARK: The normal Claude app

    /// The Claude the user opens without Parallax, if they included it.
    var normalClaude: Space? { claudeSpaces.first { $0.space.isNormalClaude }?.space }
    var updatingNormalClaude: Bool { normalClaudeSync != nil }

    /// Adds the normal Claude app as a space, or takes it out again. Its files stay the way they are.
    func includeNormalClaude(_ included: Bool, in appID: UUID, home: String = NSHomeDirectory()) {
        guard let index = apps.firstIndex(where: { $0.id == appID }), included != (normalClaude != nil) else { return }
        if let space = normalClaude {
            normalClaudeSync?.cancel()
            running[space.id] = nil
            openClaudes = []
            apps[index].spaces.removeAll(where: \.isNormalClaude)
        } else {
            apps[index].spaces.append(.normalClaude(home: home))
        }
        save(backup: !included)
        refreshRunning()
        if included { Task { await updateNormalClaude(announcing: true) } }
    }

    /// Carries chats into the normal Claude app while it's closed, so they're there however the user opens it next.
    func updateNormalClaude(announcing: Bool = false, periodic: Bool = false) async {
        // The one that's running may have looked at a chat before its last messages were saved.
        while let normalClaudeSync { await normalClaudeSync.value }
        guard let space = normalClaude, !syncingClaudeChats, !terminationRequested else { return }
        refreshRunning()
        guard claudeBlockers(writingInto: space).isEmpty else { return }
        let task = Task { await carryIntoNormalClaude(space, announcing: announcing, periodic: periodic) }
        normalClaudeSync = task
        await task.value
    }

    private func carryIntoNormalClaude(_ space: Space, announcing: Bool, periodic: Bool) async {
        // The user may open that Claude any moment, and macOS slows down apps that have no window open.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Carrying over Claude chats")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let target = ClaudeChats.folders(for: space), folders = claudeSpaces.map { ClaudeChats.folders(for: $0.space) }
        let (saved, cacheURL, backups, sync) = (chatSyncCache, chatSyncCacheURL, backupsURL, syncChats)
        let work = Task.detached(priority: periodic ? .utility : .userInitiated) { [weak self] () -> (result: ClaudeChats.SyncResult?, cache: ChatSyncCache) in
            var cache = saved
            var result: ClaudeChats.SyncResult?
            // There's usually something new after a Claude closes, and looking for it first would only take longer.
            let pending = periodic ? try? ClaudeChats.pending(to: target, spaces: folders, cache: &cache, confirming: false) : nil
            if !periodic || pending.map({ $0.chats + $0.grouped > 0 }) == true, !Task.isCancelled {
                // macOS only says that an app opened once it's up, so look after each chat.
                result = sync(target, folders, backups, &cache) { _, _ in Task { @MainActor in self?.followClaude() } }
            }
            if cache != saved { cache.save(to: cacheURL) }
            return (result, cache)
        }
        let done = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        chatSyncCache = done.cache
        normalClaudeSync = nil
        if !syncingClaudeChats { finishClaudeWork() }
        guard var result = done.result else { return }
        if announcing || result.isNews(besides: chatSyncCache.reported[space.id.uuidString] ?? []) { lastSync = (now(), result) }
        // This happens while the user does something else, so only what needs them raises an alert.
        if !announcing { (result.transferred, result.deleted, result.archived) = (0, 0, 0) }
        reportCarryOver(result, to: space.id, complete: !result.stopped)
    }

    /// What the user asks for goes first. The rest of the chats follow afterwards.
    private func stopUpdatingNormalClaude() async {
        normalClaudeSync?.cancel()
        await normalClaudeSync?.value
    }

    /// Updates the normal Claude app when a Claude closes, and stops as soon as one opens that uses its folders.
    private func followClaude() {
        guard let space = normalClaude else { return }
        let open = Set(allClaudeInstances().map { $0.instance.processIdentifier })
        let closed = !openClaudes.isSubset(of: open)
        openClaudes = open
        if let normalClaudeSync, !claudeBlockers(writingInto: space).isEmpty { normalClaudeSync.cancel() }
        if closed { Task { await updateNormalClaude() } }
    }

    func quitRequested() -> Bool {
        guard syncingClaudeChats || waitingForQuit || updatingNormalClaude || (terminationRequested && !terminationReplied) else { return false }
        terminationRequested = true
        normalClaudeSync?.cancel()
        stopSync()
        stopWaitingForQuit()
        return true
    }

    private func finishClaudeWork() {
        let finished = syncingClaudeChats
        syncingClaudeChats = false
        syncProgress = nil
        syncTask = nil
        if terminationRequested, !terminationReplied {
            terminationReplied = true
            hooks.replyToTermination()
        } else if finished { Task { await updateNormalClaude() } }
    }

    func openSharedCodex(_ appID: UUID) async {
        guard let app = app(appID) else { return }
        refreshRunning()
        let isolated = app.spaces.first { running[$0.id] != nil }?.name
        let other = hooks.runningInstances(app).contains { instance in
            guard !hooks.isTerminated(instance) else { return false }
            guard let args = hooks.processArguments(instance.processIdentifier)?.arguments else { return true }
            return args.containsOption(LaunchPlanner.userDataOptions)
        }
        guard isolated == nil && !other else {
            report("Quit \(isolated ?? "the isolated Codex window") first. Codex would switch to it instead of opening the shared history.")
            return
        }
        do { _ = try await openInstance(app, LaunchPlanner.plan(app: app, space: nil), nil) }
        catch { report(error.localizedDescription) }
    }

    func show(_ spaceID: UUID) { if let instance = running[spaceID] { hooks.activate(instance) } }
    func quit(_ spaceID: UUID) { if let instance = running[spaceID] { hooks.terminate(instance) } }

    static let quitWaitingText = "Waiting for Claude to quit. Claude may ask you to confirm, or wait until its running Code sessions finish."
    static func quitFailure(_ names: [String]) -> String {
        "Claude is still open in \(names.joined(separator: ", ")). If you chose “Wait for Claude”, it quits by itself when its sessions finish; open the space again then."
    }

    func quitAndWait(_ requested: [NSRunningApplication], timeout: Duration = .seconds(600)) async -> Bool {
        var seen: Set<pid_t> = []
        let instances = requested.filter { !hooks.isTerminated($0) && seen.insert($0.processIdentifier).inserted }
        guard !instances.isEmpty else { return true }
        guard !waitingForQuit, !terminationRequested else { return false }
        waitingForQuit = true
        defer {
            waitingForQuit = false
            refreshRunning()
            if !syncingClaudeChats { finishClaudeWork() }
        }
        let start = hooks.elapsed()
        instances.forEach { hooks.terminate($0) }
        var activated = false
        while waitingForQuit && !Task.isCancelled && !terminationRequested {
            let alive = instances.filter { !hooks.isTerminated($0) }
            if alive.isEmpty { return true }
            let elapsed = hooks.elapsed() - start
            if elapsed >= .seconds(2), !activated { hooks.activate(alive[0]); activated = true }
            guard elapsed < timeout else { return false }
            do { try await hooks.sleep(min(.milliseconds(250), timeout - elapsed)) }
            catch { return false }
        }
        return false
    }

    func stopWaitingForQuit() { waitingForQuit = false }

    // MARK: Usage accounts

    /// Reads which account each Claude space is signed in to, so its usage shows without typing the email.
    func refreshDetectedEmails() async {
        emailGeneration += 1
        if let emailTask { await emailTask.value; return }
        let task = Task { @MainActor in
            while true {
                let generation = emailGeneration
                let folders = claudeSpaces.map { ($0.space.id, ClaudeChats.folders(for: $0.space)) }
                let readEmail = readDetectedEmail
                let detected = await Task.detached {
                    var result: [UUID: String] = [:]
                    for (id, folder) in folders {
                        if let email = readEmail(folder) { result[id] = email }
                    }
                    return result
                }.value
                if generation == emailGeneration {
                    if detected != detectedEmails { detectedEmails = detected }
                    emailTask = nil
                    break
                }
            }
        }
        emailTask = task
        await task.value
    }

    /// The account a space is signed in to, falling back to the email saved on the space.
    func email(for space: Space) -> String {
        detectedEmails[space.id] ?? space.email.trimmingCharacters(in: .whitespaces)
    }

    func account(for space: Space, in app: ManagedApp) -> UsageAccount? {
        account(forEmail: email(for: space), provider: app.kind == .claude ? .claude : app.kind == .codex ? .codex : nil)
    }

    func account(forEmail email: String, provider: Provider? = nil) -> UsageAccount? {
        let wanted = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return nil }
        return accounts.first { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted && (provider == nil || $0.provider == provider) }
    }

    /// `email` is the account expected to sign in; sign-in replaces it with the one that actually did.
    func addAccount(provider: Provider, label: String, email: String = "") async {
        if let existing = account(forEmail: email, provider: provider) {
            if existing.signedIn { notice = "This account is already on the Usage page." }
            else { await signIn(existing.id) }
            return
        }
        let account = UsageAccount(provider: provider, label: label.isEmpty ? "\(provider.label) account" : label, email: email)
        accounts.append(account)
        save()
        await signIn(account.id, isNew: true)
    }

    func removeAccount(_ id: UUID, backup: Bool = true) async {
        guard let account = accounts.first(where: { $0.id == id }), removingAccounts.insert(id).inserted else { return }
        defer { removingAccounts.remove(id) }
        cancelSignIn(id)
        while busyAccounts.contains(id) { await Task { try? await Task.sleep(for: .milliseconds(50)) }.value }
        busyAccounts.insert(id)
        defer { busyAccounts.remove(id) }
        let spaces = spacesDepending(onFolder: account.sessionFolder.path)
        if spaces.isEmpty {
            let folder = account.sessionFolder
            if FileManager.default.fileExists(atPath: folder.path) {
                do { try await logout(account) }
                catch {
                    notice = "Parallax couldn't sign out of \(account.label): \(error.localizedDescription)" + (account.provider == .claude ? " Its login may still be saved in the Keychain." : "")
                }
                do { try hooks.trash(folder) }
                catch { notice = [notice, "Parallax couldn't move the login folder to the Trash: \(error.localizedDescription)"].compactMap { $0 }.joined(separator: " ") }
            }
        }
        accounts.removeAll { $0.id == id }
        signOutStrikes.remove(id)
        save(backup: backup)
    }

    func renameAccount(_ id: UUID, to label: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].label = label
        save()
    }

    func signIn(_ id: UUID, isNew: Bool = false) async {
        guard let account = accounts.first(where: { $0.id == id }), !busyAccounts.contains(id) else { return }
        busyAccounts.insert(id)
        signingIn.insert(id)
        defer {
            busyAccounts.remove(id)
            signingIn.remove(id)
            signInTasks[id] = nil
        }
        cliPaths[account.provider] = hooks.locateCLI(account.provider.rawValue)?.resolvingSymlinksInPath().path
        let task = Task { try await signInStatus(account) }
        signInTasks[id] = task
        do {
            let status = try await task.value
            if task.isCancelled { throw CancellationError() }
            if isNew, let email = status.email, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               accounts.contains(where: { $0.id != id && $0.provider == account.provider && $0.email.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(email.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame }) {
                busyAccounts.remove(id)
                await Task { await removeAccount(id, backup: false) }.value
                notice = "This account is already on the Usage page."
                return
            }
            apply(status, to: id)
            let expected = account.email.trimmingCharacters(in: .whitespacesAndNewlines)
            let actual = status.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !expected.isEmpty && !actual.isEmpty && expected.caseInsensitiveCompare(actual) != .orderedSame {
                notice = "You signed in as \(actual), not \(expected). This card now shows \(actual)'s usage. " + (isNew ? "To track \(expected), choose Track Usage again and sign in as that account." : "Sign in again as \(expected) to switch back.")
            }
        } catch {
            if isNew && !removingAccounts.contains(id) {
                busyAccounts.remove(id)
                let previousNotice = notice
                await Task { await removeAccount(id, backup: false) }.value
                notice = error is CancellationError ? previousNotice : error.localizedDescription
            } else { record(error, for: id) }
        }
    }

    func cancelSignIn(_ id: UUID) { signInTasks[id]?.cancel() }

    func refresh(_ id: UUID) async {
        guard let account = accounts.first(where: { $0.id == id }), !busyAccounts.contains(id) else { return }
        busyAccounts.insert(id)
        lastAttempt[id] = now()
        defer { busyAccounts.remove(id) }
        do {
            let status = try await readStatus(account)
            apply(status, to: id)
        } catch {
            record(error, for: id)
        }
    }

    func refreshAllAccounts(onlyIfStale: Bool) async {
        for provider in Set(accounts.map(\.provider)) {
            cliPaths[provider] = hooks.locateCLI(provider.rawValue)?.resolvingSymlinksInPath().path
        }
        for id in accounts.map(\.id) {
            guard let account = accounts.first(where: { $0.id == id }), !busyAccounts.contains(id) else { continue }
            if onlyIfStale {
                let last = account.signedIn ? [account.lastRefreshed, lastAttempt[id]].compactMap { $0 }.max() : lastAttempt[id]
                let interval: TimeInterval = account.signedIn ? (usagePageVisible ? 270 : 870) : 3600
                if let last, now().timeIntervalSince(last) < interval { continue }
            }
            await refresh(id)
        }
    }

    private func apply(_ status: ProviderStatus, to id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        signOutStrikes.remove(id)
        accounts[index].signedIn = true
        if let email = status.email, !email.isEmpty { accounts[index].email = email }
        if let plan = status.plan, !plan.isEmpty { accounts[index].plan = plan }
        if let renewsAt = status.renewsAt {
            accounts[index].renewsAt = renewsAt
            accounts[index].renewalEstimated = status.renewalEstimated
        }
        if status.usageError == nil {
            accounts[index].windows = status.windows
            accounts[index].resets = status.resets
            accounts[index].lastRefreshed = now()
        }
        accounts[index].lastError = status.usageError
        save()
    }

    private func record(_ error: Error, for id: UUID) {
        guard !(error is CancellationError), let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        if (error as? ProviderError) == .signedOut {
            if signOutStrikes.contains(id) || !accounts[index].signedIn { accounts[index].signedIn = false }
            signOutStrikes.insert(id)
        } else { signOutStrikes.remove(id) }
        accounts[index].lastError = error.localizedDescription
        save()
    }

    // MARK: Chats

    var claudeSpaces: [(app: ManagedApp, space: Space)] {
        apps.filter { $0.kind == .claude }.flatMap { app in app.spaces.map { (app, $0) } }
    }

    func reloadChats() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        loadingChats = true
        let folders = claudeSpaces.map { ClaudeChats.folders(for: $0.space) }
        let loaded = await Task.detached {
            let all = ClaudeChats.scan(folders)
            let deleted = Set(ClaudeChats.deletedElsewhere(all, spaces: folders).map(\.chat.id)
                + ClaudeChats.archivedElsewhere(all, spaces: folders).map(\.chat.id))
            return all.filter { !deleted.contains($0.id) }
        }.value
        guard generation == reloadGeneration else { return }
        chats = loaded
        loadingChats = false
    }

    /// `version` is the one the user chose, for a chat that was continued separately in different spaces.
    func prepareContinue(_ chat: Chat, in spaceID: UUID, version: ChatCopy? = nil) async throws -> ChatTransfer {
        let folders = claudeSpaces.map { ClaudeChats.folders(for: $0.space) }, now = now()
        guard let target = folders.first(where: { $0.spaceID == spaceID }) else { throw ChatError.transcriptMissing }
        return try await Task.detached {
            try ClaudeChats.prepare(chat: chat, target: target, spaces: folders, targetNamespace: ClaudeChats.primaryNamespace(in: target),
                                    for: .continueHere, keeping: version, now: now)
        }.value
    }

    func reloadChatBackups() async {
        let folders = claudeSpaces.map { ClaudeChats.folders(for: $0.space) }, backups = backupsURL
        chatBackups = await Task.detached { ClaudeChats.backedUpChats(in: backups, spaces: folders) }.value
    }

    func prepareRestore(_ backup: ChatBackup, in spaceID: UUID) async throws -> ChatTransfer {
        let folders = claudeSpaces.map { ClaudeChats.folders(for: $0.space) }, now = now()
        guard let target = folders.first(where: { $0.spaceID == spaceID }) else { throw ChatError.transcriptMissing }
        return try await Task.detached { try ClaudeChats.prepareRestore(backup, target: target, spaces: folders, now: now) }.value
    }

    func instancesBlocking(_ transfer: ChatTransfer) -> [ClaudeBlocker] {
        guard let pair = claudeSpaces.first(where: { $0.space.id == transfer.targetSpaceID }) else { return [] }
        if transfer.kind == .upToDate {
            guard let instance = running[pair.space.id], !hooks.isTerminated(instance) else { return [] }
            return [ClaudeBlocker(name: pair.space.name, instance: instance)]
        }
        return claudeBlockers(writingInto: pair.space)
    }

    func continueChat(_ transfer: ChatTransfer) async {
        guard !syncingClaudeChats else { report("Parallax is still carrying over chats. Try again when it finishes."); return }
        guard !terminationRequested else { return }
        guard let pair = claudeSpaces.first(where: { $0.space.id == transfer.targetSpaceID }) else {
            report("That space is no longer in Parallax."); return
        }
        do { _ = try Launcher.validate(app: pair.app, plan: LaunchPlanner.plan(app: pair.app, space: pair.space)) }
        catch { report(error.localizedDescription); return }
        syncingClaudeChats = true
        defer { finishClaudeWork() }
        await stopUpdatingNormalClaude()
        refreshRunning()
        let blockers = instancesBlocking(transfer)
        guard blockers.isEmpty else {
            report("Quit Claude in \(blockers.map(\.name).joined(separator: ", ")), then try again.")
            return
        }
        do {
            let backups = backupsURL
            try await Task.detached { try ClaudeChats.apply(transfer, backups: backups) }.value
            guard !terminationRequested else { return }
            try await launch(pair.space, in: pair.app, continueURL: ClaudeChats.continueURL(chatID: transfer.chatID))
            await reloadChats()
        } catch {
            report(error.localizedDescription)
        }
    }
}

enum SpaceError: LocalizedError {
    case running(String)
    case inUse(String, [String])
    case unusualFolder(String)

    var errorDescription: String? {
        switch self {
        case .unusualFolder(let name): "\(name) isn’t in Parallax’s spaces folder, so it wasn’t moved to the Trash."
        case .running(let name): "Quit \(name) before deleting it."
        case .inUse(let name, let others):
            "\(others.joined(separator: ", ")) use files inside \(name)'s folder, so its data wasn't moved to the Trash."
        }
    }
}

private enum ExistingFolderError: LocalizedError {
    case unavailable, missing, invalid, overlap
    var errorDescription: String? {
        switch self {
        case .unavailable: "This app can't use a separate space folder."
        case .missing: "This folder doesn't exist."
        case .invalid: "This isn't a space data folder."
        case .overlap: "This folder overlaps another space's data folder."
        }
    }
}
