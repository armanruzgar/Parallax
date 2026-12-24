import CoreFoundation
import CryptoKit
import Foundation
import SQLite3

/// One Claude Code chat as saved in one space.
struct ChatCopy: Codable, Hashable, Sendable {
    var spaceID: UUID
    var namespace: URL
    var sessionID: String
    var cliSessionID: String
    var title: String?
    var cwd: String
    var createdAt: Double
    var lastActivityAt: Double
    var lastTurnEdgeAt: Double?
    var stagedTranscriptPath: String?
    var lastFocusedAt: Double?
    var approvals = ChatApprovals()
    var lineage = ChatLineage()
    var imported = false
    var titleSource: String?
    var titleSetAtMs: Double?
    var marks: [String] = []
    var workedElsewhereAt: Double?
    var archiveSetAtMs: Double?
    var originCwd: String?
    var worktreePath: String?
    var routine = false
    /// The sessions the chat had before it was cleared or rewound, oldest first. Claude still shows their messages.
    var earlierSessions: [String] = []

    func hasSameTitle(as other: ChatCopy) -> Bool {
        title == other.title && titleSource == other.titleSource && titleSetAtMs == other.titleSetAtMs
    }

    /// The same record on disk, even when one of the two values was changed since it was read.
    func isSameCopy(as other: ChatCopy?) -> Bool { spaceID == other?.spaceID && namespace == other?.namespace && sessionID == other?.sessionID }

    /// Claude's Code sidebar sorts by this time.
    var sidebarOrderAt: Double { lastTurnEdgeAt ?? lastActivityAt }
    var transcriptCwds: Set<String> { Set([cwd, originCwd, worktreePath].compactMap { $0 }) }
}

/// The portable part of Claude's parent/child relationship, validated before crossing accounts.
struct ChatLineage: Codable, Hashable, Sendable {
    static let keys = ["spawnedFrom", "forkedFromSessionId", "forkedAtMessageUuid", "lineageDetached"]
    var present = false
    var json: Data?

    init() {}

    static func has(_ record: [String: Any]) -> Bool {
        keys.contains { record[$0] != nil && !(record[$0] is NSNull) }
    }

    init(record: [String: Any], sessionID: String) {
        present = Self.has(record)
        func parent(_ value: Any?) -> String? {
            guard let id = value as? String, id.hasPrefix("local_"), id != sessionID,
                  ClaudeChats.safeIdentifier(id) else { return nil }
            return id
        }
        func boolean(_ value: Any?) -> Bool? {
            guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            return value.boolValue
        }
        var kept: [String: Any] = [:]
        if let spawn = record["spawnedFrom"] as? [String: Any], let id = parent(spawn["sessionId"]),
           let task = spawn["taskId"] as? String {
            var clean: [String: Any] = ["sessionId": id, "taskId": task]
            for key in ["title", "name"] { clean[key] = spawn[key] as? String }
            for key in ["sideSession", "userFork", "handOff", "btw", "sharedFolder"] { clean[key] = boolean(spawn[key]) }
            if let deleted = spawn["deletedParent"] as? [String: Any], let id = deleted["sessionId"] as? String {
                var value: [String: Any] = ["sessionId": id]
                value["title"] = deleted["title"] as? String
                clean["deletedParent"] = value
            }
            kept["spawnedFrom"] = clean
            if boolean(record["spawnedFromEndNotified"]) == true { kept["spawnedFromEndNotified"] = true }
        }
        kept["forkedFromSessionId"] = parent(record["forkedFromSessionId"])
        kept["forkedAtMessageUuid"] = record["forkedAtMessageUuid"] as? String
        if boolean(record["lineageDetached"]) == true { kept["lineageDetached"] = true }
        json = kept.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys])
    }

    func write(to record: inout [String: Any]) {
        guard let json, let values = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return }
        record.merge(values) { _, new in new }
    }

    /// Keep the destination's private lineage fields, but never re-emit invalid IPC values.
    static func cleanOwn(in record: inout [String: Any], sessionID: String) {
        func validParent(_ value: Any?) -> Bool { value is String && value as? String != sessionID }
        func boolean(_ value: Any?) -> Bool { (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true }
        if var spawn = record["spawnedFrom"] as? [String: Any], validParent(spawn["sessionId"]), spawn["taskId"] is String {
            for key in ["title", "name"] where !(spawn[key] is String) { spawn[key] = nil }
            for key in ["sideSession", "userFork", "handOff", "btw", "sharedFolder"] where !boolean(spawn[key]) { spawn[key] = nil }
            if let deleted = spawn["deletedParent"] as? [String: Any], deleted["sessionId"] is String {
                var kept = deleted
                if kept["title"] != nil && !(kept["title"] is String) { kept["title"] = nil }
                spawn["deletedParent"] = kept
            } else { spawn["deletedParent"] = nil }
            record["spawnedFrom"] = spawn
        } else { record["spawnedFrom"] = nil }
        if !validParent(record["forkedFromSessionId"]) { record["forkedFromSessionId"] = nil }
        if !(record["forkedAtMessageUuid"] is String) { record["forkedAtMessageUuid"] = nil }
        for key in ["lineageDetached", "spawnedFromEndNotified"] where !boolean(record[key]) { record[key] = nil }
    }
}

/// Only the user's chat-level choices; never credentials, tool grants, or account policy.
struct ChatApprovals: Codable, Equatable, Hashable, Sendable {
    var trusted = false
    var permissionMode: String?
    var bypassChosenInApp = false
    var autoChosenInApp = false
    var keepsMode = false

    init() {}

    init(record: [String: Any]) {
        trusted = record["importedFrom"] == nil || record["importedFrom"] is NSNull || record["resumeConfirmed"] as? Bool == true
        guard let mode = record["permissionMode"] as? String else { return }
        switch mode {
        case "default", "acceptEdits", "plan", "dontAsk": permissionMode = mode
        case "bypassPermissions" where trusted && record["bypassChosenInApp"] as? Bool == true:
            permissionMode = mode
            bypassChosenInApp = true
        case "auto" where trusted && record["autoChosenInApp"] as? Bool == true:
            permissionMode = mode
            autoChosenInApp = true
        default: keepsMode = trusted
        }
    }

    func write(to record: inout [String: Any]) {
        record["resumeConfirmed"] = trusted ? true : nil
        guard !keepsMode else { return }
        record["permissionMode"] = permissionMode
        record["bypassChosenInApp"] = bypassChosenInApp ? true : nil
        record["autoChosenInApp"] = autoChosenInApp ? true : nil
    }
}

/// A chat merged across every Claude space that has it.
struct Chat: Identifiable, Hashable, Sendable {
    var id: String
    var copies: [ChatCopy]

    var newest: ChatCopy {
        copies.sorted {
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.namespace.path < $1.namespace.path
        }[0]
    }
    func chosenTitle(source: ChatCopy, destination: ChatCopy? = nil) -> ChatCopy? {
        let chosen = copies.filter { ["user", "tool"].contains($0.titleSource ?? "") && $0.title != nil }
        let latest = chosen.map { $0.titleSetAtMs ?? 0 }.max()
        guard let latest else { return nil }
        let tied = chosen.filter { ($0.titleSetAtMs ?? 0) == latest }
        return tied.first { $0.isSameCopy(as: source) } ?? tied.first { $0.isSameCopy(as: destination) }
            ?? tied.sorted { $0.namespace.path < $1.namespace.path }.first
    }
    /// The spaces whose copy has the latest messages. Carrying a chat over gives both copies the same time.
    var latestSpaces: Set<UUID> {
        let latest = newest.lastActivityAt
        return Set(copies.filter { $0.lastActivityAt >= latest }.map(\.spaceID))
    }
    var title: String { (chosenTitle(source: newest) ?? newest).title ?? "Untitled conversation" }
    var project: String { URL(fileURLWithPath: newest.cwd).lastPathComponent }
    var lastActivity: Date { Date(timeIntervalSince1970: newest.lastActivityAt / 1000) }
    var lastFocusedAt: Double? { copies.compactMap(\.lastFocusedAt).max() }
    var sidebarOrderAt: Double { copies.map(\.sidebarOrderAt).max() ?? 0 }
    var sidebarOrder: Date { Date(timeIntervalSince1970: sidebarOrderAt / 1000) }
}

/// One way a chat went on after it was continued separately in different spaces.
struct ChatVersion: Identifiable, Equatable, Sendable {
    /// The copies that have these messages, most recent first.
    var copies: [ChatCopy]
    /// Prompts and replies no other version has.
    var ownMessages: Int

    var id: URL { copies[0].namespace }
    var lastActivity: Date { Date(timeIntervalSince1970: copies[0].lastActivityAt / 1000) }
}

/// What continuing a chat in a space will do.
struct ChatTransfer: Sendable {
    /// Only what the user asks for can bring a chat back to a space it was deleted in.
    enum Purpose: Sendable { case carryOver, continueHere, restore }

    enum Kind: Equatable, Sendable {
        /// The space already has the latest messages.
        case upToDate
        /// Messages are current, but its name, approvals, earlier sessions or files need to catch up.
        case updateMetadata
        /// The space's copy has no messages of its own; it will be updated.
        case update
        /// The space doesn't have this chat yet.
        case add
        /// The space's copy has messages the source lacks. Only Continue Here replaces it, after backing it up.
        case replaceDiverged
    }

    var kind: Kind
    var chatID: String
    var source: ChatCopy
    var targetSpaceID: UUID
    var targetNamespace: URL
    var targetRecord: URL?
    var targetTranscript: URL?
    var targetCwd: String?
    var transcript: Data
    var lastFocusedAt: Double?
    var lastActivityAt: Double = 0
    var sidebarOrderAt: Double = 0
    var targetConfig: URL
    var intoNormalClaude = false
    var approvals: ChatApprovals
    var promoteTranscript = false
    var lineage = ChatLineage()
    var extendsTarget = false
    var sourceTranscript: URL?
    /// Every space's file for this chat. One that already holds the bytes to write is cloned instead of copied.
    var cloneSources: [URL] = []
    var sourceRecord: Data?
    var titleCopy: ChatCopy?
    var marks: [String] = []
    var earlierSessions: [String] = []
    /// What Claude keeps about the earlier sessions, as JSON.
    var history: Data?
    var files: [ChatFile] = []
    var purpose = Purpose.carryOver
    /// What the user can choose from. Empty unless the chat was continued separately and this is for Continue Here.
    var versions: [ChatVersion] = []
    /// The saved chat this brings back, and the space's own record from before the chat was deleted there.
    var backup: ChatBackup?
    var ownRecord: Data?

    var version: ChatVersion? { versions.first { $0.copies.contains { $0.isSameCopy(as: source) } } }

    func needsReconfirmation(after old: ChatTransfer, blockers: [pid_t]) -> Bool {
        (kind == .replaceDiverged && old.kind != .replaceDiverged) || (!versions.isEmpty && old.versions.isEmpty) || !blockers.isEmpty
    }
}

/// A file that belongs to one of a chat's sessions, and its place in the destination.
struct ChatFile: Equatable, Sendable {
    var source: URL
    var target: URL
}

enum ChatError: LocalizedError {
    case noChatFolder(String)
    case transcriptMissing
    case unsupported
    case removedInTarget
    case clearedInTarget
    case unreadableTarget
    case conflictingTranscripts
    case continuedSeparately(String)
    case versionGone
    case chatGone
    case openInTerminal

    var errorDescription: String? {
        switch self {
        case .noChatFolder(let space): "Open Claude Code once in \(space) so Claude creates its chat folder, then try again."
        case .transcriptMissing: "This chat's messages couldn't be found."
        case .unsupported: "This chat's file format isn't supported."
        case .removedInTarget: "This chat is archived in that account. Unarchive it in Claude there first, or choose another account."
        case .clearedInTarget: "This chat was cleared in that account and has no new messages yet. Send one in it there first, or continue it in another account."
        case .conflictingTranscripts: "This chat has two different message files in one Claude space, so Parallax left it alone."
        case .unreadableTarget: "The destination has an unreadable or unsupported chat record, so it was left untouched."
        case .continuedSeparately(let space): "This chat was continued separately in another account, so \(space)'s copy was left unchanged. Use Continue Here on the Chats page to choose which version to keep."
        case .versionGone: "The version you chose is no longer there. Choose Continue Here again to see the ones that are."
        case .chatGone: "This chat is no longer in any Claude space. It may have been deleted or archived in Claude."
        case .openInTerminal: "This chat is open in Claude Code in a terminal. It can be carried over once you exit it there."
        }
    }
}

/// What earlier carry-overs found. Deleting it only causes a full re-check and repeats alerts about old problems.
struct ChatSyncCache: Codable, Equatable, Sendable {
    /// Bump when prepare, apply, or normalization decisions change. Otherwise chats that were already checked keep their old result.
    static let logicVersion = 9
    static let currentVersion = "\(logicVersion)"
    var version = ChatSyncCache.currentVersion
    var stamps: [String: String] = [:]
    var failed: [String: String] = [:]
    /// The problems each space's last carry-over found, so each raises an alert only once.
    var reported: [String: [String]] = [:]
    /// The sidebar group each chat was last seen in. A chat taken out of it isn't put back.
    var groups: [String: String] = [:]

    static func key(_ target: UUID, _ chatID: String) -> String { target.uuidString + "/" + chatID }

    static func load(from url: URL) -> ChatSyncCache {
        guard let data = try? Data(contentsOf: url), var cache = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        cache.dropOldChecks()
        return cache
    }

    /// A Parallax that decides differently checks every chat again.
    mutating func dropOldChecks() {
        guard version != Self.currentVersion else { return }
        self = Self(reported: reported, groups: groups)
    }

