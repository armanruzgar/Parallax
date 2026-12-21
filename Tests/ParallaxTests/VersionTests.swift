import XCTest
@testable import Parallax

/// Chats that were continued separately in different spaces, and choosing which version to go on with.
final class VersionTests: ChatFixture {
    private typealias Folders = ClaudeChats.SpaceFolders

    /// What Continue Here in `target` offers, with the version of the space `kept` chosen.
    private func choose(_ kept: Folders? = nil, in target: Folders, _ spaces: [Folders]) throws -> ChatTransfer {
        let chat = try XCTUnwrap(ClaudeChats.scan(spaces).first { $0.id == chatID })
        return try ClaudeChats.prepare(chat: chat, target: target, spaces: spaces, for: .continueHere,
                                       keeping: kept.flatMap { kept in chat.copies.first { $0.spaceID == kept.spaceID } })
    }

    /// The same chat in both spaces, each with a message the other lacks. B's is the more recent one.
    private func writeSplitChat(_ a: Folders, _ b: Folders) throws {
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "from A"), line("assistant", "reply in A")], lastActivity: 100)
        try writeNativeChat(in: b, lines: [line("user", "hi"), line("user", "from B")], lastActivity: 200)
    }

    private func holders(_ transfer: ChatTransfer) -> [[UUID]] { transfer.versions.map { $0.copies.map(\.spaceID) } }

    func testEitherVersionCanBeKeptInEitherSpace() throws {
        for (keepsA, inA) in [(true, true), (true, false), (false, true), (false, false)] {
            let a = space("A-\(keepsA)-\(inA)"), b = space("B-\(keepsA)-\(inA)")
            try writeSplitChat(a, b)
            let (kept, target) = (keepsA ? a : b, inA ? a : b)
            let files = [try Data(contentsOf: native(a)), try Data(contentsOf: native(b))]
            let wanted = files[keepsA ? 0 : 1], replaced = files[inA ? 0 : 1]

            let offered = try choose(in: target, [a, b])
            XCTAssertEqual(holders(offered), [[b.spaceID], [a.spaceID]], "Most recent first")
            XCTAssertEqual(offered.versions.map(\.ownMessages), [1, 2])
            XCTAssertEqual(offered.version, offered.versions[0], "The most recent one is suggested")
            let transfer = try choose(kept, in: target, [a, b])
            XCTAssertEqual(transfer.version, transfer.versions[keepsA ? 1 : 0])
            XCTAssertEqual(transfer.kind, keepsA != inA ? .replaceDiverged : keepsA ? .updateMetadata : .upToDate)
            try? FileManager.default.removeItem(at: backups)
            try ClaudeChats.apply(transfer, backups: backups)
            XCTAssertEqual(try Data(contentsOf: native(target)), wanted)
            XCTAssertEqual(try savedFiles().contains { (try? Data(contentsOf: $0)) == replaced }, keepsA != inA, "What was replaced is saved")

            // From now on it's the version the other space is offered.
            let other = inA ? b : a
            let next = try choose(in: other, [a, b])
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(next.sourceTranscript)), wanted)
            XCTAssertEqual(next.versions.count, keepsA == inA ? 2 : 0)
            XCTAssertEqual(try choose(in: target, [a, b]).kind, .upToDate)
        }
    }

    func testSpaceWithoutTheChatCanGetEitherVersion() throws {
        let a = space("A"), b = space("B"), c = space("C"), d = space("D")
        try writeSplitChat(a, b)
        _ = try namespace(c)
        // D has the same messages as A, so there are still two versions.
        try writeNativeChat(in: d, lines: [line("user", "hi"), line("user", "from A"), line("assistant", "reply in A")], lastActivity: 50)
        let spaces = [a, b, c, d]
        XCTAssertEqual(holders(try choose(in: c, spaces)), [[b.spaceID], [a.spaceID, d.spaceID]])
        let transfer = try choose(a, in: c, spaces)
        XCTAssertEqual(transfer.kind, .add)
        try ClaudeChats.apply(transfer, backups: backups)
        XCTAssertEqual(try Data(contentsOf: native(c)), try Data(contentsOf: native(a)))
        XCTAssertEqual(try record(c)["lastActivityAt"] as? Double, 201, "More recent than the version that wasn't chosen")
        // The other spaces then follow the chosen version, except the one with messages of its own.
        XCTAssertEqual(try choose(in: d, spaces).source.spaceID, c.spaceID)
        XCTAssertEqual(ClaudeChats.syncAll(to: d, spaces: spaces, backups: backups).issues, [])
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).issues.count, 1)
    }

    func testCopiesWithoutMessagesOfTheirOwnAreNoVersions() throws {
        let a = space("A"), b = space("B"), new = "22222222-2222-4222-8222-222222222222"
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "more")], lastActivity: 200)
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100)
        XCTAssertEqual(try choose(in: b, [a, b]).versions, [], "An older copy")
        XCTAssertEqual(try choose(in: b, [a, b]).kind, .update)
        try writeNativeChat(in: b, lines: [line("user", "hi"), line("system", "a command")], lastActivity: 300)
        XCTAssertEqual(try choose(in: b, [a, b]).versions, [], "Only a command")
        // A cleared the chat and went on in a new session. B has nothing A's earlier session lacks.
        try writeNativeChat(in: a, lines: [line("user", "after")], lastActivity: 400, cliSessionID: new, extra: ["priorCliSessionIds": [cli]])
        XCTAssertEqual(try choose(in: b, [a, b]).versions, [], "Cleared since")
        try append("only in B", to: native(b))
        let offered = try choose(in: b, [a, b])
        XCTAssertEqual(holders(offered), [[a.spaceID], [b.spaceID]])
        XCTAssertEqual(offered.kind, .replaceDiverged)
        // B's version goes back to the session A has left.
        let transfer = try choose(b, in: a, [a, b])
        XCTAssertEqual(transfer.kind, .replaceDiverged)
        try ClaudeChats.apply(transfer, backups: backups)
        XCTAssertEqual(try record(a)["cliSessionId"] as? String, cli)
        XCTAssertEqual(try Data(contentsOf: native(a)), try Data(contentsOf: native(b)))
        XCTAssertTrue(try savedFiles().contains { $0.lastPathComponent == new + ".jsonl" })
    }

    func testMessagesArriveWhenTheNewestCopyHasNoneOfItsOwn() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("system", "a command")], lastActivity: 300)
        try writeNativeChat(in: b, lines: [line("user", "hi"), line("user", "from B")], lastActivity: 200)
        let before = try Data(contentsOf: native(a)), wanted = try Data(contentsOf: native(b))
        XCTAssertEqual(try pending(a, [a, b]), .init(chats: 1))
        for target in [a, b, a, b] {
            XCTAssertEqual(ClaudeChats.syncAll(to: target, spaces: [a, b], backups: backups).issues, [])
            XCTAssertEqual(try Data(contentsOf: native(target)), wanted)
            XCTAssertEqual(try record(target)["lastActivityAt"] as? Double, 300)
        }
        XCTAssertTrue(try savedFiles().contains { (try? Data(contentsOf: $0)) == before })
    }

    func testRewindingWithoutANewMessageIsNotUndone() throws {
        for names in [["A", "B"], ["Z", "Y"]] {
            let a = space(names[0]), b = space(names[1]), new = "33333333-3333-4333-8333-333333333333"
            for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "one"), line("user", "two")], lastActivity: 100) }
            try writeNativeChat(in: a, lines: [line("user", "one")], lastActivity: 200, cliSessionID: new, extra: ["priorCliSessionIds": [cli]])
            for target in [a, b, a, b] {
                XCTAssertEqual(ClaudeChats.syncAll(to: target, spaces: [a, b], backups: backups).issues, [])
                XCTAssertEqual(try record(a)["cliSessionId"] as? String, new)
            }
            try append("three", to: native(a, cli: new))
            try editRecord(a) { $0["lastActivityAt"] = 300 }
            XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1)
            XCTAssertEqual(try record(b)["cliSessionId"] as? String, new)
            XCTAssertEqual(try Data(contentsOf: native(b, cli: new)), try Data(contentsOf: native(a, cli: new)))
        }
    }

    func testVersionThatIsGoneAsksToChooseAgain() throws {
        let a = space("A"), b = space("B")
        try writeSplitChat(a, b)
        let kept = try XCTUnwrap(ClaudeChats.scan([a]).first?.copies.first)
        try FileManager.default.removeItem(at: recordURL(a))
        let chat = try XCTUnwrap(ClaudeChats.scan([a, b]).first)
        XCTAssertThrowsError(try ClaudeChats.prepare(chat: chat, target: b, spaces: [a, b], for: .continueHere, keeping: kept)) {
            guard case ChatError.versionGone = $0 else { return XCTFail("\($0)") }
        }
        // The same when its messages can't be read any more. The other version must not replace it unasked.
        try writeSplitChat(a, b)
        try Data("{broken\n".utf8).write(to: native(a))
        XCTAssertThrowsError(try choose(a, in: a, [a, b]))
    }

    func testAReplyCountsAsOneMessage() throws {
        let a = space("A"), b = space("B")
        func entry(_ type: String, _ content: Any, _ extra: [String: Any] = [:]) -> String {
            let object: [String: Any] = ["type": type, "uuid": UUID().uuidString, "cwd": cwd, "message": ["role": type, "content": content]]
            return String(decoding: try! JSONSerialization.data(withJSONObject: object.merging(extra) { $1 }, options: [.sortedKeys]), as: UTF8.self)
        }
        let result: [[String: Any]] = [["type": "tool_result", "content": "done"]]
        try writeNativeChat(in: a, lines: [line("user", "hi"), entry("user", "Fix it"), entry("assistant", [["type": "tool_use"]]), entry("user", result),
                                           entry("assistant", [["type": "text"]]), entry("user", "A subagent's", ["isSidechain": true]),
                                           entry("user", "A note", ["isMeta": true]), entry("user", [["type": "text"], ["type": "image"]])], lastActivity: 100)
        try writeNativeChat(in: b, lines: [line("user", "hi"), entry("user", result)], lastActivity: 200)
        XCTAssertEqual(try choose(in: b, [a, b]).versions.map(\.ownMessages), [1, 3], "The rest of a reply still counts as one")
    }
}
