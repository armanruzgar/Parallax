import XCTest
@testable import Parallax

final class ChatSettingsTests: ChatFixture {
    func testNewCopyCarriesSettingsAndMarks() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 200, extra: [
            "memoryOff": true, "model": "model-a", "effort": "high", "effortInherited": false,
            "spawnSeed": ["systemPrompt": "hello", "token": "secret"], "recordKind": "ccd"
        ])
        _ = try namespace(b)
        try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
        let result = try record(b)
        XCTAssertEqual(result["memoryOff"] as? Bool, true)
        XCTAssertEqual(result["model"] as? String, "model-a")
        XCTAssertEqual(result["effort"] as? String, "high")
        XCTAssertEqual((result["spawnSeed"] as? [String: String])?["systemPrompt"], "hello")
        XCTAssertNil((result["spawnSeed"] as? [String: String])?["token"])
    }

    func testUpdateMergesSettingsAndMessageState() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "more")], lastActivity: 200, extra: [
            "model": "source", "memoryOff": true, "toolsHeldFor": "source", "writtenRepositories": ["a", "b"], "branch": "source"
        ])
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100, extra: [
            "model": "own", "gmailDownloadCalled": true, "toolsHeldUntilAnswer": true, "writtenRepositories": ["b", "c"], "branch": "own", "someFutureField": "drop"
        ])
        try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
        let result = try record(b)
        XCTAssertEqual(result["model"] as? String, "own")
        XCTAssertEqual(result["memoryOff"] as? Bool, true)
        XCTAssertEqual(result["gmailDownloadCalled"] as? Bool, true)
        XCTAssertNil(result["toolsHeldUntilAnswer"])
        XCTAssertEqual(result["toolsHeldFor"] as? String, "source")
        XCTAssertEqual(result["writtenRepositories"] as? [String], ["b", "c", "a"])
        XCTAssertEqual(result["branch"] as? String, "own")
        XCTAssertNil(result["someFutureField"])
    }

    func testMarksAndNewestChosenTitleUpdateWithoutMessages() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100, title: "New name", extra: ["titleSource": "user", "titleSetAtMs": 20, "memoryOff": true])
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100, title: "Old name", extra: ["titleSource": "tool", "titleSetAtMs": 10])
        let chat = try XCTUnwrap(ClaudeChats.scan([a, b]).first)
        XCTAssertEqual(chat.title, "New name")
        let prepared = try transfer(to: b, spaces: [a, b])
        XCTAssertEqual(prepared.kind, .updateMetadata)
        try ClaudeChats.apply(prepared, backups: backups)
        XCTAssertEqual(try record(b)["title"] as? String, "New name")
        XCTAssertEqual(try record(b)["titleSetAtMs"] as? Double, 20)
        XCTAssertEqual(try record(b)["memoryOff"] as? Bool, true)
    }

    func testUntimedTitleOfTheSourceWinsAfterItsApprovalsChanged() throws {
        let a = space("A"), b = space("B")
        for (space, title) in [(a, "A name"), (b, "B name")] {
            try writeNativeChat(in: space, lines: [line("user", "hi")], lastActivity: 100, title: title, extra: ["titleSource": "user"])
        }
        let chat = try XCTUnwrap(ClaudeChats.scan([a, b]).first)
        var source = try XCTUnwrap(chat.copies.first { $0.spaceID == b.spaceID })
        source.approvals.trusted.toggle()
        XCTAssertEqual(chat.chosenTitle(source: source)?.title, "B name")
    }

    func testNewerDestinationTitleConvergesAfterMessages() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "more")], lastActivity: 200,
                            title: "A name", extra: ["titleSource": "user", "titleSetAtMs": 10])
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100,
                            title: "B name", extra: ["titleSource": "tool", "titleSetAtMs": 20])
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).transferred, 1)
        XCTAssertEqual(try record(b)["title"] as? String, "B name")
        XCTAssertEqual(ClaudeChats.syncAll(to: a, spaces: spaces, backups: backups).transferred, 1)
        XCTAssertEqual(try record(a)["title"] as? String, "B name")
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).transferred, 0)
        XCTAssertEqual(ClaudeChats.syncAll(to: a, spaces: spaces, backups: backups).transferred, 0)
    }

    func testUntimedTitlesPreferMostRecentSourceAndSettle() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "more")], lastActivity: 200,
                            title: "Recent", extra: ["titleSource": "user"])
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100,
                            title: "Older", extra: ["titleSource": "user"])
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).transferred, 1)
        XCTAssertEqual(try record(b)["title"] as? String, "Recent")
        _ = ClaudeChats.syncAll(to: a, spaces: spaces, backups: backups)
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups).transferred, 0)
        XCTAssertEqual(ClaudeChats.syncAll(to: a, spaces: spaces, backups: backups).transferred, 0)
    }

    func testEffortPairComesFromOneRecord() throws {
        for ownEffort in [true, false] {
            let a = space("A-\(ownEffort)"), b = space("B-\(ownEffort)")
            try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "more")], lastActivity: 200,
                                extra: ["effort": "high", "effortInherited": true])
            try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100,
                                extra: ownEffort ? ["effort": "low"] : ["effortInherited": false])
            try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
            XCTAssertEqual(try record(b)["effort"] as? String, ownEffort ? "low" : "high")
            if ownEffort { XCTAssertNil(try record(b)["effortInherited"]) }
            else { XCTAssertEqual(try record(b)["effortInherited"] as? Bool, true) }
        }
    }

    func testRemoteControlMarksAndAsides() throws {
        for enabled in [true, false] {
            let a = space("A-\(enabled)"), b = space("B-\(enabled)")
            try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 200,
                                extra: ["remoteControlUserEnabled": enabled, "rosyPuzzleId": UUID().uuidString])
            _ = try namespace(b)
            try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
            XCTAssertEqual(try record(b)["remoteControlUserEnabled"] as? Bool, enabled ? nil : false)
            XCTAssertEqual(try record(b)["earlierToolsMarkRequired"] as? Bool, true)
        }
        let a = space("A-asides"), b = space("B-asides")
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "more")], lastActivity: 200,
                            extra: ["asides": [["messageUuid": "id", "text": "source"]]])
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100,
                            extra: ["asides": [["messageUuid": "id", "text": "own"]]])
        try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
        let asides = try XCTUnwrap(record(b)["asides"] as? [[String: String]])
        XCTAssertEqual(asides.count, 1)
        XCTAssertEqual(asides.first?["text"], "source")
    }

    func testDifferentFolderUsesSourceFactsAndDropsWorktree() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi"), line("user", "more")], lastActivity: 200,
                            extra: ["branch": "source", "folderPlace": "source"])
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100,
                            extra: ["branch": "own", "folderPlace": "own", "worktreePath": "/other/tree"])
        try editRecord(b) { $0["cwd"] = "/other"; $0["originCwd"] = cwd }
        try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
        XCTAssertEqual(try record(b)["branch"] as? String, "source")
        XCTAssertEqual(try record(b)["folderPlace"] as? String, "source")
        XCTAssertNil(try record(b)["worktreePath"])
    }

    func testMissingSourceCreatedAtKeepsBasicValue() throws {
        let a = space("A"), b = space("B")
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 200)
        try editRecord(a) { $0.removeValue(forKey: "createdAt") }
        _ = try namespace(b)
        try ClaudeChats.apply(transfer(to: b, spaces: [a, b]), backups: backups)
        XCTAssertEqual(try record(b)["createdAt"] as? Double, 0)
    }
}
