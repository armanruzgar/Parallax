import XCTest
@testable import Parallax

private final class SignInGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ProviderStatus, Error>?
    private var cancelled = false
    func install(_ continuation: CheckedContinuation<ProviderStatus, Error>) {
        lock.lock()
        if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()) }
        else { self.continuation = continuation; lock.unlock() }
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: CancellationError())
    }
}

final class UsageFollowupTests: ChatFixture {
    @MainActor
    private func model() -> AppModel {
        AppModel(support: root, defaults: MemoryDefaults(), startServices: false, hooks: testHooks())
    }

    @MainActor
    func testTwoConsecutiveSignOutAnswersForEveryProviderAndSuccessResetsStrikes() async {
        let model = model()
        for provider in Provider.allCases {
            let account = UsageAccount(provider: provider, label: "Test", signedIn: true)
            model.accounts = [account]
            model.readStatus = { _ in throw ProviderError.signedOut }
            await model.refresh(account.id)
            XCTAssertTrue(model.accounts[0].signedIn)
            XCTAssertEqual(model.accounts[0].lastError, ProviderError.signedOut.localizedDescription)
            await model.refresh(account.id)
            XCTAssertFalse(model.accounts[0].signedIn)
            model.readStatus = { _ in ProviderStatus(email: "test@example.com", windows: []) }
            await model.refresh(account.id)
            XCTAssertTrue(model.accounts[0].signedIn)
            model.readStatus = { _ in throw ProviderError.signedOut }
            await model.refresh(account.id)
            XCTAssertTrue(model.accounts[0].signedIn)
            model.readStatus = { _ in ProviderStatus(windows: []) }
            await model.refresh(account.id)
            model.readStatus = { _ in throw ProviderError.signedOut }
            await model.refresh(account.id)
            XCTAssertTrue(model.accounts[0].signedIn)
        }
        XCTAssertFalse(ProviderError.signedOut.localizedDescription.contains("Claude"))
        XCTAssertFalse(ProviderError.signedOut.localizedDescription.contains("week"))
    }