    func save(to url: URL) {
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

/// Reads and continues Claude Desktop Code-tab chats across Claude spaces.
enum ClaudeChats {
    static let syncWorkers = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))

    struct SyncResult: Sendable {
        var transferred = 0
        var deleted = 0
        var archived = 0
        var grouped = 0
        var issues: [String] = []
        var checked = 0
        var total = 0
        var stopped = false

        /// Whether it changed something, or found a problem that isn't among the ones already `known`.
        func isNews(besides known: [String]) -> Bool {
            transferred + deleted + archived + grouped > 0 || !Set(known).isSuperset(of: issues)
        }

        var summary: String? { summary() }

        /// An alert about problems the user hasn't seen, and about chats taken away to match another space.
        func summary(excluding shown: Set<String> = []) -> String? {
            let unshown = issues.filter { !shown.contains($0) }
            let removals = [deleted > 0 ? "deleted \(countText(deleted, "chat"))" : nil, archived > 0 ? "archived \(countText(archived, "chat"))" : nil]
                .compactMap { $0 }.joined(separator: " and ")
            guard !unshown.isEmpty || !removals.isEmpty else { return nil }
            var counts = transferred > 0 ? ["Carried over \(countText(transferred, "chat"))."] : []
            if !removals.isEmpty { counts.append(removals.prefix(1).uppercased() + removals.dropFirst() + " to match your other spaces.") }
            if deleted > 0 { counts.append("Deleted chats stay under Backups on the Chats page for 14 days.") }
            var parts = (counts.isEmpty ? [] : [counts.joined(separator: " ")]) + unshown.prefix(5)
            if unshown.count > 5 { parts.append("…and \(unshown.count - 5) more. See Last carry-over on the Claude page.") }
            return parts.joined(separator: "\n\n")
        }

        /// Everything that happened, for the Last carry-over line.
        var overview: String {
            var parts: [String] = []
            for (count, what) in [(transferred, "carried over"), (deleted, "deleted"), (archived, "archived"),
                                  (grouped, grouped == 1 ? "added to a group" : "added to groups")] where count > 0 {
                parts.append((parts.isEmpty ? countText(count, "chat") : "\(count)") + " " + what)
            }
            if !issues.isEmpty { parts.append(countText(issues.count, "issue")) }
            return parts.isEmpty ? "nothing to carry over" : parts.joined(separator: ", ")
        }
    }

    /// What opening a space would bring in.
    struct Pending: Equatable, Sendable {
        /// Chats to add, update, delete or archive.
        var chats = 0
        /// False when only file details were compared, so some of the chats may turn out to need nothing.
        var confirmed = true
        /// Chats to file under a sidebar group.
        var grouped = 0
        /// Changed chats that would be left alone, and why.
        var issues: [String] = []
    }

    struct SpaceFolders: Sendable {
        var spaceID: UUID
        var name: String
        var root: URL
        var config: URL
        var userData: URL? = nil
        /// These are Claude's own folders, and the user included them.
        var isNormalClaude = false

        var sessions: URL { (userData ?? root.appendingPathComponent("UserData", isDirectory: true)).appendingPathComponent("claude-code-sessions", isDirectory: true) }

        /// Never carry into Claude's own folders, even through a saved symlink override, unless the user included them.
        func refuses(_ url: URL, home: String = NSHomeDirectory()) -> Bool { !isNormalClaude && isDefaultFolder(url, home: home) }
    }

    static func folders(for space: Space) -> SpaceFolders {
        let root = URL(fileURLWithPath: space.folder, isDirectory: true)
        if space.isNormalClaude {
            // Its data is in <home>/Library/Application Support/Claude, and Claude Code's in <home>/.claude.
            let home = root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            return SpaceFolders(spaceID: space.id, name: space.name, root: root, config: home.appendingPathComponent(".claude", isDirectory: true),
                                userData: root, isNormalClaude: true)
        }
        let custom = LaunchText.environment(space.environment).values["CLAUDE_CONFIG_DIR"]
        let config = custom.map { URL(fileURLWithPath: LaunchPlanner.expandTilde($0, home: NSHomeDirectory()), isDirectory: true) }
            ?? root.appendingPathComponent("UserData/ClaudeConfig", isDirectory: true)
        let userData = (try? LaunchText.words(space.arguments))?.optionValue(LaunchPlanner.userDataOptions)
            .map { URL(fileURLWithPath: LaunchPlanner.expandTilde($0, home: NSHomeDirectory()), isDirectory: true) }
        return SpaceFolders(spaceID: space.id, name: space.name, root: root, config: config, userData: userData)
    }

    // MARK: Listing

    static func scan(_ spaces: [SpaceFolders]) -> [Chat] {
        var merged: [String: [ChatCopy]] = [:]
        for space in spaces {
            for namespace in namespaces(in: space) {
                for copy in records(in: namespace, spaceID: space.spaceID) {
                    merged[copy.sessionID, default: []].append(copy)
                }
            }
        }
        return merged.map { Chat(id: $0.key, copies: $0.value) }.sorted {
            if $0.sidebarOrderAt != $1.sidebarOrderAt { return $0.sidebarOrderAt > $1.sidebarOrderAt }
            return $0.id < $1.id
        }
    }

