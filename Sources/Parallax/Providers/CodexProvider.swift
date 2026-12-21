import Foundation

/// Reads Codex usage through `codex app-server`, which speaks newline-delimited JSON.
enum CodexProvider {
    static func signIn(codexHome: URL) async throws -> ProviderStatus {
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let session = try CodexSession(codexHome: codexHome)
        defer { session.close() }
        session.send(["method": "account/login/start", "id": 4,
                      "params": ["type": "chatgpt", "useHostedLoginSuccessPage": false]])
        let reply = try await session.response(id: 4, timeout: 15)
        guard let result = reply["result"] as? [String: Any],
              let loginID = result["loginId"] as? String,
              let authURL = result["authUrl"] as? String
        else { throw ProviderError.failed("Codex didn't start sign-in.") }
        let opened = await ProviderCLI.openSignInPage(authURL, allowedHosts: ["openai.com", "chatgpt.com"])
        guard opened else { throw ProviderError.failed("Codex returned an unexpected sign-in page.") }
        let completed: [String: Any]
        do {
            completed = try await session.loginCompletion(loginID: loginID, timeout: 300)
        } catch {
            session.send(["method": "account/login/cancel", "id": 5, "params": ["loginId": loginID]])
            throw error
        }
        guard (completed["success"] as? Bool) == true else { throw ProviderError.failed("Codex sign-in didn't finish.") }
        do { return try await readStatus(session, codexHome: codexHome) }
        catch is CancellationError { throw CancellationError() }
        catch { return ProviderStatus(email: nil, plan: nil, windows: [], usageError: error.localizedDescription) }
    }

    static func status(codexHome: URL) async throws -> ProviderStatus {
        let session = try CodexSession(codexHome: codexHome)
        defer { session.close() }
        return try await readStatus(session, codexHome: codexHome)
    }

    private static func readStatus(_ session: CodexSession, codexHome: URL) async throws -> ProviderStatus {
        session.send(["method": "account/read", "id": 1, "params": ["refreshToken": false]])
        session.send(["method": "account/rateLimits/read", "id": 2])
        let accountReply = try await session.response(id: 1, timeout: 120)
        _ = try status(accountReply: accountReply, limitsReply: [:])
        var limitsReply: [String: Any]
        do { limitsReply = try await session.response(id: 2, timeout: 120) }
        catch is CancellationError { throw CancellationError() }
        catch { limitsReply = ["error": ["message": error.localizedDescription]] }
        var status = try status(accountReply: accountReply, limitsReply: limitsReply)
        if let renewal = renewal(codexHome: codexHome, now: Date()) {
            status.renewsAt = renewal.date
            status.renewalEstimated = renewal.estimated
        }
        return status
    }