    @MainActor
    func testCancelledSignInLeavesAccountUnchangedAndRemovalCancels() async {
        setenv("PARALLAX_SUPPORT_DIR", root.path, 1)
        defer { unsetenv("PARALLAX_SUPPORT_DIR") }
        for remove in [false, true] {
            let model = model()
            let account = UsageAccount(provider: .codex, label: "Test", email: "old@example.com", signedIn: true)
            model.accounts = [account]
            let gate = SignInGate()
            var work: Task<Void, Never>?
            await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
                model.signInStatus = { _ in
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            gate.install(continuation)
                            started.resume()
                        }
                    } onCancel: { gate.cancel() }
                }
                work = Task { await model.signIn(account.id) }
            }
            XCTAssertTrue(model.signingIn.contains(account.id))
            if remove { await model.removeAccount(account.id) } else { model.cancelSignIn(account.id) }
            await work?.value
            XCTAssertTrue(model.signingIn.isEmpty)
            XCTAssertTrue(model.busyAccounts.isEmpty)
            XCTAssertEqual(model.accounts, remove ? [] : [account])
        }
    }

    @MainActor
    func testSignInSuccessAndVisiblePageCadence() async {
        let model = model()
        let now = Date(timeIntervalSince1970: 1_000_000)
        model.now = { now }
        let account = UsageAccount(provider: .claude, label: "Test", lastRefreshed: now.addingTimeInterval(-300), signedIn: true)
        model.accounts = [account]
        var calls = 0
        model.readStatus = { _ in calls += 1; return ProviderStatus(windows: []) }
        await model.refreshAllAccounts(onlyIfStale: true)
        XCTAssertEqual(calls, 0)
        model.usagePageVisible = true
        await model.refreshAllAccounts(onlyIfStale: true)
        XCTAssertEqual(calls, 1)
        model.signInStatus = { _ in ProviderStatus(email: "new@example.com", plan: "Pro", windows: []) }
        await model.signIn(account.id)
        XCTAssertEqual(model.accounts[0].email, "new@example.com")
        XCTAssertTrue(model.accounts[0].signedIn)
        XCTAssertTrue(model.busyAccounts.isEmpty)
    }

    func testSmallNpmPlaceholderIsSkippedButShebangIsAccepted() throws {
        let good = root.appendingPathComponent("good/claude"), stub = root.appendingPathComponent("bad/claude")
        for file in [good, stub] { try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: good)
        try Data(repeating: 65, count: 100).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700, .modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: good.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700, .modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: stub.path)
        XCTAssertEqual(ProviderCLI.locate("claude", home: root.path, directories: [stub.deletingLastPathComponent().path, good.deletingLastPathComponent().path]), good)
    }

    func testClaudeConfigPathIsPassedExactlyToEveryRead() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "53B0FDE6-3B80-4374-A9A2-E224AF08EC20"))
        let relativePath = "AccountSessions/53b0fde6-3b80-4374-a9a2-e224af08ec20/ClaudeConfig"
        XCTAssertEqual(UsageAccount(id: id, provider: .claude, label: "Test").homeFolder.path, Paths.support.path + "/" + relativePath)
        let home = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"subscriptionCreatedAt":"2999-03-05T14:22:10Z"}}"#.utf8).write(to: home.appendingPathComponent(".claude.json"))
        let expected = home.path
        let status = try await ClaudeProvider.status(configFolder: home, run: { _, arguments, environment, _ in
            XCTAssertEqual(environment["CLAUDE_CONFIG_DIR"], expected)
            let json = arguments.first == "auth" ? #"{"loggedIn":true}"# : #"{"result":"Current session: 4% used"}"#
            return CLIResult(status: 0, stdout: Data(json.utf8), stderr: Data())
        }, readResets: { _ in nil }, confirmDelay: .zero)
        XCTAssertEqual(status.renewsAt, ISO8601DateFormatter().date(from: "2999-03-05T14:22:10Z"))
        XCTAssertTrue(status.renewalEstimated)
    }

    func testMonthlyRenewalKeepsOriginalDayAndIsStrictlyAfterNow() throws {
        let iso = ISO8601DateFormatter()
        for (start, now, expected) in [
            ("2025-01-31T14:00:00Z", "2025-02-01T00:00:00Z", "2025-02-28T14:00:00Z"),
            ("2025-01-31T14:00:00Z", "2025-02-28T14:00:00Z", "2025-03-31T14:00:00Z"),
            ("2025-01-31T14:00:00Z", "2025-03-01T00:00:00Z", "2025-03-31T14:00:00Z"),
            ("2024-01-31T14:00:00Z", "2024-02-01T00:00:00Z", "2024-02-29T14:00:00Z"),
            ("2024-02-29T14:00:00Z", "2025-02-28T14:00:00Z", "2025-03-29T14:00:00Z"),
            ("2025-12-05T14:00:00Z", "2025-12-31T00:00:00Z", "2026-01-05T14:00:00Z"),
            ("2026-11-05T14:00:00Z", "2026-10-23T00:00:00Z", "2026-11-05T14:00:00Z"),
            ("2026-11-05T14:00:00Z", "2026-11-05T14:00:00Z", "2026-12-05T14:00:00Z"),
        ] {
            let date = RenewalDate.nextMonthlyAnniversary(from: try XCTUnwrap(iso.date(from: start)), now: try XCTUnwrap(iso.date(from: now)))
            XCTAssertEqual(date, iso.date(from: expected), "\(start), \(now)")
        }
    }

    func testClaudeRenewalReadsProfileAndIgnoresMissingOrBadDates() throws {
        let iso = ISO8601DateFormatter()
        let now = try XCTUnwrap(iso.date(from: "2026-10-23T00:00:00Z"))
        let file = root.appendingPathComponent(".claude.json")
        XCTAssertNil(ClaudeProvider.renewal(configFolder: root, now: now))
        for json in [#"{}"#, #"{"oauthAccount":{}}"#, #"{"oauthAccount":{"subscriptionCreatedAt":"bad date"}}"#, "not JSON"] {
            try Data(json.utf8).write(to: file)
            XCTAssertNil(ClaudeProvider.renewal(configFolder: root, now: now))
        }
        for fraction in ["", ".123456"] {
            let json = #"{"oauthAccount":{"subscriptionCreatedAt":"2025-03-05T14:22:10\#(fraction)Z"}}"#
            try Data(json.utf8).write(to: file)
            let renewal = try XCTUnwrap(ClaudeProvider.renewal(configFolder: root, now: now))
            let expected = try XCTUnwrap(iso.date(from: "2026-11-05T14:22:10Z")).addingTimeInterval(fraction.isEmpty ? 0 : 0.123456)
            XCTAssertEqual(renewal.date.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001)
            XCTAssertTrue(renewal.estimated)
        }
    }

    func testCodexRenewalReadsOnlySubscriptionClaimAndEstimatesExpiredPeriods() throws {
        let iso = ISO8601DateFormatter()
        let now = try XCTUnwrap(iso.date(from: "2026-10-23T00:00:00Z"))
        let future = try XCTUnwrap(iso.date(from: "2026-11-05T14:22:10Z"))
        let file = root.appendingPathComponent("auth.json")
        func writeAuth(_ auth: [String: Any]) throws {
            let claims: [String: Any] = ["https://api.openai.com/auth": auth, "exp": 1]
            let payload = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            let object = ["tokens": ["id_token": "eyJhbGciOiJub25lIn0.\(payload).signature"]]
            try JSONSerialization.data(withJSONObject: object).write(to: file)
        }
        XCTAssertNil(CodexProvider.renewal(codexHome: root, now: now))
        for value: Any in ["2026-11-05T14:22:10Z", "2026-11-05T14:22:10.123456Z", future.timeIntervalSince1970] {
            try writeAuth(["chatgpt_subscription_active_until": value])
            let renewal = try XCTUnwrap(CodexProvider.renewal(codexHome: root, now: now))
            let fractional = (value as? String)?.contains(".123456") == true
            XCTAssertEqual(renewal.date.timeIntervalSince1970, future.timeIntervalSince1970 + (fractional ? 0.123456 : 0), accuracy: 0.001)
            XCTAssertFalse(renewal.estimated)
        }
        let past = try XCTUnwrap(iso.date(from: "2026-08-31T14:22:10Z"))
        for value: Any in ["2026-08-31T14:22:10Z", past.timeIntervalSince1970] {
            try writeAuth(["chatgpt_subscription_active_until": value])
            let renewal = try XCTUnwrap(CodexProvider.renewal(codexHome: root, now: now))
            XCTAssertEqual(renewal.date, iso.date(from: "2026-10-31T14:22:10Z"))
            XCTAssertTrue(renewal.estimated)
        }
        for auth: [String: Any] in [[:], ["chatgpt_subscription_active_until": "bad date"], ["chatgpt_subscription_active_until": true]] {
            try writeAuth(auth)
            XCTAssertNil(CodexProvider.renewal(codexHome: root, now: now))
        }
        for json in [#"{}"#, #"{"tokens":{"id_token":"bad"}}"#, #"{"tokens":{"id_token":"header.%%%.signature"}}"#, "not JSON"] {
            try Data(json.utf8).write(to: file)
            XCTAssertNil(CodexProvider.renewal(codexHome: root, now: now))
        }
    }

    @MainActor
    func testRenewalSurvivesMissingStatusAndOldStateDecodes() async throws {
        let model = model()
        let account = UsageAccount(provider: .codex, label: "Test", signedIn: true)
        let decoded = try JSONDecoder().decode(UsageAccount.self, from: JSONEncoder().encode(account))
        XCTAssertNil(decoded.renewsAt)
        XCTAssertNil(decoded.renewalEstimated)
        model.accounts = [account]
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        for estimated in [true, false] {
            model.readStatus = { _ in ProviderStatus(windows: [], usageError: "Usage unavailable", renewsAt: date, renewalEstimated: estimated) }
            await model.refresh(account.id)
            XCTAssertEqual(model.accounts[0].renewsAt, date)
            XCTAssertEqual(model.accounts[0].renewalEstimated, estimated)
            model.readStatus = { _ in ProviderStatus(windows: []) }
            await model.refresh(account.id)
            XCTAssertEqual(model.accounts[0].renewsAt, date)
            XCTAssertEqual(model.accounts[0].renewalEstimated, estimated)
        }
    }

    func testStoredRenewalIsEstimatedWhenStaleAndHiddenWhenSignedOut() throws {
        let iso = ISO8601DateFormatter()
        let date = try XCTUnwrap(iso.date(from: "2026-08-31T14:22:10Z"))
        var account = UsageAccount(provider: .codex, label: "Test", signedIn: true)
        XCTAssertNil(account.renewal(at: date))
        account.renewsAt = date
        account.renewalEstimated = false
        XCTAssertEqual(account.renewal(at: date.addingTimeInterval(-1))?.date, date)
        XCTAssertEqual(account.renewal(at: date.addingTimeInterval(-1))?.estimated, false)
        XCTAssertEqual(account.renewal(at: date)?.date, iso.date(from: "2026-09-30T14:22:10Z"))
        XCTAssertEqual(account.renewal(at: date)?.estimated, true)
        let now = try XCTUnwrap(iso.date(from: "2026-10-23T00:00:00Z"))
        XCTAssertEqual(account.renewal(at: now)?.date, iso.date(from: "2026-10-31T14:22:10Z"))
        XCTAssertEqual(account.renewsAt, date)
        account.signedIn = false
        XCTAssertNil(account.renewal(at: now))
    }

    func testCodexDrainMessagesHandlesSplitBatchedAndOversizedLines() {
        var buffer = Data(#"{"id":1"#.utf8)
        XCTAssertTrue(CodexSession.drainMessages(&buffer).isEmpty)
        buffer.append(Data("}\n{\"id\":2}\nbad\n{\"id\":3".utf8))
        XCTAssertEqual(CodexSession.drainMessages(&buffer).compactMap { $0["id"] as? Int }, [1, 2])
        buffer.append(Data("}\n".utf8))
        XCTAssertEqual(CodexSession.drainMessages(&buffer).compactMap { $0["id"] as? Int }, [3])
        buffer = Data(repeating: 65, count: 4_000_001) + Data("\n{\"id\":4}\n".utf8)
        XCTAssertEqual(CodexSession.drainMessages(&buffer).compactMap { $0["id"] as? Int }, [4])
        buffer = Data(repeating: 65, count: 8_000_001)
        XCTAssertTrue(CodexSession.drainMessages(&buffer).isEmpty)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testCodexStatusMappingAndDurationTitles() throws {
        XCTAssertThrowsError(try CodexProvider.status(accountReply: ["result": [:]], limitsReply: [:])) {
            guard case ProviderError.failed = $0 else { return XCTFail("Expected failed") }
        }
        XCTAssertThrowsError(try CodexProvider.status(accountReply: ["result": ["account": NSNull()]], limitsReply: [:])) {
            XCTAssertEqual($0 as? ProviderError, .signedOut)
        }
        let account: [String: Any] = ["result": ["account": ["email": "a@example.com"]]]
        XCTAssertEqual(try CodexProvider.status(accountReply: account, limitsReply: [:]).usageError, "Codex didn't report usage limits.")
        XCTAssertEqual(try CodexProvider.status(accountReply: account, limitsReply: ["error": ["message": "Specific failure"]]).usageError, "Specific failure")
        func titles(_ minutes: [Int]) -> [String] {
            var limits: [String: Any] = [:]
            for (index, value) in minutes.enumerated() { limits[index == 0 ? "primary" : "secondary"] = ["windowDurationMins": value, "usedPercent": 12] }
            return CodexProvider.windows(fromRateLimits: ["rateLimits": limits]).map(\.title)
        }
        XCTAssertEqual(titles([300, 10080]), ["Session", "Week"])
        XCTAssertEqual(titles([43200]), ["30-day"])
        XCTAssertEqual(titles([10080]), ["Week"])
        XCTAssertEqual(titles([300, 1440]), ["5-hour", "1-day"])
        XCTAssertEqual(Set(titles([300, 300])).count, 2)
    }

    func testResetAcrossYearBoundaryAndExpiredBadgeDisplay() throws {
        let iso = ISO8601DateFormatter()
        let december = try XCTUnwrap(iso.date(from: "2026-12-28T00:00:00Z"))
        XCTAssertEqual(ClaudeProvider.parseReset("Jan 2, 2027 at 1pm", now: december), iso.date(from: "2027-01-02T13:00:00Z"))
        let newYearsEve = try XCTUnwrap(iso.date(from: "2026-12-31T20:00:00Z"))
        XCTAssertEqual(ClaudeProvider.parseReset("4:36pm", now: newYearsEve), iso.date(from: "2027-01-01T16:36:00Z"))
        XCTAssertEqual(ClaudeProvider.parseReset("9pm", now: newYearsEve), iso.date(from: "2026-12-31T21:00:00Z"))
        let window = UsageWindow(title: "Session", percent: 98, resetsAt: december)
        XCTAssertEqual(window.percent(at: december), 0)
        XCTAssertEqual(window.percent(at: december.addingTimeInterval(-1)), 98)
        var account = UsageAccount(provider: .claude, label: "Test", windows: [window])
        XCTAssertEqual(account.badgeState(at: december), .hidden)
        account.signedIn = true
        XCTAssertEqual(account.badgeState(at: december), .stale)
        account.lastRefreshed = december.addingTimeInterval(-1801)
        XCTAssertEqual(account.badgeState(at: december), .stale)
        account.lastRefreshed = december
        XCTAssertEqual(account.badgeState(at: december), .live)
        XCTAssertEqual(account.headline(at: december)?.percent, 0)
        XCTAssertEqual(account.windows[0].percent, 98)
    }
}
