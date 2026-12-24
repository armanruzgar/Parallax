import XCTest
@testable import Parallax

/// The check before opening a space: what counts as something to bring in, and what the user is told about it.
final class PendingTests: ChatFixture {
    /// Runs carry-overs into every space until nothing is left to do.
    private func settle(_ spaces: [ClaudeChats.SpaceFolders], _ cache: inout ChatSyncCache) throws {
        for _ in 0..<2 { for target in spaces { _ = ClaudeChats.syncAll(to: target, spaces: spaces, backups: backups, cache: &cache) } }
        for target in spaces { XCTAssertEqual(try pending(target, spaces, &cache, confirming: false), .init()) }
    }

    func testChatsCarriedFromHereAreNotChanges() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        var cache = ChatSyncCache()
        for i in 0..<5 {
            try writeNativeChat(in: a, lines: [line("user", "\(i)")], lastActivity: Double(100 + i), chatID: "local_\(i)", cliSessionID: "cli\(i)")
        }
        _ = try namespace(b)
        try settle(spaces, &cache)
        for i in 0..<5 {
            try append("more", to: native(a, cli: "cli\(i)"))
            try editRecord(a, id: "local_\(i)") { $0["lastActivityAt"] = 1_000 + i }
        }
        try writeNativeChat(in: a, lines: [line("user", "new")], lastActivity: 2_000, chatID: "local_new", cliSessionID: "new")
        XCTAssertEqual(try pending(b, spaces, &cache), .init(chats: 6))
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups, cache: &cache).transferred, 6)
        // B's copies are new files, but they came from A.
        XCTAssertEqual(try pending(a, spaces, &cache, confirming: false), .init())
        XCTAssertEqual(ClaudeChats.syncAll(to: a, spaces: spaces, backups: backups, cache: &cache).transferred, 0)
    }

    func testAChatStillInUseThereIsNotAChangeForItsOwnSpace() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100)
        _ = try namespace(b)
        var cache = ChatSyncCache()
        try settle(spaces, &cache)
        try append("more", to: native(a))
        let result = ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups, cache: &cache, observe: { _ in
            try! self.append("later", to: self.native(a))
        })
        XCTAssertEqual(result.transferred, 1)
        XCTAssertEqual(try pending(a, spaces, &cache, confirming: false), .init())
        XCTAssertEqual(try pending(b, spaces, &cache, confirming: false).chats, 1)
    }

    func testASpaceThatHasNotSeenTheMessagesStillGetsThem() throws {
        let a = space("A"), b = space("B"), c = space("C"), spaces = [a, b, c]
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100)
        _ = try namespace(b); _ = try namespace(c)
        var cache = ChatSyncCache()
        try settle(spaces, &cache)
        try append("more", to: native(a))
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups, cache: &cache).transferred, 1)
        XCTAssertEqual(try pending(c, spaces, &cache, confirming: false).chats, 1)
        XCTAssertEqual(ClaudeChats.syncAll(to: c, spaces: spaces, backups: backups, cache: &cache).transferred, 1)
        XCTAssertEqual(try pending(a, spaces, &cache, confirming: false), .init())
        XCTAssertEqual(try pending(b, spaces, &cache, confirming: false), .init())
    }

    func testChatsOfAReplacedAccountStillComeToTheNewOne() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100)
        _ = try namespace(a, account: "new"); _ = try namespace(b)
        try Data(#"{"lastKnownAccountUuid":"new"}"#.utf8).write(to: a.sessions.deletingLastPathComponent().appendingPathComponent("config.json"))
        var cache = ChatSyncCache()
        XCTAssertEqual(ClaudeChats.syncAll(to: b, spaces: spaces, backups: backups, cache: &cache).transferred, 1)
        XCTAssertEqual(try pending(a, spaces, &cache, confirming: false).chats, 1)
        XCTAssertEqual(ClaudeChats.syncAll(to: a, spaces: spaces, backups: backups, cache: &cache).transferred, 1)
    }

    func testLookingAtAChatElsewhereIsNotAChange() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        var cache = ChatSyncCache()
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100)
        _ = try namespace(b)
        try settle(spaces, &cache)
        for (key, value) in [("lastFocusedAt", 9_999 as Any), ("isStarred", true)] {
            try editRecord(b) { $0[key] = value }
            XCTAssertEqual(try pending(a, spaces, &cache), .init(), key)
        }
        try editRecord(b) { $0["title"] = "Better name"; $0["titleSource"] = "user"; $0["titleSetAtMs"] = 5_000 }
        XCTAssertEqual(try pending(a, spaces, &cache), .init(chats: 1), "A new name is worth carrying")
    }

    func testStoringIdenticalFilesOnceIsNotAChange() async throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        var cache = ChatSyncCache()
        let lines = (0..<900).map { line("user", "message \($0) " + String(repeating: "x", count: 400)) }
        for space in spaces {
            try writeNativeChat(in: space, lines: lines, lastActivity: 100)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86_400)], ofItemAtPath: native(space).path)
        }
        try settle(spaces, &cache)
        let freed = await Housekeeping.shareIdenticalFiles(userData: spaces.map { $0.sessions.deletingLastPathComponent() },
                                                           configs: spaces.map(\.config), now: Date(), isClosed: { _ in true })
        XCTAssertGreaterThan(freed, 0)
        for target in spaces { XCTAssertEqual(try pending(target, spaces, &cache, confirming: false), .init()) }
    }

    func testOnlyAnswersAboutUnchangedFilesAreRemembered() throws {
        for broken in [false, true] {
            let a = space("A-\(broken)"), b = space("B-\(broken)"), spaces = [a, b], key = ChatSyncCache.key(b.spaceID, chatID)
            try writeNativeChat(in: a, lines: broken ? ["{broken"] : [line("user", "hi")], lastActivity: 100)
            if broken { _ = try namespace(b) } else { try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100) }
            var cache = ChatSyncCache()
            let source = native(a)
            let result = try ClaudeChats.pending(to: b, spaces: spaces, cache: &cache, confirming: true, read: { url in
                let data = try Data(contentsOf: url)
                if url.lastPathComponent == source.lastPathComponent { try? (data + Data("\n".utf8)).write(to: source) }
                return data
            })
            XCTAssertNil(cache.stamps[key]); XCTAssertNil(cache.failed[key])
            // A chat that can't be read while Claude writes it may be fine a moment later.
            XCTAssertEqual(result, .init(chats: broken ? 1 : 0))
        }
    }

    func testManyChangedChatsAreCountedWithoutReadingThem() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        _ = try namespace(b)
        for i in 0..<40 { try writeNativeChat(in: a, lines: [line("user", "\(i)")], lastActivity: 100, chatID: "local_\(i)", cliSessionID: "cli\(i)") }
        XCTAssertEqual(try pending(b, spaces), .init(chats: 40))
        try writeNativeChat(in: a, lines: [line("user", "one more")], lastActivity: 100, chatID: "local_more", cliSessionID: "more")
        var cache = ChatSyncCache()
        let result = try ClaudeChats.pending(to: b, spaces: spaces, cache: &cache, confirming: true, read: { _ in XCTFail("Must not read"); return Data() })
        XCTAssertEqual(result, .init(chats: 41, confirmed: false))
        XCTAssertTrue(cache.stamps.isEmpty)
    }

    func testRemovedAndClearedChatsAreSettled() throws {
        let a = space("A"), b = space("B"), spaces = [a, b]
        try writeNativeChat(in: a, lines: [line("user", "hi")], lastActivity: 100)
        try Data("50".utf8).write(to: namespace(b).appendingPathComponent("deleted_" + chatID.dropFirst(6)))
        var cache = ChatSyncCache()
        XCTAssertEqual(try pending(b, spaces, &cache, confirming: false).chats, 1)
        XCTAssertEqual(try pending(b, spaces, &cache), .init())
        XCTAssertEqual(try pending(b, spaces, &cache, confirming: false), .init())
    }

    func testDeletedAndArchivedChatsAreAnnounced() throws {
        let a = space("A"), b = space("B")
        for id in ["one", "two"] {
            for space in [a, b] { try writeNativeChat(in: space, lines: [line("user", id)], lastActivity: 100_000, chatID: "local_" + id, cliSessionID: id) }
        }
        try FileManager.default.removeItem(at: recordURL(a, id: "local_one"))
        try Data("200000".utf8).write(to: namespace(a).appendingPathComponent("deleted_one"))
        try editRecord(a, id: "local_two") { $0["isArchived"] = true; $0["archiveSetAtMs"] = 200_000 }
        let result = ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups)
        XCTAssertEqual(result.summary, "Deleted 1 chat and archived 1 chat to match your other spaces. Deleted chats stay under Backups on the Chats page for 14 days.")
        XCTAssertEqual(result.overview, "1 chat deleted, 1 archived")
        XCTAssertNil(ClaudeChats.syncAll(to: b, spaces: [a, b], backups: backups).summary)
    }

    func testCarryOverTexts() {
        var result = ClaudeChats.SyncResult()
        XCTAssertEqual(result.overview, "nothing to carry over")
        result.transferred = 3
        XCTAssertEqual(result.overview, "3 chats carried over"); XCTAssertNil(result.summary)
        result.grouped = 1
        XCTAssertEqual(result.overview, "3 chats carried over, 1 added to a group"); XCTAssertNil(result.summary)
        result.archived = 2
        XCTAssertEqual(result.summary, "Carried over 3 chats. Archived 2 chats to match your other spaces.")
        result.deleted = 1; result.grouped = 2; result.issues = ["Old chat: problem."]
        XCTAssertEqual(result.overview, "3 chats carried over, 1 deleted, 2 archived, 2 added to groups, 1 issue")
        XCTAssertEqual(result.summary, "Carried over 3 chats. Deleted 1 chat and archived 2 chats to match your other spaces. Deleted chats stay under Backups on the Chats page for 14 days.\n\nOld chat: problem.")
        XCTAssertEqual(ClaudeChats.SyncResult(issues: ["Old chat: problem."]).summary, "Old chat: problem.")
        XCTAssertEqual(ClaudeChats.SyncResult(issues: ["one", "two"]).overview, "2 issues")
    }

    func testPromptSaysWhatIsKnown() {
        let space = Space(name: "Work", folder: root.path)
        var prompt = PendingClaudeOpen(space: space, quitting: ["Work"], pids: [], pending: 1)
        XCTAssertTrue(prompt.message.hasPrefix("1 chat changed in your other spaces. Claude will be closed in Work "), prompt.message)
        prompt.pending = 312; prompt.confirmed = false
        XCTAssertTrue(prompt.message.hasPrefix("312 chats may have changed in your other spaces."), prompt.message)
        prompt.firstSignIn = true; prompt.quitting = ["Home", "Old"]
        XCTAssertTrue(prompt.message.hasPrefix("Work isn't signed in."), prompt.message)
        XCTAssertTrue(prompt.message.contains("close in Home, Old first. Chats that changed"), prompt.message)
        prompt.targetRunning = true
        XCTAssertFalse(prompt.message.contains("carried over"), prompt.message)
    }

    func testEveryUpToDateSpaceHasTheLatestMessages() throws {
        let a = space("A"), b = space("B"), c = space("C")
        try writeNativeChat(in: b, lines: [line("user", "hi")], lastActivity: 100)
        try writeNativeChat(in: c, lines: [line("user", "older")], lastActivity: 50)
        _ = try namespace(a)
        XCTAssertEqual(ClaudeChats.scan([a, b, c]).first?.latestSpaces, [b.spaceID])
        _ = ClaudeChats.syncAll(to: a, spaces: [a, b], backups: backups)
        XCTAssertEqual(ClaudeChats.scan([a, b, c]).first?.latestSpaces, [a.spaceID, b.spaceID])
    }
}
