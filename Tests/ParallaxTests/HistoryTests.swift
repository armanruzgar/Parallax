import XCTest
@testable import Parallax

final class HistoryTests: ChatFixture {
    private let new = "99999999-9999-4999-8999-999999999999"

    /// The chat as Claude keeps it after `/clear`: a new session, and the old one's messages under its own id.
    private func writeClearedChat(in space: ClaudeChats.SpaceFolders, lastActivity: Double = 200) throws {
        try writeNativeChat(in: space, lines: [line("user", "before"), line("user", "the clear")], lastActivity: 100)
        try writeNativeChat(in: space, lines: [line("user", "after")], lastActivity: lastActivity, cliSessionID: new, extra: [
            "priorCliSessionIds": [cli], "priorCliSessionLeftAt": [cli: 150],
            "clearHistory": ["current": ["id": "now", "parent": "then"], "left": [["id": "then", "cliSessionId": cli, "folder": cwd]]]])
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    private func files(_ space: ClaudeChats.SpaceFolders, _ session: String? = nil) -> URL { native(space, cli: session).deletingPathExtension() }

    private func checkpoints(_ space: ClaudeChats.SpaceFolders) -> URL { space.config.appendingPathComponent("file-history/\(cli)") }

    private func assertSettled(_ spaces: [ClaudeChats.SpaceFolders], line: UInt = #line) {
        for target in spaces {
            let result = ClaudeChats.syncAll(to: target, spaces: spaces, backups: backups)
            XCTAssertEqual(result.transferred, 0, target.name, line: line)
            XCTAssertTrue(result.issues.isEmpty, "\(result.issues)", line: line)
        }
    }

    func testMessagesFromBeforeAClearComeAlong() throws {
        let a = space("A"), b = space("B")
        try writeClearedChat(in: a)
        try write("{}\n", to: files(a).appendingPathComponent("subagents/agent-1.jsonl"))
        _ = try namespace(b)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1)
        XCTAssertEqual(try Data(contentsOf: native(b)), try Data(contentsOf: native(a)))
        XCTAssertEqual(text(files(b).appendingPathComponent("subagents/agent-1.jsonl")), "{}\n")
        for key in ["priorCliSessionIds", "priorCliSessionLeftAt", "clearHistory"] {
            XCTAssertEqual(try record(b)[key] as? NSObject, try record(a)[key] as? NSObject, key)
        }
        assertSettled([a, b])
    }