    /// `<account>/<organization>` folders inside a space.
    static func namespaces(in space: SpaceFolders) -> [URL] {
        let manager = FileManager.default
        let accounts = (try? manager.contentsOfDirectory(at: space.sessions.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return accounts.flatMap { account in
            ((try? manager.contentsOfDirectory(at: account.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
    }

    /// Reads only cookie metadata; nil means the store could not be read.
    static func hasSignIn(_ space: SpaceFolders, now: Date = Date()) -> Bool? {
        let cookies = space.sessions.deletingLastPathComponent().appendingPathComponent("Cookies")
        guard FileManager.default.fileExists(atPath: cookies.path) else { return false }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        // Immutable reads avoid Claude's database lock. The file URL encodes spaces in the path.
        let uri = cookies.absoluteString + "?mode=ro&immutable=1"
        guard sqlite3_open_v2(uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = """
            SELECT 1 FROM cookies
            WHERE name = 'sessionKey' AND host_key IN ('.claude.ai', 'claude.ai')
              AND (expires_utc = 0 OR expires_utc > ?)
            LIMIT 1
            """
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        // Chromium counts microseconds from 1601-01-01 UTC.
        let chromiumNow = (now.timeIntervalSince1970 + 11_644_473_600) * 1_000_000
        guard sqlite3_bind_double(statement, 1, chromiumNow) == SQLITE_OK else { return nil }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: return nil
        }
    }

    /// The folder the signed-in account writes its chats to: the one with the most recent chat.
    static func primaryNamespace(in space: SpaceFolders) throws -> URL {
        var all = namespaces(in: space)
        if let accountID = lastAccount(in: space), safeIdentifier(accountID) {
            let accounts = ((try? FileManager.default.contentsOfDirectory(at: space.sessions.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter { (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            if let account = accounts.first(where: { $0.lastPathComponent == accountID }) ?? (accounts.count == 1 ? accounts.first : nil) {
                all = all.filter { $0.deletingLastPathComponent().resolvingSymlinksInPath() == account.resolvingSymlinksInPath() }
            } else { throw ChatError.noChatFolder(space.name) }
        }
        let withChats = all.compactMap { namespace -> (URL, Date)? in
            let newest = recordFiles(in: namespace).compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.max()
            return newest.map { (namespace, $0) }
        }
        if let best = withChats.max(by: { $0.1 < $1.1 }) { return best.0 }
        if all.count == 1 { return all[0] }
        throw ChatError.noChatFolder(space.name)
    }

    private static func recordFiles(in namespace: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: namespace, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("local_") && $0.pathExtension == "json" }
    }

    static func records(in namespace: URL, spaceID: UUID) -> [ChatCopy] {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: namespace.path)) ?? [])
        return concurrently(recordFiles(in: namespace)) { url -> ChatCopy? in
            guard let data = try? Data(contentsOf: url), let copy = parseRecord(data, namespace: namespace, spaceID: spaceID),
                  url.lastPathComponent == copy.sessionID + ".json",
                  !names.contains("deleted_" + copy.sessionID.dropFirst("local_".count))
            else { return nil }
            return copy
        }.compactMap { $0 }
    }

    static func parseRecord(_ data: Data, namespace: URL, spaceID: UUID) -> ChatCopy? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = object["sessionId"] as? String, sessionID.hasPrefix("local_"), safeIdentifier(sessionID),
              let cli = object["cliSessionId"] as? String, safeIdentifier(cli),
              let cwd = object["cwd"] as? String, cwd.hasPrefix("/"),
              !isArchived(object),
              object["sshConfig"] == nil || object["sshConfig"] is NSNull,
              object["wslConfig"] == nil || object["wslConfig"] is NSNull
        else { return nil }
        return ChatCopy(
            spaceID: spaceID,
            namespace: namespace,
            sessionID: sessionID,
            cliSessionID: cli,
            title: (object["title"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            cwd: cwd,
            createdAt: (object["createdAt"] as? NSNumber)?.doubleValue ?? 0,
            lastActivityAt: (object["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0,
            lastTurnEdgeAt: (object["lastTurnEdgeAt"] as? NSNumber)?.doubleValue,
            stagedTranscriptPath: object["stagedTranscriptPath"] as? String,
            lastFocusedAt: (object["lastFocusedAt"] as? NSNumber)?.doubleValue,
            approvals: ChatApprovals(record: object),
            lineage: ChatLineage(record: object, sessionID: sessionID),
            imported: object["importedFrom"] != nil && !(object["importedFrom"] is NSNull),
            titleSource: object["titleSource"] as? String,
            titleSetAtMs: (object["titleSetAtMs"] as? NSNumber)?.doubleValue,
            marks: marks(in: object),
            workedElsewhereAt: (object["workedElsewhereAt"] as? NSNumber)?.doubleValue,
            archiveSetAtMs: (object["archiveSetAtMs"] as? NSNumber)?.doubleValue,
            originCwd: object["originCwd"] as? String,
            worktreePath: object["worktreePath"] as? String,
            routine: (object["scheduledTaskId"] as? String).map { !$0.isEmpty } ?? false,
            earlierSessions: earlierSessions(in: object, current: cli)
        )
    }

    private static func earlierSessions(in object: [String: Any], current: String) -> [String] {
        let left = ((object["clearHistory"] as? [String: Any])?["left"] as? [Any] ?? [])
            .compactMap { ($0 as? [String: Any])?["cliSessionId"] }
        let ids = ["overflowCliSessionIds", "priorCliSessionIds"].flatMap { object[$0] as? [Any] ?? [] } + left
        return unique(ids.compactMap { $0 as? String }.filter { safeIdentifier($0) && $0 != current })
    }

    private static func unique(_ ids: [String]) -> [String] {
        var seen: Set<String> = []
        return ids.filter { seen.insert($0).inserted }
    }

    private static func value(_ object: [String: Any], _ key: String) -> Any? { object[key].flatMap { $0 is NSNull ? nil : $0 } }

    static let markKeys = ["memoryOff", "earlierToolsUnknown", "earlierToolsMarkRequired", "gmailDownloadCalled",
        "connectorsLeftOut", "cronMade", "simulatorToolsUsed", "firstMessageFromElsewhere", "remoteClientLimits",
        "remoteControlDescendant", "codeModeHasBeenAuto", "fromCliTranscript"]

    static func marks(in object: [String: Any]) -> [String] {
        markKeys.filter {
            object[$0] as? Bool == true || ($0 == "earlierToolsMarkRequired"
                && (object["rosyPuzzleId"] as? String).flatMap(UUID.init(uuidString:)) != nil)
        }.sorted()
    }

    static func isArchived(_ object: [String: Any]) -> Bool {
        object["isArchived"] as? Bool == true
            || (object["archivedInTerminalAtMs"] as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } == true
    }

    fileprivate static func safeIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }
    }

    // MARK: Transcripts

    /// The project folders of a space, by the message files in them. Looking for each chat in every folder takes many
    /// seconds with a large history, so each folder is listed once.
    typealias ProjectFolders = [String: [URL]]

    static func projectFolders(_ folders: [URL]) -> ProjectFolders {
        var result: ProjectFolders = [:]
        for folder in folders {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".jsonl") {
                result[name, default: []].append(folder)
            }
        }
        return result
    }

    static func projectFolders(config: URL) -> ProjectFolders {
        let projects = config.appendingPathComponent("projects", isDirectory: true).resolvingSymlinksInPath()
        let folders = ((try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.resolvingSymlinksInPath() }
        return projectFolders(folders)
    }

    static func projectFolders(for spaces: [SpaceFolders]) -> [UUID: ProjectFolders] {
        Dictionary(spaces.map { ($0.spaceID, projectFolders(config: $0.config)) }, uniquingKeysWith: { first, _ in first })
    }

    static func nativeTranscripts(cliSessionID: String, in folders: ProjectFolders) -> [URL] {
        Array(Set((folders[cliSessionID + ".jsonl"] ?? []).map { $0.appendingPathComponent(cliSessionID + ".jsonl") }
            .filter { fileType($0, followingLinks: true) == S_IFREG })).sorted { $0.path < $1.path }
    }

    private static func stagedTranscript(for copy: ChatCopy) -> URL? {
        guard let path = copy.stagedTranscriptPath, path.hasPrefix("/") else { return nil }
        let candidate = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(copy.cliSessionID + ".jsonl")
        let root = copy.namespace.appendingPathComponent("imported-staging").standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              fileType(candidate, followingLinks: true) == S_IFREG else { return nil }
        return candidate
    }

    private static func fileType(_ url: URL, followingLinks: Bool = false) -> mode_t? {
        var info = stat()
        guard (followingLinks ? stat(url.path, &info) : lstat(url.path, &info)) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    static func transcriptURL(for copy: ChatCopy, in space: SpaceFolders, projectFolders: ProjectFolders? = nil) throws -> URL? {
        try transcriptSource(for: copy, in: space, projectFolders: projectFolders) {
            try normalizedTranscript(Data(contentsOf: $0), cwds: $1)
        }?.url
    }

    /// Return the comparison bytes too, including a failed normalization so prepare never retries the same file.
    private static func transcriptSource(for copy: ChatCopy, in space: SpaceFolders, projectFolders: ProjectFolders? = nil,
                                         normalized: (URL, Set<String>) throws -> Data) throws
        -> (url: URL, data: Result<Data, Error>)? {
        let staged = stagedTranscript(for: copy)
        let matches = nativeTranscripts(cliSessionID: copy.cliSessionID, in: projectFolders ?? Self.projectFolders(config: space.config))
        let stagedData = staged.map { url in Result { try normalized(url, copy.transcriptCwds) } }
        var readable: [(url: URL, data: Data)] = []
        var failure: Error = ChatError.unsupported
        for url in matches {
            do { readable.append((url, try normalized(url, copy.transcriptCwds))) }
            catch { failure = error }
        }
        // A valid pending import wins unless native already contains it. Broken native
        // duplicates must not prevent Claude's pending import from being carried.
        if let staged, let stagedBytes = try? stagedData?.get(),
           !readable.contains(where: { hasPrefix($0.data, stagedBytes) }) {
            return (staged, .success(stagedBytes))
        }
        let native: (url: URL, data: Result<Data, Error>)?
        if matches.count > 1 {
            guard !readable.isEmpty else { throw failure }
            guard let longest = readable.first(where: { candidate in readable.allSatisfy { hasPrefix(candidate.data, $0.data) } })
            else { throw ChatError.conflictingTranscripts }
            native = (longest.url, .success(longest.data))
        } else {
            native = matches.first.map { url in (url, readable.first.map { .success($0.data) } ?? .failure(failure)) }
        }
        guard let staged, let stagedData else { return native }
        if let native, let stagedBytes = try? stagedData.get(), let nativeBytes = try? native.data.get(),
           hasPrefix(nativeBytes, stagedBytes) { return native }
        return (staged, stagedData)
    }

    static func hasPrefix(_ data: Data, _ prefix: Data) -> Bool {
        data.count >= prefix.count && data.prefix(prefix.count) == prefix
    }

    /// Non-empty lines, including the final line without a newline, with Data slice indices preserved.
    static func lineRanges(_ data: Data) -> [Range<Data.Index>] {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [Range<Data.Index>] in
            guard let base = bytes.baseAddress else { return [] }
            var ranges: [Range<Data.Index>] = []
            var start = 0
            while start < bytes.count {
                let end = memchr(base + start, 0x0A, bytes.count - start).map { UnsafeRawPointer($0) - base } ?? bytes.count
                if end > start { ranges.append(data.startIndex + start ..< data.startIndex + end) }
                start = end + 1
            }
            return ranges
        }
    }

    /// Normalizes a transcript so copies from different accounts can be compared and imported:
    /// rejects unreadable lines, skips metadata without a working directory, removes per-account session ids.
    static func normalizedTranscript(_ data: Data, cwds: Set<String>) throws -> Data {
        var output = Data()
        output.reserveCapacity(data.count + data.count / 8)
        var hasMessage = false
        var hasWorkingDirectory = false
        for range in lineRanges(data) {
            let line = data[range]
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { continue }
            // A detached sync is one job; release Foundation objects after each line.
            try autoreleasepool {
                guard var entry = jsonObject(line) else {
                    if range.upperBound == data.endIndex, data.last != 0x0A,
                       (try? JSONSerialization.jsonObject(with: Data(line), options: .fragmentsAllowed)) == nil { return }
                    throw ChatError.unsupported
                }
                guard let lineCwd = entry["cwd"] as? String else {
                    if let type = entry["type"] as? String, type == "user" || type == "assistant" { throw ChatError.unsupported }
                    return
                }
                if cwds.contains(lineCwd) { hasWorkingDirectory = true }
                if let type = entry["type"] as? String, type == "user" || type == "assistant", (entry["isSidechain"] as? Bool) != true {
                    hasMessage = true
                }
                entry.removeValue(forKey: "sessionId")
                if var result = entry["toolUseResult"] as? [String: Any] {
                    result.removeValue(forKey: "agentId")
                    entry["toolUseResult"] = result
                }
                output.append(try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]))
                output.append(0x0A)
            }
        }
        guard hasMessage, hasWorkingDirectory else { throw ChatError.unsupported }
        return output
    }

    private static func jsonObject(_ line: Data.SubSequence) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] { return object }
        // Replace lone UTF-16 surrogate escapes, which some transcripts contain, then try again.
        guard let text = String(data: Data(line), encoding: .utf8) else { return nil }
        let repaired = text
            .replacingOccurrences(of: #"\\u[dD][89abAB][0-9a-fA-F]{2}(?!\\u[dD][c-fC-F][0-9a-fA-F]{2})"#, with: #"\\ufffd"#, options: .regularExpression)
            .replacingOccurrences(of: #"(?<!\\u[dD][89abAB][0-9a-fA-F]{2})\\u[dD][c-fC-F][0-9a-fA-F]{2}"#, with: #"\\ufffd"#, options: .regularExpression)
        return (try? JSONSerialization.jsonObject(with: Data(repaired.utf8))) as? [String: Any]
    }

    // MARK: Continuing a chat in another space

    /// What tells whether one copy of a chat changed.
    private struct CopyStamp {
        var copy: ChatCopy
        var parts: [String]
    }

    private static func copyStamps(_ chat: Chat, spaces: [SpaceFolders], projectFolders: [UUID: ProjectFolders]) -> [CopyStamp]? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var result: [CopyStamp] = []
        for copy in chat.copies.sorted(by: { ($0.spaceID.uuidString, $0.namespace.path) < ($1.spaceID.uuidString, $1.namespace.path) }) {
            guard let space = spaces.first(where: { $0.spaceID == copy.spaceID }), let encoded = try? encoder.encode(copy) else { return nil }
            let folders = projectFolders[copy.spaceID] ?? Self.projectFolders(config: space.config)
            var parts = [String(decoding: encoded, as: UTF8.self), space.config.path,
                         fileStamp(copy.namespace.appendingPathComponent(copy.sessionID + ".json").path)]
            let urls = nativeTranscripts(cliSessionID: copy.cliSessionID, in: folders) + [stagedTranscript(for: copy)].compactMap { $0 }
            parts += urls.map(\.path).sorted().map { $0 + "=" + sizeStamp($0) }
            result.append(CopyStamp(copy: copy, parts: parts))
        }
        return result
    }

    private static func digest(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func othersDigest(_ copies: [CopyStamp], target: SpaceFolders, namespace: URL) -> String {
        digest([target.spaceID.uuidString, target.config.path, namespace.path] + copies.filter { $0.copy.spaceID != target.spaceID }.flatMap(\.parts))
    }

    static func syncStamp(_ chat: Chat, target: SpaceFolders, targetNamespace: URL, spaces: [SpaceFolders],
                          projectFolders: [UUID: ProjectFolders]) -> String? {
        guard let copies = copyStamps(chat, spaces: spaces, projectFolders: projectFolders) else { return nil }
        let own = [fileStamp(targetNamespace.appendingPathComponent("deleted_" + chat.id.dropFirst("local_".count)).path),
                   fileStamp(targetNamespace.appendingPathComponent(chat.id + ".json").path)]
            + copies.filter { $0.copy.spaceID == target.spaceID }.flatMap(\.parts)
        return othersDigest(copies, target: target, namespace: targetNamespace) + ":" + digest(own)
    }

    /// What `target` just got came from the other spaces, so one that had nothing to get still has nothing to get.
    /// Otherwise a space's own messages would look new to it as soon as they were carried somewhere.
    private static func keepOtherStamps(_ chat: Chat, before: [CopyStamp], target: SpaceFolders, targetNamespace: URL,
                                        others: [(space: SpaceFolders, namespace: URL)], spaces: [SpaceFolders],
                                        projectFolders: [UUID: ProjectFolders], cache: inout ChatSyncCache) {
        guard let data = try? Data(contentsOf: targetNamespace.appendingPathComponent(chat.id + ".json")),
              let copy = parseRecord(data, namespace: targetNamespace, spaceID: target.spaceID),
              let after = copyStamps(Chat(id: chat.id, copies: chat.copies.filter { !$0.isSameCopy(as: copy) } + [copy]),
                                     spaces: spaces, projectFolders: projectFolders) else { return }
        for (space, namespace) in others {
            let key = ChatSyncCache.key(space.spaceID, chat.id), old = cache.stamps[key]
            // Chats of an account that was replaced in this space still have to come to the new one.
            let isOnlyHere = before.allSatisfy { $0.copy.spaceID == space.spaceID && $0.copy.namespace == namespace }
            guard isOnlyHere || old?.prefix(64) == othersDigest(before, target: space, namespace: namespace).prefix(64) else { continue }
            // Its own copy may change meanwhile, because its Claude can be open. A change anywhere else may be news.
            func rest(_ copies: [CopyStamp]) -> [[String]] {
                copies.filter { ![space.spaceID, target.spaceID].contains($0.copy.spaceID) }.map(\.parts)
            }
            guard rest(before) == rest(after) else { continue }
            cache.stamps[key] = othersDigest(after, target: space, namespace: namespace) + (old?.dropFirst(64) ?? ":applied")
        }
    }

    /// New messages make a chat's file bigger, and removed ones make it smaller. Its dates say nothing:
    /// Claude moves them, so that its own cleanup keeps older chats.
    private static func sizeStamp(_ path: String) -> String {
        var info = stat()
        return stat(path, &info) == 0 ? "\(info.st_size)" : "missing"
    }

    private static func fileStamp(_ path: String) -> String {
        var info = stat()
        guard stat(path, &info) == 0 else { return "missing" }
        return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }

    private static func unsettled(_ chats: [Chat], target: SpaceFolders, targetNamespace: URL, spaces: [SpaceFolders],
                                  folders: [UUID: ProjectFolders], cache: ChatSyncCache, ignoringFailures: Bool,
                                  parallelism: Int = syncWorkers) -> [(chat: Chat, stamp: String?)] {
        let chats = chats.filter { !$0.copies.contains(where: \.routine) }
        let stamps = concurrently(chats, parallelism: parallelism) {
            syncStamp($0, target: target, targetNamespace: targetNamespace, spaces: spaces, projectFolders: folders)
        }
        return zip(chats, stamps).compactMap { chat, stamp in
            let key = ChatSyncCache.key(target.spaceID, chat.id)
            if let stamp, stamp == cache.stamps[key] || (ignoringFailures && stamp == cache.failed[key]) { return nil }
            return (chat, stamp)
        }
    }

    /// Runs `body` for every item on a few threads and returns the results in order.
    private static func concurrently<Item: Sendable, Value: Sendable>(_ items: [Item], parallelism: Int = syncWorkers,
                                                                      _ body: @Sendable (Item) -> Value) -> [Value] {
        let workers = max(1, min(parallelism, items.count))
        let lock = NSLock()
        // Workers write under the lock; reading starts only after they all return.
        nonisolated(unsafe) var values = [Value?](repeating: nil, count: items.count)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: items.count, by: workers) {
                autoreleasepool {
                    let value = body(items[index])
                    lock.withLock { values[index] = value }
                }
            }
        }
        return values.compactMap { $0 }
    }

    // Workers hold the lock; the caller owns these slots after concurrentPerform returns.
    private final class SyncBatch: @unchecked Sendable {
        let lock = NSLock()
        var slots: [(outcome: Result<ChatTransfer, Error>, stamp: String?)?]
        var taken = 0
        var running = 0
        var waiting = 0
        var stopped = false

        init(count: Int) { slots = Array(repeating: nil, count: count) }
    }

    static func syncAll(to target: SpaceFolders, spaces: [SpaceFolders], backups: URL,
                        parallelism: Int = syncWorkers,
                        read: (URL) throws -> Data = { try Data(contentsOf: $0) },
                        observe: (ChatTransfer) -> Void = { _ in },
                        progress: @Sendable (Int, Int) -> Void = { _, _ in }) -> SyncResult {
        var cache = ChatSyncCache()
        return syncAll(to: target, spaces: spaces, backups: backups, cache: &cache, parallelism: parallelism,
                       read: read, observe: observe, progress: progress)
    }

    /// The target's Claude must be stopped. Cancellation is observed only between complete chats.
    static func syncAll(to target: SpaceFolders, spaces: [SpaceFolders], backups: URL, cache: inout ChatSyncCache,
                        parallelism: Int = syncWorkers,
                        read: (URL) throws -> Data = { try Data(contentsOf: $0) },
                        observe: (ChatTransfer) -> Void = { _ in },
                        progress: @Sendable (Int, Int) -> Void = { _, _ in }) -> SyncResult {
        cache.dropOldChecks()
        var result = SyncResult()
        for space in spaces where space.spaceID != target.spaceID {
            let unsupported = namespaces(in: space).reduce(0) { count, namespace in
                count + concurrently(recordFiles(in: namespace)) { file in
                    let tombstone = namespace.appendingPathComponent("deleted_" + file.deletingPathExtension().lastPathComponent.dropFirst("local_".count))
                    if FileManager.default.fileExists(atPath: tombstone.path) { return false }
                    guard let data = try? Data(contentsOf: file),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return true }
                    if isArchived(object) { return false }
                    if ["sshConfig", "wslConfig"].contains(where: { object[$0] != nil && !(object[$0] is NSNull) }) { return false }
                    if object["cliSessionId"] == nil || object["cliSessionId"] is NSNull || object["cliSessionId"] as? String == "" { return false }
                    guard let copy = parseRecord(data, namespace: namespace, spaceID: space.spaceID) else { return true }
                    return file.lastPathComponent != copy.sessionID + ".json"
                }.filter { $0 }.count
            }
            if unsupported > 0 {
                result.issues.append("\(space.name): \(countText(unsupported, "Claude Code chat record")) could not be read or use an unsupported format. Those chats remain in the original account.")
            }
        }
        let all = scan(spaces)
        let removals = deletedElsewhere(all, spaces: spaces, except: target.spaceID)
        for (chat, marker) in removals {
            if Task.isCancelled { result.stopped = true; return result }
            for copy in chat.copies where copy.spaceID == target.spaceID {
                do {
                    try delete(copy, in: target, marker: marker, backups: backups)
                    result.deleted += 1
                } catch { result.issues.append(issue(error, chat: chat)) }
            }
        }
        var removed = Set(removals.map(\.chat.id))
        for (chat, at) in archivedElsewhere(all, spaces: spaces, except: target.spaceID) where !removed.contains(chat.id) {
            if Task.isCancelled { result.stopped = true; return result }
            for copy in chat.copies where copy.spaceID == target.spaceID {
                do {
                    try archive(copy, in: target, at: at, backups: backups)
                    result.archived += 1
                } catch { result.issues.append(issue(error, chat: chat)) }
            }
            removed.insert(chat.id)
        }
        let chats = all.filter { !removed.contains($0.id) }
        let targets = Set(spaces.map { $0.spaceID.uuidString })
        let current = Set(chats.map { ChatSyncCache.key(target.spaceID, $0.id) })
        func keep(_ key: String) -> Bool {
            guard let id = key.split(separator: "/").first else { return false }
            return targets.contains(String(id)) && (id != target.spaceID.uuidString || current.contains(key))
        }
        cache.stamps = cache.stamps.filter { keep($0.key) }
        cache.failed = cache.failed.filter { keep($0.key) }
        cache.groups = cache.groups.filter { keep($0.key) }
        cache.reported = cache.reported.filter { targets.contains($0.key) }
        guard !chats.isEmpty else { return result }
        let targetNamespace: URL
        do {
            targetNamespace = try primaryNamespace(in: target)
        } catch {
            result.issues.append(error.localizedDescription)
            return result
        }
        var folders = projectFolders(for: spaces)
        let work = unsettled(chats, target: target, targetNamespace: targetNamespace, spaces: spaces,
                             folders: folders, cache: cache, ignoringFailures: false, parallelism: parallelism)
        result.total = work.count
        let others = work.isEmpty ? [] : spaces.filter { $0.spaceID != target.spaceID }.compactMap { space in
            (try? primaryNamespace(in: space)).map { (space: space, namespace: $0) }
        }
        let workers = max(1, min(parallelism, work.count))
        let readLock = NSLock()
        var next = 0
        sync: while next < work.count {
            if Task.isCancelled { result.stopped = true; break }
            let start = next
            let snapshot = folders
            let batch = SyncBatch(count: min(workers == 1 ? 1 : 16 * workers, work.count - start))
            var applied = false
            withoutActuallyEscaping(read) { reader in
                // Synchronous workers serialize the non-Sendable reader and never retain it.
                nonisolated(unsafe) let reader = reader
                let run: @Sendable () -> Void = {
                    while true {
                        let index: Int? = batch.lock.withLock {
                            if Task.isCancelled { batch.stopped = true }
                            guard !batch.stopped, batch.taken < batch.slots.count,
                                  batch.running + batch.waiting < workers else { return nil }
                            batch.running += 1
                            defer { batch.taken += 1 }
                            return batch.taken
                        }
                        guard let index else { return }
                        autoreleasepool {
                            let chat = work[start + index].chat
                            var outcome = Result {
                                try prepare(chat: chat, target: target, spaces: spaces, targetNamespace: targetNamespace,
                                            projectFolders: snapshot, read: { url in try readLock.withLock { try reader(url) } })
                            }
                            let stamp = syncStamp(chat, target: target, targetNamespace: targetNamespace,
                                                  spaces: spaces, projectFolders: snapshot)
                            var waiting = false
                            outcome = outcome.map { transfer in
                                var transfer = transfer
                                waiting = transfer.kind != .upToDate && transfer.kind != .replaceDiverged
                                if !waiting { transfer.transcript = Data() }
                                return transfer
                            }
                            batch.lock.withLock {
                                batch.slots[index] = (outcome, stamp)
                                batch.running -= 1
                                if waiting { batch.waiting += 1 }
                            }
                        }
                    }
                }
                if workers == 1 { run() }
                else { DispatchQueue.concurrentPerform(iterations: min(workers, work.count - start)) { _ in run() } }
            }
            for index in 0..<batch.taken {
                if Task.isCancelled { result.stopped = true; break sync }
                let (chat, before) = work[start + index]
                defer { batch.slots[index] = nil; result.checked += 1; progress(result.checked, work.count) }
                let key = ChatSyncCache.key(target.spaceID, chat.id)
                autoreleasepool {
                    cache.stamps[key] = nil
                    cache.failed[key] = nil
                    let slot = batch.slots[index]!
                    let stamp = applied ? syncStamp(chat, target: target, targetNamespace: targetNamespace,
                                                    spaces: spaces, projectFolders: folders) : slot.stamp
                    var reuseStamp = true
                    func unchanged() -> String? {
                        guard let before else { return nil }
                        let after = reuseStamp ? stamp : syncStamp(chat, target: target, targetNamespace: targetNamespace,
                                                                  spaces: spaces, projectFolders: folders)
                        return before == after ? before : nil
                    }
                    var transfer: ChatTransfer
                    do {
                        if applied && (stamp == nil || stamp != slot.stamp) {
                            reuseStamp = false
                            transfer = try prepare(chat: chat, target: target, spaces: spaces, targetNamespace: targetNamespace,
                                                   projectFolders: folders, read: read)
                        } else { transfer = try slot.outcome.get() }
                    } catch ChatError.removedInTarget, ChatError.clearedInTarget {
                        cache.stamps[key] = unchanged() // Respect what was deliberately deleted, archived or cleared in this account.
                        return
                    } catch {
                        cache.failed[key] = unchanged()
                        result.issues.append(issue(error, chat: chat))
                        return
                    }
                    if transfer.kind == .upToDate || transfer.kind == .replaceDiverged { transfer.transcript = Data() }
                    observe(transfer)
                    if transfer.kind == .replaceDiverged {
                        cache.failed[key] = unchanged()
                        result.issues.append(issue(ChatError.continuedSeparately(target.name), chat: chat))
                        return
                    }
                    guard transfer.kind != .upToDate else { cache.stamps[key] = unchanged(); return }
                    do {
                        reuseStamp = false
                        applied = true
                        let copies = copyStamps(chat, spaces: spaces, projectFolders: folders)
                        try apply(transfer, backups: backups)
                        result.transferred += 1
                        // Apply can create target files; the source listings remain reusable.
                        folders[target.spaceID] = projectFolders(config: target.config)
                        if let copies {
                            keepOtherStamps(chat, before: copies, target: target, targetNamespace: targetNamespace, others: others,
                                            spaces: spaces, projectFolders: folders, cache: &cache)
                        }
                        if let before, let after = syncStamp(chat, target: target, targetNamespace: targetNamespace,
                                                             spaces: spaces, projectFolders: folders), after.prefix(64) == before.prefix(64) {
                            cache.stamps[key] = String(before.prefix(64)) + ":applied"
                        }
                    } catch ChatError.removedInTarget {
                        // Respect deliberate deletions and archives in this account.
                    } catch {
                        // One that's open in a terminal is tried again, even if nothing changes until then.
                        if case ChatError.openInTerminal = error {} else { cache.failed[key] = unchanged() }
                        result.issues.append(issue(error, chat: chat))
                    }
                }
            }
            next += batch.taken
            if batch.stopped { result.stopped = true; break }
        }
        if result.transferred > 0 { removeUnusedStaging(in: targetNamespace, space: target) }
        if !result.stopped, !Task.isCancelled {
            do { result.grouped = try carryGroups(to: target, namespace: targetNamespace, chats: chats, spaces: spaces, cache: &cache, backups: backups) }
            catch { result.issues.append("Chats couldn't be filed under their sidebar groups: \(error.localizedDescription)") }
        }
        return result
    }

    /// Finds what a carry-over into `target` would do without changing any chat, so it's safe while Claude is running.
    /// File details show which chats changed in other spaces. `confirming` also reads those, because many changes need
    /// nothing here, such as when a chat was only looked at there. The answers are remembered in `cache`.
    static func pending(to target: SpaceFolders, spaces: [SpaceFolders], cache: inout ChatSyncCache, confirming: Bool,
                        read: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }) throws -> Pending {
        cache.dropOldChecks()
        let all = scan(spaces)
        let removals = deletedElsewhere(all, spaces: spaces, except: target.spaceID).map(\.chat)
            + archivedElsewhere(all, spaces: spaces, except: target.spaceID).map(\.chat)
        let removed = Set(removals.map(\.id))
        var pending = Pending(chats: Set(removals.filter { $0.copies.contains { $0.spaceID == target.spaceID } }.map(\.id)).count)
        let chats = all.filter { !removed.contains($0.id) }
        guard !chats.isEmpty else { return pending }
        let namespace = try primaryNamespace(in: target)
        let folders = projectFolders(for: spaces)
        let changed = unsettled(chats, target: target, targetNamespace: namespace, spaces: spaces,
                                folders: folders, cache: cache, ignoringFailures: true).filter { item in
            guard item.chat.copies.contains(where: { $0.spaceID != target.spaceID }) else { return false }
            guard let stamp = item.stamp else { return true }
            let key = ChatSyncCache.key(target.spaceID, item.chat.id)
            return ![cache.stamps[key], cache.failed[key]].contains { $0?.prefix(64) == stamp.prefix(64) }
        }
        pending.grouped = try carryGroups(to: target, namespace: namespace, chats: chats, spaces: spaces, cache: &cache, backups: nil)
        // Reading hundreds of chats, such as after an update, would take too long to wait for.
        guard confirming, changed.count <= 40 else {
            pending.chats += changed.count
            pending.confirmed = changed.isEmpty
            return pending
        }
        let outcomes = concurrently(changed) { chat, before in
            let kind = Result { try prepare(chat: chat, target: target, spaces: spaces, targetNamespace: namespace, projectFolders: folders, read: read).kind }
            let after = syncStamp(chat, target: target, targetNamespace: namespace, spaces: spaces, projectFolders: folders)
            // Claude may be writing the chat. Only an answer about files that stayed the same is remembered.
            return (kind: kind, stamp: before == after ? before : nil)
        }
        for ((chat, _), (kind, stamp)) in zip(changed, outcomes) {
            let key = ChatSyncCache.key(target.spaceID, chat.id)
            func leaveAlone(_ error: Error) {
                guard let stamp else { pending.chats += 1; return }
                cache.stamps[key] = nil
                cache.failed[key] = stamp
                pending.issues.append(issue(error, chat: chat))
            }
            switch kind {
            case .success(.upToDate), .failure(ChatError.removedInTarget), .failure(ChatError.clearedInTarget):
                cache.stamps[key] = stamp
                cache.failed[key] = nil
            case .success(.replaceDiverged): leaveAlone(ChatError.continuedSeparately(target.name))
            case .success: pending.chats += 1
            case .failure(let error): leaveAlone(error)
            }
        }
        return pending
    }

    // MARK: Deletions

    /// Chats deleted in another space and not used anywhere since, with Claude's newest `deleted_<id>` marker.
    static func deletedElsewhere(_ chats: [Chat], spaces: [SpaceFolders], except target: UUID? = nil) -> [(chat: Chat, marker: URL)] {
        var deletions: [String: (at: Double, marker: URL)] = [:]
        for space in spaces where space.spaceID != target {
            for namespace in namespaces(in: space) {
                let entries = (try? FileManager.default.contentsOfDirectory(at: namespace, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                // Claude replaces a deleted chat's record with this marker, which holds the deletion time in milliseconds.
                for marker in entries where marker.lastPathComponent.hasPrefix("deleted_") && fileType(marker) == S_IFREG {
                    let id = "local_" + marker.lastPathComponent.dropFirst("deleted_".count)
                    let written = (try? String(contentsOf: marker, encoding: .utf8)).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    let modified = (try? marker.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    guard safeIdentifier(id), let at = written ?? modified.map({ $0.timeIntervalSince1970 * 1000 }) else { continue }
                    if at > deletions[id]?.at ?? -.infinity { deletions[id] = (at, marker) }
                }
            }
        }
        return chats.compactMap { chat in
            guard let deletion = deletions[chat.id], deletion.at > chat.copies.map(\.lastActivityAt).max() ?? 0 else { return nil }
            return (chat, deletion.marker)
        }
    }

    /// Deletes a copy the way Claude does, after saving it in the backups. The caller must quit its Claude first.
    static func delete(_ copy: ChatCopy, in space: SpaceFolders, marker source: URL, backups: URL, now: Date = Date()) throws {
        guard !space.refuses(copy.namespace) else {
            throw LaunchError.invalidSetting("Chat carry-over can't write to Claude's default folders.")
        }
        let record = copy.namespace.appendingPathComponent(copy.sessionID + ".json")
        let marker = copy.namespace.appendingPathComponent("deleted_" + copy.sessionID.dropFirst("local_".count))
        guard fileType(record) == S_IFREG else { return }
        let folder = try backupFolder(in: backups, named: ChatBackup.name(copy.sessionID, .deleted, in: copy.spaceID), now: now)
        try FileManager.default.copyItem(at: record, to: folder.appendingPathComponent(record.lastPathComponent))
        // The messages stay where they are, but Claude may clean up those of a deleted chat at any time.
        if let messages = try? transcriptURL(for: copy, in: space) {
            try FileManager.default.copyItem(at: messages.resolvingSymlinksInPath(), to: folder.appendingPathComponent(copy.cliSessionID + ".jsonl"))
        }
        if fileType(marker) == nil { try FileManager.default.copyItem(at: source, to: marker) }
        try FileManager.default.removeItem(at: record)
    }

    /// Chats archived elsewhere after their last use, unless unarchived in the target since.
    static func archivedElsewhere(_ chats: [Chat], spaces: [SpaceFolders], except target: UUID? = nil) -> [(chat: Chat, at: Double)] {
        var archives: [String: Double] = [:]
        for space in spaces where space.spaceID != target {
            for namespace in namespaces(in: space) {
                let found = concurrently(recordFiles(in: namespace)) { file -> (id: String, at: Double)? in
                    guard let data = try? Data(contentsOf: file),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], isArchived(object),
                          let id = object["sessionId"] as? String, file.lastPathComponent == id + ".json",
                          let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
                    return (id, (object["archivedInTerminalAtMs"] as? NSNumber)?.doubleValue
                        ?? (object["archiveSetAtMs"] as? NSNumber)?.doubleValue ?? modified.timeIntervalSince1970 * 1000)
                }
                for (id, at) in found.compactMap({ $0 }) { archives[id] = max(archives[id] ?? 0, at) }
            }
        }
        return chats.compactMap { chat in
            guard let at = archives[chat.id],
                  at > (chat.copies.map { max($0.lastActivityAt, $0.lastTurnEdgeAt ?? 0, $0.workedElsewhereAt ?? 0) }.max() ?? 0),
                  !chat.copies.contains(where: { (target == nil || $0.spaceID == target) && ($0.archiveSetAtMs ?? 0) >= at }) else { return nil }
            return (chat, at)
        }
    }

    /// Archives a copy after saving its record. The caller must quit its Claude first.
    static func archive(_ copy: ChatCopy, in space: SpaceFolders, at: Double, backups: URL, now: Date = Date()) throws {
        guard !space.refuses(copy.namespace) else {
            throw LaunchError.invalidSetting("Chat carry-over can't write to Claude's default folders.")
        }
        let record = copy.namespace.appendingPathComponent(copy.sessionID + ".json")
        guard fileType(record) == S_IFREG else { return }
        let data = try Data(contentsOf: record)
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ChatError.unreadableTarget }
        let folder = try backupFolder(in: backups, named: ChatBackup.name(copy.sessionID, .archived, in: copy.spaceID), now: now)
        try data.write(to: folder.appendingPathComponent(record.lastPathComponent))
        object["isArchived"] = true
        object["archiveSetAtMs"] = at
        object.removeValue(forKey: "archivedInTerminalAtMs")
        try writeAtomically(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), to: record)
    }

    private static func backupFolder(in backups: URL, named name: String, now: Date) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let unique = UUID().uuidString.prefix(8).lowercased()
        let folder = backups.appendingPathComponent("\(stamp)-\(name)-\(unique)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    private static func issue(_ error: Error, chat: Chat) -> String {
        var message = "\(chat.title): \(error.localizedDescription)"
        if case ChatError.transcriptMissing = error { message += " Open this chat once in its original Claude space, then try again." }
        return message
    }

    /// A copy with its messages, ready to compare.
    private struct ReadCopy { var copy: ChatCopy; var transcript: Data; var url: URL? }

    /// Works out what carrying `chat` into `target` would write, without changing anything. For Continue Here it also lists
    /// the versions of a chat that was continued separately. `keeping` is a copy of the version the user chose.
    static func prepare(chat: Chat, target: SpaceFolders, spaces: [SpaceFolders], targetNamespace: URL? = nil,
                        projectFolders: [UUID: ProjectFolders] = [:], for purpose: ChatTransfer.Purpose = .carryOver, keeping: ChatCopy? = nil,
                        now: Date = Date(), read: (URL) throws -> Data = { try Data(contentsOf: $0) }) throws -> ChatTransfer {
        func isDestination(_ copy: ChatCopy) -> Bool {
            copy.spaceID == target.spaceID && (targetNamespace == nil || copy.namespace == targetNamespace)
        }
        let copies = chat.copies.sorted {
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.namespace.path < $1.namespace.path
        }
        let existing = chat.copies.first(where: isDestination)
        /// What was deleted, archived or cleared in the destination isn't undone there.
        func checkRemoved(in namespace: URL) throws {
            let tombstone = namespace.appendingPathComponent("deleted_" + chat.id.dropFirst("local_".count))
            if purpose == .carryOver, FileManager.default.fileExists(atPath: tombstone.path) { throw ChatError.removedInTarget }
            guard let object = jsonFile(namespace.appendingPathComponent(chat.id + ".json")) else { return }
            if isArchived(object) { throw ChatError.removedInTarget }
            // Claude gives a cleared chat its next session with the first message.
            if (value(object, "cliSessionId") as? String ?? "").isEmpty { throw ChatError.clearedInTarget }
        }
        if existing == nil, let targetNamespace { try checkRemoved(in: targetNamespace) }
        let folders = projectFolders.isEmpty ? Self.projectFolders(for: spaces) : projectFolders
        struct TranscriptKey: Hashable { var url: URL; var cwds: Set<String> }
        var uses: [TranscriptKey: Int] = [:]
        for copy in copies {
            let urls = nativeTranscripts(cliSessionID: copy.cliSessionID, in: folders[copy.spaceID] ?? [:]) + [stagedTranscript(for: copy)].compactMap { $0 }
            for url in Set(urls) { uses[TranscriptKey(url: url, cwds: copy.transcriptCwds), default: 0] += 1 }
        }
        // Only retain shared files until their last use within this chat, never across chats.
        var shared: [TranscriptKey: Result<Data, Error>] = [:]
        func normalized(_ url: URL, _ cwds: Set<String>) throws -> Data {
            let key = TranscriptKey(url: url, cwds: cwds)
            let value = shared[key] ?? Result { try normalizedTranscript(read(url), cwds: cwds) }
            uses[key, default: 1] -= 1
            shared[key] = uses[key, default: 0] > 0 ? value : nil
            return try value.get()
        }
        /// The copies in this one's session, starting with this one.
        func inSession(of copy: ChatCopy) -> [ChatCopy] {
            [copy] + copies.filter { $0.cliSessionID == copy.cliSessionID && !$0.isSameCopy(as: copy) }
        }
        /// Every copy in a session went through the same earlier ones, but older versions of Parallax didn't carry them,
        /// so take the fullest list first.
        func sessionsBefore(_ copy: ChatCopy) -> [String] {
            let lists = inSession(of: copy).map(\.earlierSessions)
            return unique((lists.max { $0.count < $1.count } ?? []) + lists.joined())
        }
        /// Whether a copy has messages that would be lost if `other` replaced it.
        func hasOwnMessages(_ item: ReadCopy, beyond other: ReadCopy) -> Bool {
            let (copy, session) = (item.copy, other.copy.cliSessionID)
            /// A session's messages in one space, read like the two copies being compared.
            func messages(of session: String, in space: UUID) -> [Data] {
                nativeTranscripts(cliSessionID: session, in: folders[space] ?? [:]).compactMap {
                    try? normalizedTranscript(read($0), cwds: copy.transcriptCwds.union(other.copy.transcriptCwds))
                }
            }
            if !hasPrefix(other.transcript, item.transcript), holdsOwnMessages(item.transcript, beyond: other.transcript) {
                // Clearing or rewinding a chat starts a new session. The copy may just be in one the other has left.
                let left = sessionsBefore(other.copy).contains(copy.cliSessionID) && spaces.contains { space in
                    space.spaceID != copy.spaceID && messages(of: copy.cliSessionID, in: space.spaceID)
                        .contains { !holdsOwnMessages(item.transcript, beyond: $0) }
                }
                if !left { return true }
            }
            // The copy's space may have been in the other's session before, and added to it.
            return copy.cliSessionID != session && messages(of: session, in: copy.spaceID).contains { holdsOwnMessages($0, beyond: other.transcript) }
        }
        /// The copy to carry over: the first one, unless the second has all its messages and more.
        func better(_ first: ReadCopy, _ second: ReadCopy) -> ReadCopy {
            var first = first
            if first.transcript == second.transcript {
                if second.copy.cwd == first.copy.cwd, second.copy.approvals.trusted, !first.copy.approvals.trusted {
                    first.copy.approvals = second.copy.approvals
                }
                return first
            }
            if first.copy.cliSessionID == second.copy.cliSessionID, hasPrefix(second.transcript, first.transcript) { return second }
            if hasOwnMessages(first, beyond: second) { return first }
            // Without new messages on either side, the one that was rewound from the other's session is further along.
            let wentOn = sessionsBefore(second.copy).contains(first.copy.cliSessionID)
            return wentOn || hasOwnMessages(second, beyond: first) ? second : first
        }
        var existingTranscript: (url: URL, data: Result<Data, Error>)?
        var existingError: Error?
        var newest: ReadCopy?
        var readable: [ReadCopy] = []
        var unreadable: Error = ChatError.transcriptMissing
        for copy in copies {
            do {
                guard let space = spaces.first(where: { $0.spaceID == copy.spaceID }),
                      let found = try transcriptSource(for: copy, in: space, projectFolders: folders[copy.spaceID], normalized: normalized) else { throw ChatError.transcriptMissing }
                if copy == existing { existingTranscript = found }
                let item = ReadCopy(copy: copy, transcript: try found.data.get(), url: found.url)
                newest = newest.map { better($0, item) } ?? item
                if purpose != .carryOver { readable.append(item) }
            } catch {
                if copy == existing { existingError = error }
                // A damaged target can be repaired; never silently downgrade the newest source, or the one the user chose.
                if keeping.map({ copy.isSameCopy(as: $0) }) ?? (!isDestination(copy) && copy.lastActivityAt == copies[0].lastActivityAt) { throw error }
                unreadable = error
            }
        }
        guard let newest else { throw unreadable }
        var chosen = newest
        if let keeping {
            guard let kept = readable.first(where: { $0.copy.isSameCopy(as: keeping) }) else { throw ChatError.versionGone }
            chosen = readable.reduce(kept, better)
        }
        let (source, sourceTranscript) = (chosen.copy, chosen.transcript)
        let sourceRecord = try? Data(contentsOf: source.namespace.appendingPathComponent(source.sessionID + ".json"))
        if let error = existingError as? ChatError {
            if case .conflictingTranscripts = error { throw error }
            if case .unsupported = error, existingTranscript == nil { throw error }
        }

        let namespace = try targetNamespace ?? existing?.namespace ?? primaryNamespace(in: target)
        var approvals = source.approvals
        approvals.keepsMode = false
        // Keep a destination's own selected mode, but only for the same working directory.
        if let existing, existing.cwd == source.cwd, existing.approvals.trusted, existing.approvals.permissionMode != nil || existing.approvals.keepsMode {
            approvals = existing.approvals
            approvals.trusted = source.approvals.trusted
        }
        var transfer = ChatTransfer(
            kind: .add, chatID: chat.id, source: source, targetSpaceID: target.spaceID,
            targetNamespace: namespace, transcript: sourceTranscript, lastFocusedAt: chat.lastFocusedAt,
            targetConfig: target.config, approvals: approvals
        )
        transfer.purpose = purpose
        transfer.intoNormalClaude = target.isNormalClaude
        transfer.sourceRecord = sourceRecord
        transfer.titleCopy = chat.chosenTitle(source: source, destination: existing)
        transfer.marks = Array(Set(copies.flatMap(\.marks))).sorted()
        transfer.sourceTranscript = chosen.url
        transfer.cloneSources = [chosen.url].compactMap { $0 } + uses.keys.map(\.url).filter { $0 != chosen.url }.sorted { $0.path < $1.path }
        // From now on, a version the user chose is the most recent one.
        transfer.lastActivityAt = copies[0].lastActivityAt + (sourceTranscript == newest.transcript ? 0 : 1)
        // An earlier deletion or archive in another space doesn't take away what the user asks for now.
        if purpose != .carryOver, !deletedElsewhere([chat], spaces: spaces).isEmpty || !archivedElsewhere([chat], spaces: spaces).isEmpty {
            transfer.lastActivityAt = max(transfer.lastActivityAt, (now.timeIntervalSince1970 * 1000).rounded())
        }
        if purpose == .continueHere { transfer.versions = versions(among: readable, hasOwnMessages: hasOwnMessages) }
        transfer.sidebarOrderAt = chat.sidebarOrderAt
        transfer.lineage = existing.flatMap { $0.lineage.present ? $0.lineage : nil }
            ?? (copies.filter { !$0.imported } + copies).first { $0.lineage.json != nil }?.lineage ?? ChatLineage()
        let sameSession = inSession(of: source)
        let earlier = sessionsBefore(source)
        func addSessions(cwd: String) {
            transfer.earlierSessions = earlier
            guard transfer.approvals.trusted,
                  let transcript = try? targetTranscriptURL(transfer, cwd: cwd, cliSessionID: source.cliSessionID) else { return }
            // No space may have the record of a deleted chat any more, but any of them can still have its files.
            let holders = purpose == .restore ? spaces.map(\.spaceID).filter { $0 != target.spaceID } : sameSession.filter { !isDestination($0) }.map(\.spaceID)
            let origins = holders.compactMap { id in
                spaces.first { $0.spaceID == id }.map { (config: $0.config, folders: folders[id] ?? [:]) }
            }
            transfer.files = sessionFiles(current: source.cliSessionID, earlier: earlier, from: origins, to: target,
                                          folders: folders[target.spaceID] ?? [:], transcript: transcript)
        }
        guard let existing else {
            try checkRemoved(in: namespace)
            if FileManager.default.fileExists(atPath: namespace.appendingPathComponent(chat.id + ".json").path) { throw ChatError.unreadableTarget }
            addSessions(cwd: source.cwd)
            transfer.history = history(of: sameSession)
            return transfer
        }
        transfer.targetRecord = namespace.appendingPathComponent(existing.sessionID + ".json")
        transfer.targetTranscript = existingTranscript?.url
        transfer.targetCwd = existing.cwd
        let targetTranscript = try? existingTranscript?.data.get()
        if existing == source || targetTranscript.map({ hasPrefix($0, sourceTranscript) }) == true {
            // An already trusted copy can vouch for identical messages in this same directory.
            if existing.cwd != source.cwd { transfer.approvals = existing.approvals }
            else if existing.approvals.trusted { transfer.approvals.trusted = true }
            transfer.promoteTranscript = transfer.approvals.trusted && existing.stagedTranscriptPath != nil
            if existing.cliSessionID == source.cliSessionID { addSessions(cwd: existing.cwd) }
            // Every copy keeps the newest activity and sidebar order times; focus doesn't affect the order.
            let current = existing.approvals == transfer.approvals && existing.lineage == transfer.lineage
                && !transfer.promoteTranscript && existing.lastActivityAt >= transfer.lastActivityAt
                && existing.sidebarOrderAt >= transfer.sidebarOrderAt
                && Set(transfer.marks).isSubset(of: Set(existing.marks))
                && Set(transfer.earlierSessions).isSubset(of: Set(existing.earlierSessions)) && transfer.files.isEmpty
                && (transfer.titleCopy.map { existing.hasSameTitle(as: $0) } ?? true)
            transfer.kind = current ? .upToDate : .updateMetadata
            if !current, existing.cliSessionID == source.cliSessionID { transfer.history = history(of: sameSession) }
            return transfer
        }
        transfer.extendsTarget = targetTranscript.map { hasPrefix(sourceTranscript, $0) } ?? false
        let replaced = ReadCopy(copy: existing, transcript: targetTranscript ?? Data())
        transfer.kind = hasOwnMessages(replaced, beyond: chosen) ? .replaceDiverged : .update
        addSessions(cwd: source.cwd)
        transfer.history = history(of: sameSession.filter { transfer.extendsTarget || !isDestination($0) })
        return transfer
    }

    /// The copies whose messages no other copy has all of, grouped by what they say. Nothing if that leaves no choice.
    private static func versions(among copies: [ReadCopy], hasOwnMessages: (ReadCopy, ReadCopy) -> Bool) -> [ChatVersion] {
        var groups: [[ReadCopy]] = []
        for copy in copies where !copies.contains(where: { hasOwnMessages($0, copy) && !hasOwnMessages(copy, $0) }) {
            if let same = groups.firstIndex(where: { !hasOwnMessages(copy, $0[0]) }) { groups[same].append(copy) } else { groups.append([copy]) }
        }
        guard groups.count > 1 else { return [] }
        return groups.indices.map { index in
            let counts = groups.indices.filter { $0 != index }.map { countMessages(groups[index][0].transcript, beyond: groups[$0][0].transcript) }
            return ChatVersion(copies: groups[index].map(\.copy), ownMessages: max(1, counts.min() ?? 0))
        }
    }

    // What describes a chat's earlier sessions, and what describes the messages of the current one.
    private static let historyKeys = ["clearHistory", "rewindEdges", "priorCliSessionLeftAt"]
    private static let sessionKeys = ["transcriptCuts", "transcriptModelStates", "givenUpCliSessionIds", "historyOnlyCliSessionId"]

    /// Each part comes from the first copy that has it.
    private static func history(of copies: [ChatCopy]) -> Data? {
        var found: [String: Any] = [:]
        for copy in copies {
            guard let record = jsonFile(copy.namespace.appendingPathComponent(copy.sessionID + ".json")) else { continue }
            for key in historyKeys where found[key] == nil { found[key] = value(record, key) }
        }
        return found.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: found)
    }

    /// The destination's own file for this session, or where a new one goes.
    private static func targetTranscriptURL(_ transfer: ChatTransfer, cwd: String, cliSessionID: String) throws -> URL {
        let projects = transfer.targetConfig.appendingPathComponent("projects").standardizedFileURL.resolvingSymlinksInPath()
        if let existing = transfer.targetTranscript, existing.lastPathComponent == cliSessionID + ".jsonl",
           existing.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent() == projects,
           fileType(existing) == S_IFREG { return existing }
        return try nativeTranscriptURL(config: transfer.targetConfig, cwd: cwd, cliSessionID: cliSessionID)
    }

    /// The files of a chat's sessions that the destination lacks or has only the beginning of: the messages from before the
    /// chat was cleared or rewound, and every session's subagents, saved tool outputs and checkpoints.
    private static func sessionFiles(current: String, earlier: [String], from origins: [(config: URL, folders: ProjectFolders)],
                                     to space: SpaceFolders, folders: ProjectFolders, transcript: URL) -> [ChatFile] {
        var found: [URL: URL] = [:]
        func add(_ file: URL, _ target: URL) {
            if continues(file, found[target] ?? target) { found[target] = file }
        }
        /// Only real folders, so nothing is read or written through a link.
        func addAll(in folder: URL, _ target: URL) {
            guard fileType(folder) == S_IFDIR, [nil, S_IFDIR].contains(fileType(target)),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names where !name.hasPrefix(".") && !name.hasSuffix(".tmp") {
                let item = folder.appendingPathComponent(name)
                if fileType(item) == S_IFDIR { addAll(in: item, target.appendingPathComponent(name)) }
                else { add(item, target.appendingPathComponent(name)) }
            }
        }
        let projects = space.config.appendingPathComponent("projects").resolvingSymlinksInPath()
        let checkpoints = space.config.resolvingSymlinksInPath().appendingPathComponent("file-history")
        guard !space.refuses(projects) else { return [] }
        for origin in origins {
            for session in [current] + earlier {
                for file in nativeTranscripts(cliSessionID: session, in: origin.folders) {
                    let folder = file.deletingLastPathComponent()
                    let own = session == current ? transcript : nativeTranscripts(cliSessionID: session, in: folders).first
                    let target = own?.deletingLastPathComponent() ?? projects.appendingPathComponent(folder.lastPathComponent)
                    guard [nil, S_IFDIR].contains(fileType(target)) else { continue }
                    if session != current { add(file, target.appendingPathComponent(file.lastPathComponent)) }
                    addAll(in: folder.appendingPathComponent(session), target.appendingPathComponent(session))
                }
                let saved = origin.config.resolvingSymlinksInPath().appendingPathComponent("file-history")
                guard fileType(saved) == S_IFDIR, [nil, S_IFDIR].contains(fileType(checkpoints)) else { continue }
                addAll(in: saved.appendingPathComponent(session), checkpoints.appendingPathComponent(session))
            }
        }
        return found.map { ChatFile(source: $0.value, target: $0.key) }.sorted { $0.target.path < $1.target.path }
    }

    /// Whether `file` is new at `target`, or goes on where the file there ends. Any other file there is left alone.
    private static func continues(_ file: URL, _ target: URL) -> Bool {
        guard fileType(file) == S_IFREG, file.pathExtension != "jsonl" || endsWithNewline(file) else { return false }
        guard let type = fileType(target) else { return true }
        guard type == S_IFREG, let old = fileSize(target), let new = fileSize(file), old < new,
              let start = try? Data(contentsOf: target), let data = try? Data(contentsOf: file) else { return false }
        return hasPrefix(data, start)
    }

    private static func fileSize(_ url: URL) -> Int64? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_size : nil
    }

