import XCTest
@testable import Parallax

/// Bringing back chats that Parallax deleted or replaced, from its backups.
final class RestoreTests: ChatFixture {
    private typealias Folders = ClaudeChats.SpaceFolders
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func listed(_ spaces: [Folders]) -> [ChatBackup] { ClaudeChats.backedUpChats(in: backups, spaces: spaces) }

    @discardableResult
    private func restore(_ backup: ChatBackup, in target: Folders, _ spaces: [Folders]) throws -> ChatTransfer {
        let transfer = try ClaudeChats.prepareRestore(backup, target: target, spaces: spaces, now: now)
        try ClaudeChats.apply(transfer, backups: backups, now: now)
        return transfer
    }

    private func markers(_ space: Folders) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: namespace(space).path).filter { $0.hasPrefix("deleted_") }
    }

    func testDeletedChatComesBackAsItWasAndStays() throws {
        let a = space("A"), b = space("B")
        for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "one"), line("assistant", "two")], lastActivity: 100) }
        try editRecord(b) {
            $0["lastTurnEdgeAt"] = 90; $0["model"] = "own"; $0["prs"] = ["pr"]; $0["worktreePath"] = self.cwd
            $0["enabledMcpTools"] = ["tool": true]; $0["priorCliSessionIds"] = ["earlier"]
        }
        let messages = try Data(contentsOf: native(b)), before = try record(b)
        try deleteInClaude(a, at: 200)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).deleted, 1)
        // Claude notes the session as deleted too, and later cleans up its messages.
        try Data("200".utf8).write(to: namespace(b).appendingPathComponent("deleted_" + cli))
        try FileManager.default.removeItem(at: native(b))

        let backup = try XCTUnwrap(listed([a, b]).first)
        XCTAssertEqual(listed([a, b]).count, 1)
        XCTAssertEqual(backup.reason, .deleted)
        XCTAssertEqual(backup.spaceID, b.spaceID)
        XCTAssertEqual(backup.chat.title, "Fix the build")
        XCTAssertEqual(try restore(backup, in: b, [a, b]).kind, .add)
        XCTAssertEqual(try Data(contentsOf: native(b)), messages)
        let after = try record(b)
        for key in before.keys where !["lastActivityAt", "spawnSeed"].contains(key) {
            XCTAssertEqual(after[key] as? NSObject, before[key] as? NSObject, key)
        }
        XCTAssertEqual(after["lastActivityAt"] as? Double, now.timeIntervalSince1970 * 1000)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: native(b).path)[.modificationDate] as? Date, now, "Not old enough to clean up")
        XCTAssertEqual(try markers(b), [])

        // A's deletion doesn't take it away again, and A doesn't get it back unasked.
        for target in [b, a, b] {
            let result = ClaudeChats.syncAll(to: target, spaces: [a, b], backups: backups)
            XCTAssertEqual([result.deleted, result.transferred, result.issues.count], [0, 0, 0])
        }
        XCTAssertEqual(ClaudeChats.scan([a, b]).first?.copies.map(\.spaceID), [b.spaceID])
        let chat = try XCTUnwrap(ClaudeChats.scan([a, b]).first)
        try ClaudeChats.apply(ClaudeChats.prepare(chat: chat, target: a, spaces: [a, b], for: .continueHere), backups: backups)
        XCTAssertEqual(try markers(a), [])
        XCTAssertEqual(try Data(contentsOf: native(a)), messages)
        XCTAssertEqual(ClaudeChats.syncAll(to: a, spaces: [a, b], backups: backups).deleted, 0)
        XCTAssertEqual(ClaudeChats.scan([a, b]).first?.copies.count, 2)
    }

    func testDeletedChatComesBackInAnotherSpaceWithEverythingItHad() throws {
        let a = space("A"), b = space("B"), c = space("C"), earlier = "22222222-2222-4222-8222-222222222222"
        for space in [a, b] {
            try writeNativeChat(in: space, lines: [line("user", "before")], lastActivity: 50, cliSessionID: earlier)
            try writeNativeChat(in: space, lines: [line("user", "after")], lastActivity: 100, extra: ["priorCliSessionIds": [earlier]])
        }
        _ = try namespace(c)
        let subagent = "projects/-work-project/\(cli)/subagents/agent-one.jsonl", checkpoint = "file-history/\(cli)/abc@v1"
        for file in [subagent, checkpoint].map(b.config.appendingPathComponent) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: file)
        }
        try deleteInClaude(a, at: 200)
        let spaces = [a, b, c]
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).deleted, 1)
        XCTAssertEqual(try restore(XCTUnwrap(listed(spaces).first), in: c, spaces).kind, .add)
        XCTAssertEqual(try record(c)["priorCliSessionIds"] as? [String], [earlier])
        for session in [cli, earlier] { XCTAssertEqual(try Data(contentsOf: native(c, cli: session)), try Data(contentsOf: native(b, cli: session))) }
        for file in [subagent, checkpoint] { XCTAssertTrue(FileManager.default.fileExists(atPath: c.config.appendingPathComponent(file).path), file) }
        XCTAssertEqual(ClaudeChats.syncAll(to: c, spaces: spaces, backups: backups).deleted, 0)
        XCTAssertNil(try record(c)["enabledMcpTools"])
    }

    func testReplacedVersionComesBack() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "from A")], lastActivity: 200)
        try writeNativeChat(in: b, lines: [line("user", "hi"), line("user", "from B")], lastActivity: 100)
        let own = try Data(contentsOf: native(b)), other = try Data(contentsOf: native(a))
        try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
        XCTAssertEqual(try Data(contentsOf: native(b)), other)

        let backup = try XCTUnwrap(listed([a, b]).first)
        XCTAssertEqual(backup.reason, .replaced)
        XCTAssertEqual(backup.spaceID, b.spaceID)
        XCTAssertEqual(try restore(backup, in: b, [a, b]).kind, .replaceDiverged)
        XCTAssertEqual(try Data(contentsOf: native(b)), own)
        XCTAssertEqual(listed([a, b]).count, 2, "What this replaced can come back too")
        XCTAssertEqual(listed([a, b]).first?.savedAt, now, "Most recent first")
        XCTAssertEqual(try ClaudeChats.prepareRestore(backup, target: b, spaces: [a, b], now: now).kind, .upToDate)
        // Both spaces keep their version until the user chooses.
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).issues, [])
        XCTAssertEqual(ClaudeChats.syncAll(to: a, spaces: [a, b], backups: backups).issues.count, 1)
        XCTAssertEqual([try Data(contentsOf: native(a)), try Data(contentsOf: native(b))], [other, own])
        // The other space can have it as well.
        XCTAssertEqual(try restore(backup, in: a, [a, b]).kind, .replaceDiverged)
        XCTAssertEqual(try Data(contentsOf: native(a)), own)
    }

    func testRestoringKeepsMessagesWrittenSinceInAnotherSpace() throws {
        let a = space("A"), b = space("B"), c = space("C")
        for space in [a, b, c] { try writeNativeChat(in: space, lines: [line("user", "one")], lastActivity: 100) }
        let spaces = [a, b, c]
        try deleteInClaude(a, at: 200)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).deleted, 1)
        try append("two", to: native(c))
        try editRecord(c) { $0["lastActivityAt"] = 300 }
        try restore(XCTUnwrap(listed(spaces).first), in: b, spaces)
        XCTAssertEqual(try Data(contentsOf: native(b)), try Data(contentsOf: native(c)))
    }

    func testContinuingAChatOutlivesAnEarlierDeletionOrArchive() throws {
        let a = space("A"), b = space("B"), c = space("C"), spaces = [a, b, c]
        func continueHere(in target: Folders) throws -> ChatTransfer.Kind {
            let chat = try XCTUnwrap(ClaudeChats.scan(spaces).first)
            let transfer = try ClaudeChats.prepare(chat: chat, target: target, spaces: spaces, for: .continueHere, now: now)
            try ClaudeChats.apply(transfer, backups: backups)
            return transfer.kind
        }
        for space in spaces { try writeNativeChat(in: space, lines: [line("user", "one")], lastActivity: 100) }
        XCTAssertEqual(try continueHere(in: b), .upToDate)
        try deleteInClaude(a, at: 200)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).deleted, 1)
        XCTAssertEqual(try continueHere(in: b), .add)
        XCTAssertEqual(try continueHere(in: b), .upToDate)
        for target in [b, c] { XCTAssertEqual(ClaudeChats.syncAll(to: target, spaces: spaces, backups: backups).deleted, 0) }
        XCTAssertEqual(Set(ClaudeChats.scan(spaces).flatMap(\.copies).map(\.spaceID)), [b.spaceID, c.spaceID])

        for space in spaces { try writeNativeChat(in: space, lines: [line("user", "one")], lastActivity: 100) }
        try FileManager.default.removeItem(at: namespace(a).appendingPathComponent("deleted_" + chatID.dropFirst(6)))
        try editRecord(a) { $0["isArchived"] = true; $0["archiveSetAtMs"] = 300 }
        XCTAssertEqual(try continueHere(in: b), .updateMetadata)
        for target in [b, c] { XCTAssertEqual(ClaudeChats.syncAll(to: target, spaces: spaces, backups: backups).archived, 0) }
    }

    func testOnlyDeletedAndReplacedChatsAreListed() throws {
        let a = space("A"), b = space("B")
        for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "one")], lastActivity: 100) }
        try append("two", to: native(a))
        try editRecord(a) { $0["lastActivityAt"] = 200 }
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1)
        try editRecord(a) { $0["isArchived"] = true; $0["archiveSetAtMs"] = 300 }
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).archived, 1)
        XCTAssertEqual(try savedFiles().count, 2, "Both are saved")
        XCTAssertEqual(listed([a, b]), [])
        XCTAssertEqual(listed([]), [])
    }

    func testBackupsOfOlderVersionsAreListed() throws {
        let a = space("A"), b = space("B")
        /// Older versions named the folder only after the time and the chat.
        func save(_ id: String, record: [String: Any]? = nil, messages: [String] = [], stamp: String = "2027-01-0\(Int.random(in: 1...9))T10-00-00Z") throws {
            let folder = backups.appendingPathComponent("\(stamp)-\(id)-1234abcd")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let record = record ?? ["sessionId": id, "cliSessionId": cli, "cwd": cwd, "title": id, "lastActivityAt": 100]
            try JSONSerialization.data(withJSONObject: record).write(to: folder.appendingPathComponent(id + ".json"))
            if !messages.isEmpty { try Data((messages.joined(separator: "\n") + "\n").utf8).write(to: folder.appendingPathComponent(cli + ".jsonl")) }
        }
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100)
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100, chatID: "local_archived", extra: ["isArchived": true])
        _ = try namespace(b)
        try save(chatID, messages: [line("user", "hi"), line("user", "replaced")])
        try save("local_gone")
        try save("local_archived")
        try save("local_broken", record: ["sessionId": "local_broken"])
        try save("local_unstamped", stamp: "yesterday")
        try save("sidebar")
        var found = Dictionary(uniqueKeysWithValues: listed([a, b]).map { ($0.copy.sessionID, $0) })
        XCTAssertEqual(found.mapValues(\.reason), [chatID: .replaced, "local_gone": .deleted])
        XCTAssertTrue(found.values.allSatisfy { $0.spaceID == nil })
        XCTAssertEqual(try restore(XCTUnwrap(found[chatID]), in: b, [a, b]).kind, .add)
        XCTAssertEqual(try String(contentsOf: native(b), encoding: .utf8), line("user", "hi") + "\n" + line("user", "replaced") + "\n")
        // Its messages are still in the space the chat was in.
        try FileManager.default.removeItem(at: native(b))
        XCTAssertEqual(try restore(XCTUnwrap(found.removeValue(forKey: "local_gone")), in: b, [a, b]).kind, .add)
        XCTAssertEqual(try Data(contentsOf: native(b)), try Data(contentsOf: native(a)))
        try FileManager.default.removeItem(at: native(a))
        try FileManager.default.removeItem(at: native(b))
        try FileManager.default.removeItem(at: recordURL(b, id: "local_gone"))
        XCTAssertThrowsError(try restore(XCTUnwrap(listed([a, b]).first { $0.copy.sessionID == "local_gone" }), in: b, [a, b])) {
            XCTAssertEqual($0.localizedDescription, "This chat's messages couldn't be found.")
        }
    }

    func testArchivedChatIsUnarchivedInClaudeInstead() throws {
        let a = space("A"), b = space("B")
        for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "one")], lastActivity: 100) }
        try deleteInClaude(a, at: 200)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).deleted, 1)
        try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 100, extra: ["isArchived": true])
        let before = try Data(contentsOf: recordURL(a))
        XCTAssertThrowsError(try restore(XCTUnwrap(listed([a, b]).first), in: a, [a, b])) {
            XCTAssertEqual($0.localizedDescription, "This chat is archived in that account. Unarchive it in Claude there first, or choose another account.")
        }
        XCTAssertEqual(try Data(contentsOf: recordURL(a)), before)
    }
}