    func testCopyWithoutItsEarlierMessagesCatchesUpOnce() throws {
        for newest in [100.0, 300] {
            let a = space("A-\(newest)"), b = space("B-\(newest)")
            try writeClearedChat(in: a)
            try writeNativeChat(in: b, lines: [line("user", "after")], lastActivity: newest, cliSessionID: new, extra: ["memoryOff": true])
            XCTAssertEqual(try transfer(to: b, spaces: [a, b]).kind, .updateMetadata)
            XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1)
            XCTAssertEqual(try record(b)["priorCliSessionIds"] as? [String], [cli])
            XCTAssertNotNil(try record(b)["clearHistory"])
            XCTAssertEqual(try Data(contentsOf: native(b)), try Data(contentsOf: native(a)))
            XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 0)
        }
    }

    func testCopyThatOnlyNamesItsEarlierSessionGetsTheRestWithTheNextChange() throws {
        let a = space("A"), b = space("B")
        try writeClearedChat(in: a)
        try writeNativeChat(in: b, lines: [line("user", "before")], lastActivity: 100)
        try writeNativeChat(in: b, lines: [line("user", "after")], lastActivity: 200, cliSessionID: new,
                            extra: ["priorCliSessionIds": [cli], "clearHistory": NSNull()])
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1, "The rest of the earlier messages")
        XCTAssertNotNil(try record(b)["clearHistory"] as? [String: Any])
        // Claude itself drops this in some accounts, so it's no reason to write a chat again.
        try editRecord(b) { $0["clearHistory"] = nil }
        XCTAssertEqual(try transfer(to: b, spaces: [a, b]).kind, .upToDate)
    }

    func testEarlierSessionWithOtherMessagesIsNotOverwritten() throws {
        let a = space("A"), b = space("B")
        try writeClearedChat(in: a)
        try writeNativeChat(in: b, lines: [line("user", "B's own")], lastActivity: 50)
        let own = try Data(contentsOf: native(b))
        try writeNativeChat(in: b, lines: [line("user", "after")], lastActivity: 100, cliSessionID: new)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1)
        XCTAssertEqual(try Data(contentsOf: native(b)), own)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 0)
    }

    func testChatContinuedSeparatelyAfterAClearIsLeftAlone() throws {
        let a = space("A"), b = space("B")
        try writeClearedChat(in: a)
        try writeNativeChat(in: b, lines: [line("user", "before"), line("user", "only in B")], lastActivity: 100)
        let before = [try Data(contentsOf: native(b)), try Data(contentsOf: recordURL(b))]
        let result = ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups)
        XCTAssertEqual(result.transferred, 0)
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertTrue(try XCTUnwrap(result.issues.first).contains("continued separately"))
        XCTAssertEqual([try Data(contentsOf: native(b)), try Data(contentsOf: recordURL(b))], before)
        XCTAssertTrue(try savedFiles().isEmpty)

        let chosen = try transfer(to: b, spaces: [a, b])
        XCTAssertEqual(chosen.kind, .replaceDiverged)
        try ClaudeChats.apply(chosen, backups: backups)
        XCTAssertEqual(try record(b)["cliSessionId"] as? String, new)
        XCTAssertEqual(try Data(contentsOf: native(b)), before[0], "B's own session stays, under its old id")
        XCTAssertTrue(try savedFiles().contains { (try? Data(contentsOf: $0)) == before[0] })
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 0)
    }

    func testSessionTheSourceLeftIsLookedUpInEverySpace() throws {
        for complete in [true, false] {
            let a = space("A-\(complete)"), b = space("B-\(complete)"), c = space("C-\(complete)")
            try writeClearedChat(in: a)
            try FileManager.default.removeItem(at: native(a))
            try writeNativeChat(in: b, lines: [line("user", "before"), line("user", "the clear")], lastActivity: 90)
            try writeNativeChat(in: c, lines: [line("user", "before")] + (complete ? [line("user", "the clear")] : []), lastActivity: 80)
            XCTAssertEqual(try transfer(to: b, spaces: [a, b, c]).kind, complete ? .update : .replaceDiverged)
        }
    }

    func testMessagesAddedToASessionTheSourceWentBackToAreKept() throws {
        let a = space("A"), b = space("B")
        for space in [a, b] {
            try writeNativeChat(in: space, lines: [line("user", "after")], lastActivity: 100, cliSessionID: new)
            try writeNativeChat(in: space, lines: [line("user", "before"), line("user", "only in \(space.name)")], lastActivity: 200)
        }
        try editRecord(a) { $0["priorCliSessionIds"] = [new] }
        try editRecord(b) { $0["cliSessionId"] = new; $0["priorCliSessionIds"] = [cli]; $0["lastActivityAt"] = 100 }
        let own = try Data(contentsOf: native(b))
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).issues.count, 1)
        XCTAssertEqual(try Data(contentsOf: native(b)), own)
        XCTAssertEqual(try record(b)["cliSessionId"] as? String, new)
    }

    func testChatClearedInTheDestinationIsLeftAlone() throws {
        let a = space("A"), b = space("B")
        for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "hi")], lastActivity: 100) }
        try editRecord(b) { $0["cliSessionId"] = nil; $0["priorCliSessionIds"] = [cli] }
        var cache = ChatSyncCache()
        let result = ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups, cache: &cache)
        XCTAssertEqual(result.transferred, 0)
        XCTAssertTrue(result.issues.isEmpty, "\(result.issues)")
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups, cache: &cache).checked, 0)
        XCTAssertThrowsError(try transfer(to: b, spaces: [a, b])) { XCTAssertTrue("\($0.localizedDescription)".contains("cleared")) }
    }

    func testSessionFilesComeAlongAndGrow() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100)
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100)
        let agent = "subagents/agent-1.jsonl", output = "tool-results/nested/out.txt"
        try write("{\"m\":1}\n", to: files(a).appendingPathComponent(agent))
        try write("part", to: files(a).appendingPathComponent(output))
        try write("v1", to: checkpoints(a).appendingPathComponent("abc@v1"))
        try write("half a line", to: files(a).appendingPathComponent("subagents/agent-2.jsonl"))
        XCTAssertEqual(try transfer(to: b, spaces: [a, b]).kind, .updateMetadata, "A copy made without them catches up")
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1)
        XCTAssertEqual(text(files(b).appendingPathComponent(agent)), "{\"m\":1}\n")
        XCTAssertEqual(text(files(b).appendingPathComponent(output)), "part")
        XCTAssertEqual(text(checkpoints(b).appendingPathComponent("abc@v1")), "v1")
        XCTAssertNil(text(files(b).appendingPathComponent("subagents/agent-2.jsonl")))
        assertSettled([a, b])

        // The same subagent keeps working in A, and both spaces changed the output.
        try write("{\"m\":1}\n{\"m\":2}\n", to: files(a).appendingPathComponent(agent))
        try write("part, finished", to: files(a).appendingPathComponent(output))
        try write("other", to: files(b).appendingPathComponent(output))
        try append("more", to: native(a))
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 1)
        XCTAssertEqual(text(files(b).appendingPathComponent(agent)), "{\"m\":1}\n{\"m\":2}\n")
        XCTAssertEqual(text(files(b).appendingPathComponent(output)), "other")
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 0)
        XCTAssertFalse(try FileManager.default.subpathsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".tmp") })
    }

    func testSessionFilesAreNotWrittenThroughLinks() throws {
        let a = space("A"), b = space("B")
        let outside = root.appendingPathComponent("outside")
        for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", "hi")], lastActivity: 100) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: files(b), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: b.config.appendingPathComponent("file-history"), withDestinationURL: outside)
        try write("{}\n", to: files(a).appendingPathComponent("subagents/agent-1.jsonl"))
        try write("v1", to: checkpoints(a).appendingPathComponent("abc@v1"))
        XCTAssertEqual(try transfer(to: b, spaces: [a, b]).kind, .upToDate)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).transferred, 0)
        XCTAssertTrue(try FileManager.default.subpathsOfDirectory(atPath: outside.path).isEmpty)
    }
}
