import Foundation

/// A chat as it was in a space before Parallax replaced or deleted it there.
struct ChatBackup: Identifiable, Equatable, Sendable {
    enum Reason: String, Sendable { case replaced, deleted, updated, archived }

    var folder: URL
    var savedAt: Date
    var reason: Reason
    /// The space it was in. Older versions of Parallax didn't note it.
    var spaceID: UUID?
    /// The saved copy, as if the backup folder were a space of its own.
    var copy: ChatCopy

    var id: String { folder.lastPathComponent }
    var chat: Chat { Chat(id: copy.sessionID, copies: [copy]) }

    /// What a backup folder's name says between its time and a random ending. Older versions of Parallax wrote only the chat.
    static func name(_ chatID: String, _ reason: Reason, in spaceID: UUID) -> String { "\(chatID)-\(reason.rawValue)-\(spaceID)" }
}

extension ClaudeChats {
    /// The chats the user can bring back, most recent first: deleted ones, and versions that were replaced. An archived
    /// chat can be unarchived in Claude, and an updated one has kept its messages.
    static func backedUpChats(in backups: URL, spaces: [SpaceFolders]) -> [ChatBackup] {
        let manager = FileManager.default
        let present = Set(spaces.flatMap(namespaces).flatMap { (try? manager.contentsOfDirectory(atPath: $0.path)) ?? [] })
        let folders = (try? manager.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> ChatBackup? in
            let files = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
            guard let savedAt = Housekeeping.backupDate(folder),
                  let file = files.first(where: { $0.hasPrefix("local_") && $0.hasSuffix(".json") }) else { return nil }
            let details = folder.lastPathComponent.dropFirst("2026-09-12T10-00-00Z-".count + file.count - ".json".count + 1)
            let named = ChatBackup.Reason(rawValue: String(details.prefix { $0 != "-" }))
            guard named != .updated, named != .archived,
                  let data = try? Data(contentsOf: folder.appendingPathComponent(file)),
                  let copy = parseRecord(data, namespace: folder, spaceID: UUID()), file == copy.sessionID + ".json" else { return nil }
            let hasMessages = files.contains(copy.cliSessionID + ".jsonl")
            guard named != nil || hasMessages || !present.contains(file) else { return nil }
            let reason = named ?? (hasMessages ? .replaced : .deleted)
            let space = UUID(uuidString: String(details.dropFirst(reason.rawValue.count + 1).prefix(36)))
            return ChatBackup(folder: folder, savedAt: savedAt, reason: reason, spaceID: space, copy: copy)
        }.sorted { ($0.savedAt, $0.id) > ($1.savedAt, $1.id) }
    }

    /// Works out what putting a saved chat back in `target` would write, without changing anything.
    static func prepareRestore(_ backup: ChatBackup, target: SpaceFolders, spaces: [SpaceFolders], now: Date = Date()) throws -> ChatTransfer {
        let saved = backup.copy
        var folders = projectFolders(for: spaces)
        // The messages stayed in the space if they weren't replaced, or if an older version of Parallax deleted the chat.
        let elsewhere = backup.spaceID.flatMap { folders[$0] } ?? folders.values.reduce(into: ProjectFolders()) { $0.merge($1, uniquingKeysWith: +) }
        let backupFolders = projectFolders([backup.folder])
        folders[saved.spaceID] = nativeTranscripts(cliSessionID: saved.cliSessionID, in: backupFolders).isEmpty ? elsewhere : backupFolders
        let source = SpaceFolders(spaceID: saved.spaceID, name: "the backup", root: backup.folder, config: backup.folder)
        let copies = scan(spaces).first { $0.id == saved.sessionID }?.copies ?? []
        var transfer = try prepare(chat: Chat(id: saved.sessionID, copies: copies + [saved]), target: target, spaces: spaces + [source],
                                   targetNamespace: primaryNamespace(in: target), projectFolders: folders, for: .restore, keeping: saved, now: now)
        transfer.backup = backup
        // A chat that goes back to its own space gets its own settings back too.
        if transfer.kind == .add, backup.spaceID == target.spaceID {
            transfer.ownRecord = try Data(contentsOf: backup.folder.appendingPathComponent(saved.sessionID + ".json"))
            transfer.targetCwd = saved.cwd
        }
        return transfer
    }
}