    static func renewal(codexHome: URL, now: Date) -> (date: Date, estimated: Bool)? {
        guard let data = try? Data(contentsOf: codexHome.appendingPathComponent("auth.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = object["tokens"] as? [String: Any],
              let token = tokens["id_token"] as? String
        else { return nil }
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3 else { return nil }
        var payload = segments[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let decoded = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any],
              let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        else { return nil }
        let value = auth["chatgpt_subscription_active_until"]
        let date: Date?
        if let text = value as? String {
            date = RenewalDate.parse(text)
        } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
            date = Date(timeIntervalSince1970: number.doubleValue)
        } else { return nil }
        guard let date else { return nil }
        if date > now { return (date, false) }
        guard let next = RenewalDate.nextMonthlyAnniversary(from: date, now: now) else { return nil }
        return (next, true)
    }

    static func status(accountReply: [String: Any], limitsReply: [String: Any], now: Date = Date()) throws -> ProviderStatus {
        guard let result = accountReply["result"] as? [String: Any], result.keys.contains("account") else {
            throw ProviderError.failed("Codex's account couldn't be read.")
        }
        guard let account = result["account"] as? [String: Any] else { throw ProviderError.signedOut }
        var status = ProviderStatus(email: account["email"] as? String,
                                    plan: (account["planType"] as? String)?.capitalized,
                                    windows: windows(fromRateLimits: limitsReply["result"] as? [String: Any] ?? [:]))
        if limitsReply["error"] == nil || limitsReply["error"] is NSNull {
            status.resets = resets(fromRateLimits: limitsReply["result"] as? [String: Any] ?? [:], now: now)
        }
        status.usageError = (limitsReply["error"] as? [String: Any])?["message"] as? String
        if status.windows.isEmpty && status.usageError == nil { status.usageError = "Codex didn't report usage limits." }
        return status
    }

    static func resets(fromRateLimits result: [String: Any], now: Date) -> [LimitReset]? {
        guard let reset = result["rateLimitResetCredits"] as? [String: Any],
              let number = reset["availableCount"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        let count = number.doubleValue
        guard count > 0 else { return [] }
        let expiry = (reset["credits"] as? [[String: Any]] ?? []).compactMap { credit -> Date? in
            guard credit["status"] as? String == "available",
                  let expiry = credit["expiresAt"] as? NSNumber,
                  CFGetTypeID(expiry) != CFBooleanGetTypeID(),
                  expiry.doubleValue > now.timeIntervalSince1970,
                  expiry.doubleValue < 32_503_680_000 else { return nil }
            return Date(timeIntervalSince1970: expiry.doubleValue)
        }.min()
        return [LimitReset(kind: "usage limit reset", count: Int(number.stringValue) ?? (count >= Double(Int.max) ? Int.max : Int(count)), expiresAt: expiry)]
    }

    /// Maps `primary`/`secondary` rate-limit windows, shortest first.
    static func windows(fromRateLimits result: [String: Any]) -> [UsageWindow] {
        let byID = result["rateLimitsByLimitId"] as? [String: Any]
        guard let bucket = (byID?["codex"] as? [String: Any]) ?? (result["rateLimits"] as? [String: Any]) else { return [] }
        var entries: [(minutes: Int?, percent: Int, resetsAt: Date?)] = []
        for key in ["primary", "secondary"] {
            guard let window = bucket[key] as? [String: Any],
                  let used = (window["usedPercent"] as? NSNumber)?.doubleValue, used.isFinite, used >= 0
            else { continue }
            let minutes = (window["windowDurationMins"] as? NSNumber)?.intValue
            let reset = (window["resetsAt"] as? NSNumber)?.doubleValue
            let resetsAt = reset.flatMap { $0 > 0 && $0 < 32_503_680_000 ? Date(timeIntervalSince1970: $0) : nil }
            entries.append((minutes, usagePercent(used), resetsAt))
        }
        if entries.count == 2, let first = entries[0].minutes, let second = entries[1].minutes, first > second {
            entries.swapAt(0, 1)
        }
        var titles = entries.enumerated().map { index, entry in
            guard let minutes = entry.minutes else { return index == 0 ? "Session" : "Week" }
            return minutes <= 1440 ? "Session" : minutes <= 10080 ? "Week" : "\(minutes / 1440)-day"
        }
        for index in titles.indices where titles.filter({ $0 == titles[index] }).count > 1 {
            // Rename the whole collision group before replacing any title.
            let title = titles[index]
            for other in titles.indices where titles[other] == title {
                let minutes = entries[other].minutes ?? 0
                titles[other] = minutes < 1440 ? "\(minutes / 60)-hour" : "\(minutes / 1440)-day"
            }
        }
        var used: Set<String> = []
        return entries.enumerated().map { index, entry in
            let title = used.insert(titles[index]).inserted ? titles[index] : "\(titles[index]) (\(index + 1))"
            return UsageWindow(title: title, percent: entry.percent, resetsAt: entry.resetsAt)
        }
    }
}

/// One `codex app-server` process. Messages are JSON objects, one per line, without a "jsonrpc" field.
final class CodexSession: @unchecked Sendable {
    private let box = ProcessBox()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var responses: [Int: [String: Any]] = [:]
    private var logins: [String: [String: Any]] = [:]

    init(codexHome: URL, executable: URL? = nil) throws {
        guard let executable = executable ?? ProviderCLI.locate("codex") else { throw ProviderError.toolMissing("codex") }
        let process = box.process
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.environment = ProviderCLI.environment(adding: ["CODEX_HOME": codexHome.path], executable: executable)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { self?.receive(chunk) }
        }
        try box.run()
        send(["method": "initialize", "id": 0,
              "params": ["clientInfo": ["name": "parallax", "title": "Parallax", "version": "2.0.0"]]])
        send(["method": "initialized", "params": [String: Any]()])
    }

    func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        try? input.fileHandleForWriting.write(contentsOf: data)
    }

    func response(id: Int, timeout: TimeInterval) async throws -> [String: Any] {
        try await poll(timeout: timeout, interval: 0.05) { self.responses[id] }
    }

    func loginCompletion(loginID: String, timeout: TimeInterval) async throws -> [String: Any] {
        try await poll(timeout: timeout, interval: 0.1) { self.logins[loginID] }
    }

    func close() {
        let output = output
        output.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        try? input.fileHandleForWriting.close()
        let box = box
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            box.stop()
            output.fileHandleForReading.readabilityHandler = nil
        }
    }

    private func poll(timeout: TimeInterval, interval: TimeInterval, _ read: @escaping () -> [String: Any]?) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let value = lock.withLock(read) {
                if let error = value["error"] as? [String: Any] {
                    throw ProviderError.failed((error["message"] as? String) ?? "Codex returned an error.")
                }
                return value
            }
            if !box.process.isRunning { throw ProviderError.failed("Codex stopped before answering. Try signing in again.") }
            try await Task.sleep(for: .seconds(interval))
        }
        throw ProviderError.timedOut
    }

    private func receive(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        for message in Self.drainMessages(&buffer) {
            if let method = message["method"] as? String {
                if method == "account/login/completed",
                   let params = message["params"] as? [String: Any],
                   let loginID = params["loginId"] as? String {
                    logins[loginID] = params
                }
            } else if let id = (message["id"] as? NSNumber)?.intValue {
                responses[id] = message
            }
        }
    }

    static func drainMessages(_ buffer: inout Data) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard line.count <= 4_000_000,
                  let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            messages.append(message)
        }
        if buffer.count > 8_000_000 { buffer.removeAll() }
        return messages
    }
}