    /// Claude writes a conversation line by line, so one without a final newline is still being written.
    private static func endsWithNewline(_ url: URL) -> Bool {
        guard let size = fileSize(url), size > 0, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.seek(toOffset: UInt64(size - 1))) != nil && (try? handle.read(upToCount: 1)) == Data([0x0A])
    }

    /// A file that can't be copied never stops the chat.
    private static func copy(_ file: ChatFile) {
        let manager = FileManager.default
        guard continues(file.source, file.target) else { return }
        let folder = file.target.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Claude may still be writing the original, so check the copy before it is used.
        let copied = (try? manager.copyItem(at: file.source, to: temporary)) != nil
            && (file.target.pathExtension != "jsonl" || endsWithNewline(temporary))
            && rename(temporary.path, file.target.path) == 0
        if !copied { try? manager.removeItem(at: temporary) }
    }

    /// The lines of a transcript after the ones it shares with another.
    private static func ownLines(_ target: Data, beyond source: Data) -> ArraySlice<Range<Data.Index>> {
        let targetLines = lineRanges(target)
        let sourceLines = lineRanges(source)
        var shared = 0
        while shared < min(targetLines.count, sourceLines.count), target[targetLines[shared]] == source[sourceLines[shared]] { shared += 1 }
        return targetLines.dropFirst(shared)
    }

    private static func holdsOwnMessages(_ target: Data, beyond source: Data) -> Bool {
        ownLines(target, beyond: source).contains { range in
            autoreleasepool {
                guard let entry = jsonObject(target[range]), let type = entry["type"] as? String else { return false }
                return (type == "user" || type == "assistant") && entry["isSidechain"] as? Bool != true
            }
        }
    }

    /// Counts prompts and replies the way Claude shows them: a reply and its tool results take many lines.
    private static func countMessages(_ target: Data, beyond source: Data) -> Int {
        var count = 0
        var replying = false
        for range in ownLines(target, beyond: source) {
            autoreleasepool {
                guard let entry = jsonObject(target[range]), entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true else { return }
                let blocks = (entry["message"] as? [String: Any])?["content"] as? [[String: Any]]
                switch entry["type"] as? String {
                case "user" where blocks?.allSatisfy({ $0["type"] as? String == "tool_result" }) != true: (count, replying) = (count + 1, false)
                case "assistant" where !replying: (count, replying) = (count + 1, true)
                default: break
                }
            }
        }
        return count
    }

    private static func mergeOwnKeys(_ destination: [String: Any], into record: inout [String: Any], transfer: ChatTransfer) {
        let ownKeys = ChatLineage.keys + ["spawnedFromEndNotified", "createdAt",
            "sessionSettings", "spaceId", "scheduledTaskId", "previousTitles", "prs", "publishedArtifacts"]
        let folderKeys = ["originCwd", "permissionMode", "bypassChosenInApp", "autoChosenInApp", "worktreePath", "worktreeName",
            "worktreePinned", "worktreeLazy", "folderWorktrees", "keptDirtyWorktree", "keptDirtyAt", "worktreeSubfolder",
            "leftWorktreeSubfolder", "enteredWorktree", "keptWorktreeLeftover", "lastWorktreeBranch", "cloudMoveLeftFiles",
            "linkedLaunchFolder", "writtenBranches",
            "requestedAdditionalFolders", "sessionPermissionUpdates", "alwaysAllowedReasons", "enabledMcpTools",
            "remoteMcpServersConfig", "chromePermissionMode", "chromeAllowedDomains", "cuAllowedApps", "cuGrantFlags"]
        var keys = ownKeys
        if transfer.targetCwd == transfer.source.cwd { keys += folderKeys }
        for key in keys where destination[key] != nil && !(destination[key] is NSNull) { record[key] = destination[key] }
        if let imported = destination["importedFrom"] as? String { record["importedFrom"] = imported }
        else if transfer.approvals.trusted { record.removeValue(forKey: "importedFrom") }
        else { record["importedFrom"] = "local-1p-code" }
    }

    /// Names every session the chat had before it was cleared or rewound, so Claude can still show those messages.
    private static func mergeHistory(_ own: ChatCopy?, into record: inout [String: Any], transfer: ChatTransfer) {
        let current = record["cliSessionId"] as? String
        let earlier = unique(transfer.earlierSessions + (own.map { $0.earlierSessions + [$0.cliSessionID] } ?? [])).filter { $0 != current }
        record["priorCliSessionIds"] = earlier.isEmpty ? nil : earlier
        let history = transfer.history.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        for key in historyKeys where value(record, key) == nil { record[key] = value(history, key) }
    }

    // Per-chat settings, lists, message state, and folder facts.
    private static let settings = ["model", "agent", "isStarred", "color", "autoArchiveExempt", "autoArchiveOnPrClose",
        "codeMode", "inheritedPick", "startChain", "starryFog", "terminalClaudeTabOrdinal"]
    private static let lists = ["withheldConnectorHosts", "writtenRepositories", "earlierToolsNamed", "cliMcpAppServerNames",
        "asides"]
    private static let conversation = ["completedTurns", "toolsHeldUntilAnswer", "toolsHeldFor", "cliSessionIdsLeftSinceAnswer",
        "outsideTextSinceAnswer", "quoteMayBeUnreported", "adoptedFromOtherSurface"]
    private static let folderFacts = ["folderPlace", "cwdMoves", "gitAnchors", "gitAnchorsLookupOnly", "gitAnchorsFolderRealpath",
        "branch", "sourceBranch"]

    private static func mergeSettings(_ source: [String: Any], _ own: [String: Any], into record: inout [String: Any],
                                      transfer: ChatTransfer) {
        for key in settings { record[key] = value(own, key) ?? value(source, key) }
        let effort = value(own, "effort") != nil ? own : source
        for key in ["effort", "effortInherited"] { record[key] = value(effort, key) }
        if let seed = value(own, "spawnSeed") { record["spawnSeed"] = seed }
        else if let seed = source["spawnSeed"] as? [String: Any] {
            let clean = seed.filter { ["systemPrompt", "systemPromptAppend"].contains($0.key) && $0.value is String }
            record["spawnSeed"] = clean.isEmpty ? nil : clean
        }
        if value(own, "remoteControlUserEnabled") != nil { record["remoteControlUserEnabled"] = own["remoteControlUserEnabled"] }
        else if source["remoteControlUserEnabled"] as? Bool == false { record["remoteControlUserEnabled"] = false }
        record["recordKind"] = value(own, "recordKind")
            ?? ((source["recordKind"] as? String == "ccd") ? source["recordKind"] : nil)
        for key in lists {
            var values: [Any] = []
            for item in (own[key] as? [Any] ?? []) + (source[key] as? [Any] ?? []) {
                if key == "asides", let id = (item as? [String: Any])?["messageUuid"] as? String,
                   let index = values.firstIndex(where: { ($0 as? [String: Any])?["messageUuid"] as? String == id }) {
                    values[index] = item
                    continue
                }
                if !values.contains(where: { ($0 as? NSObject)?.isEqual(item) == true }) { values.append(item) }
            }
            if !values.isEmpty { record[key] = values }
        }
        for key in conversation { record[key] = value(source, key) }
        let sameSession = transfer.extendsTarget && own["cliSessionId"] as? String == transfer.source.cliSessionID
        for key in sessionKeys { record[key] = value(source, key) ?? (sameSession ? value(own, key) : nil) }
        for key in ["workedElsewhereAt", "archiveSetAtMs"] {
            record[key] = [value(own, key) as? NSNumber, value(source, key) as? NSNumber].compactMap { $0 }
                .max { $0.doubleValue < $1.doubleValue }
        }
        for key in folderFacts {
            record[key] = (transfer.targetCwd == transfer.source.cwd ? value(own, key) : nil) ?? value(source, key)
        }
    }

    private static func mergeTimes(_ destination: [String: Any]?, into record: inout [String: Any], transfer: ChatTransfer) {
        let activity = (destination?["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0
        let lastActivity = max(transfer.source.lastActivityAt, transfer.lastActivityAt, activity)
        let order = max(transfer.sidebarOrderAt, (destination?["lastTurnEdgeAt"] as? NSNumber)?.doubleValue ?? activity)
        record["lastActivityAt"] = lastActivity
        if order != lastActivity || record["lastTurnEdgeAt"] != nil { record["lastTurnEdgeAt"] = order }
        record["lastFocusedAt"] = [transfer.lastFocusedAt, (destination?["lastFocusedAt"] as? NSNumber)?.doubleValue].compactMap { $0 }.max()
    }

    /// Preserve native-only lines on extensions, and never shorten a file already containing these messages.
    /// `original` is the source file as Claude wrote it, which normalizes to `transcript`. It is written whole when the
    /// target keeps no lines of its own, so the target's file is a clone of the source's and takes no disk space.
    /// `keepsNothing` is set when the replaced file holds only lines the new one has too.
    private static func nativeBytes(_ transcript: Data, original: Data?, at url: URL, cwds: Set<String>,
                                    keepsNothing: inout Bool) -> Data? {
        guard fileType(url, followingLinks: true) == S_IFREG, let raw = try? Data(contentsOf: url),
              let normalized = try? normalizedTranscript(raw, cwds: cwds) else { return original ?? transcript }
        if hasPrefix(normalized, transcript) { return nil }
        if hasPrefix(transcript, normalized), raw.isEmpty || raw.last == 0x0A {
            // Every line of the target survives normalization, so the source's file has each of them.
            if let original, hasPrefix(original, raw) || lineRanges(raw).count == lineRanges(normalized).count {
                keepsNothing = true
                return original
            }
            var extended = raw
            extended.append(transcript.dropFirst(normalized.count))
            return extended
        }
        return original ?? transcript
    }

    /// The source file's own bytes, when they are whole lines that still normalize to what was prepared.
    private static func originalBytes(_ transfer: ChatTransfer) -> Data? {
        guard let url = transfer.sourceTranscript, let raw = try? Data(contentsOf: url), raw.last == 0x0A,
              (try? normalizedTranscript(raw, cwds: transfer.source.transcriptCwds)) == transfer.transcript else { return nil }
        return raw
    }

    /// The sessions Claude Code has open outside the Claude app, such as in a terminal. It keeps a file for each running process.
    static func terminalSessions(in config: URL) -> Set<String> {
        let folder = config.appendingPathComponent("sessions")
        var open: Set<String> = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard name.hasSuffix(".json"), let pid = pid_t(name.dropLast(5)), pid > 0, kill(pid, 0) == 0 || errno == EPERM,
                  let session = jsonFile(folder.appendingPathComponent(name)), session["hostSessionId"] == nil,
                  let id = session["sessionId"] as? String else { continue }
            open.insert(id)
        }
        return open
    }

    /// Whether `url` is in the folders Claude uses when it opens without Parallax.
    static func isDefaultFolder(_ url: URL, home: String = NSHomeDirectory()) -> Bool {
        let path = AppModel.resolvedPath(url.path)
        let home = AppModel.resolvedPath(home)
        guard path.hasPrefix(home + "/") else { return false }
        return ["Library/Application Support/Claude", ".claude"].contains { component in
            let root = AppModel.resolvedPath(URL(fileURLWithPath: home).appendingPathComponent(component).path)
            return path == root || path.hasPrefix(root + "/")
        }
    }

    /// Writes only the target account. The caller must quit its Claude before applying.
    static func apply(_ transfer: ChatTransfer, backups: URL, now: Date = Date()) throws {
        guard transfer.kind != .upToDate else { return }
        func refused(_ url: URL) -> Bool { !transfer.intoNormalClaude && isDefaultFolder(url) }
        guard !refused(transfer.targetNamespace), !refused(transfer.targetConfig) else {
            throw LaunchError.invalidSetting("Chat carry-over can't write to Claude's default folders.")
        }
        guard safeIdentifier(transfer.source.sessionID), safeIdentifier(transfer.source.cliSessionID),
              transfer.chatID == transfer.source.sessionID else { throw ChatError.unsupported }
        Housekeeping.rewriteLock.lock()
        defer { Housekeeping.rewriteLock.unlock() }
        let manager = FileManager.default
        let source = transfer.source
        var destination: [String: Any]?
        var own: ChatCopy?
        if let url = transfer.targetRecord {
            guard fileType(url) == S_IFREG, let data = try? Data(contentsOf: url),
                  let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let copy = parseRecord(data, namespace: transfer.targetNamespace, spaceID: transfer.targetSpaceID),
                  copy.sessionID == transfer.chatID, copy.cwd == transfer.targetCwd else { throw ChatError.unreadableTarget }
            destination = existing
            own = copy
        } else if let saved = transfer.ownRecord {
            destination = try JSONSerialization.jsonObject(with: saved) as? [String: Any]
        }
        var record: [String: Any]
        if transfer.kind == .updateMetadata {
            guard let destination else { throw ChatError.unreadableTarget }
            record = destination
        } else {
            record = ["cliSessionId": source.cliSessionID, "createdAt": source.createdAt, "cwd": source.cwd,
                      "importedFrom": "local-1p-code", "isArchived": false,
                      "originCwd": source.originCwd ?? source.cwd, "sessionId": source.sessionID]
            if let title = source.title { record["title"] = title; record["titleSource"] = source.titleSource }
            if let destination { mergeOwnKeys(destination, into: &record, transfer: transfer) }
        }
        if transfer.kind != .updateMetadata {
            guard let data = transfer.sourceRecord,
                  let sourceRecord = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ChatError.unsupported }
            mergeSettings(sourceRecord, destination ?? [:], into: &record, transfer: transfer)
        }
        mergeHistory(own, into: &record, transfer: transfer)
        for mark in transfer.marks { record[mark] = true }
        if let title = transfer.titleCopy {
            record["title"] = title.title
            record["titleSource"] = title.titleSource
            record["titleSetAtMs"] = title.titleSetAtMs
        } else if transfer.kind != .updateMetadata {
            record["titleSetAtMs"] = source.titleSetAtMs
        }
        mergeTimes(destination, into: &record, transfer: transfer)
        // Claude writes one for the chat, and one for each of its sessions.
        let tombstones = [String(transfer.chatID.dropFirst("local_".count)), source.cliSessionID].map {
            transfer.targetNamespace.appendingPathComponent("deleted_" + $0)
        }
        guard transfer.purpose != .carryOver || !manager.fileExists(atPath: tombstones[0].path) else { throw ChatError.removedInTarget }
        if transfer.kind == .add {
            let recordURL = transfer.targetNamespace.appendingPathComponent(source.sessionID + ".json")
            guard !manager.fileExists(atPath: recordURL.path) else { throw ChatError.removedInTarget }
        }
        let hadLineage = ChatLineage.has(record)
        ChatLineage.cleanOwn(in: &record, sessionID: transfer.chatID)
        if !hadLineage { transfer.lineage.write(to: &record) }
        transfer.approvals.write(to: &record)
        let writesTranscript = transfer.kind != .updateMetadata || transfer.promoteTranscript
        guard !writesTranscript || !transfer.transcript.isEmpty else { throw ChatError.transcriptMissing }
        let transcriptURL: URL?
        let transcriptBytes: Data?
        var keepsNothing = false
        if transfer.approvals.trusted {
            guard let cwd = record["cwd"] as? String, let cli = record["cliSessionId"] as? String else { throw ChatError.unsupported }
            transcriptURL = writesTranscript ? try targetTranscriptURL(transfer, cwd: cwd, cliSessionID: cli) : nil
            let cwds = source.transcriptCwds.union(["cwd", "originCwd", "worktreePath"].compactMap { destination?[$0] as? String })
            let original = transcriptURL == nil ? nil : originalBytes(transfer)
            transcriptBytes = transcriptURL.flatMap {
                nativeBytes(transfer.transcript, original: original, at: $0, cwds: cwds, keepsNothing: &keepsNothing)
            }
            record.removeValue(forKey: "stagedTranscriptPath")
        } else if writesTranscript {
            let digest = SHA256.hash(data: transfer.transcript).map { String(format: "%02x", $0) }.joined()
            transcriptURL = transfer.targetNamespace.appendingPathComponent("imported-staging", isDirectory: true)
                .appendingPathComponent("\(source.cliSessionID)-\(digest)", isDirectory: true)
                .appendingPathComponent(source.cliSessionID + ".jsonl")
            transcriptBytes = transfer.transcript
            record["stagedTranscriptPath"] = transcriptURL?.path
            if record["importedFrom"] == nil { record["importedFrom"] = "local-1p-code" }
        } else {
            transcriptURL = nil
            transcriptBytes = nil
        }
        if let transcriptURL {
            guard !refused(transcriptURL) else {
                throw LaunchError.invalidSetting("Chat carry-over can't write to Claude's default folders.")
            }
            guard !terminalSessions(in: transfer.targetConfig).contains(source.cliSessionID) else { throw ChatError.openInTerminal }
            guard fileType(transcriptURL) == nil || fileType(transcriptURL) == S_IFREG else { throw ChatError.unsupported }
            if !transfer.approvals.trusted {
                for folder in [transcriptURL.deletingLastPathComponent(), transfer.targetNamespace.appendingPathComponent("imported-staging")] {
                    guard fileType(folder) == nil || fileType(folder) == S_IFDIR else { throw ChatError.unsupported }
                }
            }
        }
        // A session the chat has left keeps its own file. It's only saved when the user replaces what they wrote there.
        let left = transfer.kind == .update && own?.cliSessionID != source.cliSessionID
        let files = [transfer.targetRecord, transcriptBytes != nil && !left ? transfer.targetTranscript : nil,
                     transcriptBytes != nil ? transcriptURL : nil].compactMap { $0 }.filter { manager.fileExists(atPath: $0.path) }
        if !files.isEmpty {
            let reason = transfer.kind == .replaceDiverged ? ChatBackup.Reason.replaced : .updated
            let folder = try backupFolder(in: backups, named: ChatBackup.name(transfer.chatID, reason, in: transfer.targetSpaceID), now: now)
            var saved: Set<URL> = []
            for file in files where saved.insert(file.standardizedFileURL.resolvingSymlinksInPath()).inserted {
                // Compare against exactly what will be written, including retained native-only lines.
                if file != transfer.targetRecord, let transcriptBytes,
                   let old = try? Data(contentsOf: file), hasPrefix(transcriptBytes, old) { continue }
                // Nor one whose lines are all among the carried messages, such as the staged copy being promoted.
                if file != transfer.targetRecord, (keepsNothing && file == transcriptURL)
                    || (try? Data(contentsOf: file)).map({ hasPrefix(transfer.transcript, $0) }) == true { continue }
                var backup = folder.appendingPathComponent(file.lastPathComponent)
                if manager.fileExists(atPath: backup.path) { backup = folder.appendingPathComponent("native-" + file.lastPathComponent) }
                try manager.copyItem(at: file, to: backup)
            }
        }
        if let transcriptURL, let transcriptBytes {
            try manager.createDirectory(at: transcriptURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            try writeAtomically(transcriptBytes, to: transcriptURL, cloning: transfer.cloneSources + [transcriptURL])
        }
        for file in transfer.files where !refused(file.target) { copy(file) }
        // Claude cleans up old message files, so what the user brings back counts as used now.
        if transfer.purpose == .restore, let transcriptURL { try? manager.setAttributes([.modificationDate: now], ofItemAtPath: transcriptURL.path) }
        if transfer.purpose != .carryOver {
            for tombstone in tombstones where fileType(tombstone) == S_IFREG { try manager.removeItem(at: tombstone) }
        }
        let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
        try writeAtomically(data, to: transfer.targetNamespace.appendingPathComponent(source.sessionID + ".json"))
    }

    /// Remove only unreferenced digest folders whose bytes provably survive in the current transcript.
    static func removeUnusedStaging(in namespace: URL, space: SpaceFolders) {
        let manager = FileManager.default
        let staging = namespace.appendingPathComponent("imported-staging")
        guard fileType(staging) == S_IFDIR,
              let entries = try? manager.contentsOfDirectory(at: namespace, includingPropertiesForKeys: nil),
              let candidates = try? manager.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) else { return }
        var references: [Data] = []
        for entry in entries {
            if fileType(entry) == S_IFDIR { continue }
            guard fileType(entry) == S_IFREG, let data = try? Data(contentsOf: entry) else { return }
            if entry.lastPathComponent.hasPrefix("local_"), entry.pathExtension == "json",
               (try? JSONSerialization.jsonObject(with: data)) == nil { return }
            references.append(data)
        }
        let visible = records(in: namespace, spaceID: space.spaceID)
        let folders = projectFolders(config: space.config)
        for folder in candidates where fileType(folder) == S_IFDIR {
            let name = folder.lastPathComponent
            guard name.count > 65 else { continue }
            let cli = String(name.dropLast(65))
            let suffix = name.suffix(65)
            guard safeIdentifier(cli), suffix.first == "-", suffix.dropFirst().allSatisfy({ "0123456789abcdef".contains($0) }),
                  !references.contains(where: { $0.range(of: Data(name.utf8)) != nil }),
                  let children = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            if children.isEmpty { _ = rmdir(folder.path); continue }
            guard children.count == 1, let file = children.first, file.lastPathComponent == cli + ".jsonl",
                  fileType(file) == S_IFREG else { continue }
            let copies = visible.filter { $0.cliSessionID == cli }
            guard copies.count == 1, let copy = copies.first,
                  let current = try? transcriptURL(for: copy, in: space, projectFolders: folders),
                  fileType(current, followingLinks: true) == S_IFREG,
                  let oldSize = (try? manager.attributesOfItem(atPath: file.path)[.size]) as? NSNumber,
                  let newSize = (try? manager.attributesOfItem(atPath: current.path)[.size]) as? NSNumber,
                  let old = try? Data(contentsOf: file), let data = try? Data(contentsOf: current),
                  (oldSize.uint64Value <= newSize.uint64Value && hasPrefix(data, old)) || messagesSurvive(old, in: data) else { continue }
            if unlink(file.path) == 0 { _ = rmdir(folder.path) }
        }
    }

    /// True when every line of `old` is a message whose uuid is also in `current`.
    /// Carrying a chat rewrites its paths, so an older staged copy is rarely a byte prefix of the chat it became.
    static func messagesSurvive(_ old: Data, in current: Data) -> Bool {
        func uuids(_ data: Data) -> [String]? {
            var found: [String] = []
            for range in lineRanges(data) {
                guard let uuid = autoreleasepool(invoking: { jsonObject(data[range])?["uuid"] as? String }) else { return nil }
                found.append(uuid)
            }
            return found
        }
        guard let kept = uuids(old), !kept.isEmpty else { return false }
        var present: Set<String> = []
        for range in lineRanges(current) {
            if let uuid = autoreleasepool(invoking: { jsonObject(current[range])?["uuid"] as? String }) { present.insert(uuid) }
        }
        return kept.allSatisfy(present.contains)
    }

    static func nativeTranscriptURL(config: URL, cwd: String, cliSessionID: String) throws -> URL {
        guard cwd.hasPrefix("/"), safeIdentifier(cliSessionID) else { throw ChatError.unsupported }
        // Claude uses NFC, then replaces every non-ASCII-alphanumeric UTF-16 unit with a dash.
        let units = Array(cwd.precomposedStringWithCanonicalMapping.utf16)
        var slug = String(units.map {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ? Character(UnicodeScalar($0)!) : "-"
        })
        guard !slug.isEmpty else { throw ChatError.unsupported }
        let projects = config.appendingPathComponent("projects", isDirectory: true).resolvingSymlinksInPath()
        // Past 200 characters Claude keeps the first 200 and appends a base-36 hash of the path.
        // Reuse a folder Claude already made for that prefix, since another Claude build may hash differently.
        if slug.count > 200 {
            let prefix = String(slug.prefix(200)) + "-"
            let hash = units.reduce(Int32(0)) { ($0 << 5) &- $0 &+ Int32($1) }
            slug = prefix + String(hash.magnitude, radix: 36)
            let existing = ((try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []).sorted()
            if !existing.contains(slug), let match = existing.first(where: {
                $0.hasPrefix(prefix) && $0.dropFirst(prefix.count).allSatisfy { $0.isASCII && ($0.isNumber || $0.isLowercase) }
            }) { slug = match }
        }
        guard slug.count <= 214 else { throw ChatError.unsupported }
        let project = projects.appendingPathComponent(slug, isDirectory: true).resolvingSymlinksInPath()
        guard project.path.hasPrefix(projects.path + "/") else { throw ChatError.unsupported }
        return project.appendingPathComponent(cliSessionID + ".jsonl")
    }

    /// Claude only adds to the end of a chat's file, and may have added more since `data` was read. So the file becomes an APFS
    /// clone of the first of `sources` that begins with `data`, or that `data` begins with. What they share takes no disk
    /// space and isn't written again.
    static func writeAtomically(_ data: Data, to url: URL, cloning sources: [URL] = []) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        if !sources.contains(where: { clone($0, as: data, at: temporary) }),
           !FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(temporary.path, url.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private static func clone(_ source: URL, as data: Data, at temporary: URL) -> Bool {
        guard fileType(source, followingLinks: true) == S_IFREG, let bytes = try? Data(contentsOf: source), !bytes.isEmpty,
              hasPrefix(bytes, data) || hasPrefix(data, bytes), clonefile(source.path, temporary.path, 0) == 0 else { return false }
        if fileSize(temporary) != Int64(data.count), let file = try? FileHandle(forWritingTo: temporary) {
            try? file.truncate(atOffset: UInt64(min(bytes.count, data.count)))
            try? file.write(contentsOf: data.dropFirst(bytes.count))
            try? file.close()
        }
        // Whatever happened to the source meanwhile, only exactly `data` is good enough.
        guard (try? Data(contentsOf: temporary)) == data, chmod(temporary.path, 0o600) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return true
    }

    // MARK: Sidebar groups

    /// Claude keeps the group each local chat is filed under only in that space, in `dframe-group-scopes` of
    /// `claude_desktop_config.json`, keyed by `<account>/<organization>`. The groups themselves belong to the account,
    /// so the same group has a different id in each account. At launch Claude adds the file's memberships for chats it
    /// has no group for and drops those naming a group the account lacks, so membership can be added but not changed.
    private static let groupScopes = "dframe-group-scopes"
    private static let codeSections = "dframe-code-sections"

    static func desktopConfig(_ space: SpaceFolders) -> URL {
        space.sessions.deletingLastPathComponent().appendingPathComponent("claude_desktop_config.json")
    }

    /// The account Claude was last signed in to there.
    static func lastAccount(in space: SpaceFolders) -> String? {
        let config = space.sessions.deletingLastPathComponent().appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: config) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["lastKnownAccountUuid"] as? String
    }

    private static func jsonFile(_ url: URL) -> [String: Any]? {
        guard fileType(url) == S_IFREG, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func sidebarPrefs(_ object: [String: Any]?) -> [String: Any]? {
        (object?["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any]
    }

    private static func scope(_ prefs: [String: Any], _ key: String, _ account: String) -> [String: Any]? {
        (prefs[key] as? [String: Any])?[account] as? [String: Any]
    }

    /// An account's Code groups. Claude lists a group without chats only among the sidebar sections.
    private static func codeGroups(_ prefs: [String: Any], scope account: String) -> [(id: String, name: String)] {
        let listed = (scope(prefs, groupScopes, account)?["groups"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            .filter { ($0["mode"] as? String ?? "code") == "code" }
        let sections = (scope(prefs, codeSections, account)?["sections"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            .filter { $0["kind"] as? String == "manual" }
        var groups: [(id: String, name: String)] = []
        for group in listed + sections {
            guard let id = group["id"] as? String, let name = group["name"] as? String,
                  !groups.contains(where: { $0.id == id }) else { continue }
            groups.append((id, name))
        }
        return groups
    }

    private static func sameGroupName(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(b.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// Files each chat in `namespace` that has no group there under the target account's group with the same name as its
    /// group in the most recently used other space holding it. A chat that space keeps ungrouped stays ungrouped, and so
    /// does one that was in that group here before. Returns the number of chats filed.
    /// The target's Claude must be stopped, and its settings file is saved in `backups` first. Without `backups` this only
    /// counts the chats, which is safe while Claude is running.
    static func carryGroups(to target: SpaceFolders, namespace: URL, chats: [Chat], spaces: [SpaceFolders],
                            cache: inout ChatSyncCache, backups: URL?, now: Date = Date()) throws -> Int {
        let url = desktopConfig(target)
        guard var object = jsonFile(url), var preferences = object["preferences"] as? [String: Any],
              var prefs = preferences["epitaxyPrefs"] as? [String: Any] else { return 0 }
        let scopeName = namespace.deletingLastPathComponent().lastPathComponent + "/" + namespace.lastPathComponent
        let targetGroups = codeGroups(prefs, scope: scopeName)
        guard !targetGroups.isEmpty else { return 0 }
        var own = scope(prefs, groupScopes, scopeName) ?? [:]
        var assignments = own["assignments"] as? [String: Any] ?? [:]
        var order = own["order"] as? [String: Any] ?? [:]
        var listed = own["groups"] as? [Any] ?? []
        // Claude rewrites its settings while it runs, so the newest file belongs to the space used last.
        let targetPath = AppModel.resolvedPath(url.path)
        var sources: [UUID: (prefs: [String: Any], modified: Date)] = [:]
        for space in spaces where space.spaceID != target.spaceID {
            let file = desktopConfig(space)
            guard AppModel.resolvedPath(file.path) != targetPath, let prefs = sidebarPrefs(jsonFile(file)),
                  let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            else { continue }
            sources[space.spaceID] = (prefs, modified)
        }
        let present = Set(records(in: namespace, spaceID: target.spaceID).map(\.sessionID))
        var filed: [String: String] = [:]
        for chat in chats where present.contains(chat.id) {
            let key = "code:" + chat.id, cacheKey = ChatSyncCache.key(target.spaceID, chat.id)
            if let id = assignments[key] as? String { cache.groups[cacheKey] = id }
            guard assignments[key] == nil,
                  let copy = chat.copies.filter({ sources[$0.spaceID] != nil }).max(by: {
                      let (a, b) = (sources[$0.spaceID]!.modified, sources[$1.spaceID]!.modified)
                      return a != b ? a < b : $0.namespace.path > $1.namespace.path
                  }) else { continue }
            let source = sources[copy.spaceID]!.prefs
            let sourceScope = copy.namespace.deletingLastPathComponent().lastPathComponent + "/" + copy.namespace.lastPathComponent
            guard let id = (scope(source, groupScopes, sourceScope)?["assignments"] as? [String: Any])?[key] as? String,
                  let name = codeGroups(source, scope: sourceScope).first(where: { $0.id == id })?.name,
                  let group = targetGroups.first(where: { sameGroupName($0.name, name) }),
                  cache.groups[cacheKey] != group.id else { continue }
            assignments[key] = group.id
            var members = order[group.id] as? [Any] ?? []
            if !members.contains(where: { $0 as? String == key }) { members.append(key) }
            order[group.id] = members
            if !listed.contains(where: { ($0 as? [String: Any])?["id"] as? String == group.id }) {
                listed.append(["id": group.id, "name": group.name, "mode": "code"])
            }
            filed[cacheKey] = group.id
        }
        guard !filed.isEmpty, let backups else { return filed.count }
        guard !target.refuses(url) else { throw LaunchError.invalidSetting("Chat carry-over can't write to Claude's default folders.") }
        own["groups"] = listed
        own["assignments"] = assignments
        own["order"] = order
        var scopes = prefs[groupScopes] as? [String: Any] ?? [:]
        scopes[scopeName] = own
        prefs[groupScopes] = scopes
        preferences["epitaxyPrefs"] = prefs
        object["preferences"] = preferences
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let folder = try backupFolder(in: backups, named: "sidebar", now: now)
        try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
        try writeAtomically(data, to: url)
        cache.groups.merge(filed) { _, new in new }
        return filed.count
    }

    static func continueURL(chatID: String) -> URL? {
        var components = URLComponents()
        components.scheme = "claude"
        components.host = "code"
        components.path = "/continue"
        components.queryItems = [URLQueryItem(name: "session", value: chatID)]
        return components.url
    }
}
