import AppKit
import Foundation

enum ProviderError: LocalizedError, Equatable {
    case toolMissing(String)
    case signedOut
    case timedOut
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .toolMissing(let name): "The \(name) command-line tool isn't installed."
        case .signedOut: "This account's command-line login has ended. Sign in again to read usage."
        case .timedOut: "The provider didn't answer in time."
        case .failed(let message): message
        }
    }
}

func usagePercent(_ value: Double) -> Int {
    value >= 100 ? 100 : min(99, Int(value.rounded()))
}

struct CLIResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data
}

/// Runs the official provider CLIs (`claude`, `codex`) with a minimal environment.
enum ProviderCLI {
    static func locate(_ name: String, home: String = NSHomeDirectory(), directories: [String]? = nil) -> URL? {
        var folders = directories ?? [
            "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
            "\(home)/.npm-global/bin", "\(home)/.bun/bin", "\(home)/.claude/local",
            "\(home)/.volta/bin", "\(home)/Library/pnpm", "\(home)/Library/pnpm/bin",
            "\(home)/.yarn/bin", "\(home)/.local/share/mise/shims", "\(home)/.asdf/shims",
        ]
        if directories == nil {
            for (base, suffix) in [
                (".nvm/versions/node", "bin"), (".asdf/installs/nodejs", "bin"),
                (".local/share/mise/installs/node", "bin"), (".local/share/fnm/node-versions", "installation/bin"),
                ("Library/Application Support/fnm/node-versions", "installation/bin")
            ] {
                let node = URL(fileURLWithPath: home).appendingPathComponent(base)
                let versions = (try? FileManager.default.contentsOfDirectory(atPath: node.path)) ?? []
                folders += versions.sorted().map { node.appendingPathComponent($0).appendingPathComponent(suffix).path }
            }
        }
        var newest: URL?
        var newestDate = Date.distantPast
        var newestVersion: [Int]?
        for folder in folders {
            let candidate = URL(fileURLWithPath: folder).appendingPathComponent(name)
            guard FileManager.default.isExecutableFile(atPath: candidate.path) else { continue }
            let resolved = candidate.resolvingSymlinksInPath()
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path) else { continue }
            if (attributes[.size] as? NSNumber)?.intValue ?? 0 < 4096 {
                guard let handle = try? FileHandle(forReadingFrom: resolved) else { continue }
                defer { try? handle.close() }
                guard (try? handle.read(upToCount: 2)) == Data("#!".utf8) else { continue }
            }
            let date = attributes[.modificationDate] as? Date ?? .distantPast
            let version = version(of: resolved)
            let order: ComparisonResult = {
                guard let version else { return newestVersion == nil ? .orderedSame : .orderedAscending }
                guard let newestVersion else { return .orderedDescending }
                for index in 0..<max(version.count, newestVersion.count) {
                    let a = index < version.count ? version[index] : 0
                    let b = index < newestVersion.count ? newestVersion[index] : 0
                    if a != b { return a > b ? .orderedDescending : .orderedAscending }
                }
                return .orderedSame
            }()
            if newest == nil || order == .orderedDescending || (order == .orderedSame && date > newestDate) {
                newest = candidate
                newestDate = date
                newestVersion = version
            }
        }
        return newest
    }

    private static func version(of url: URL) -> [Int]? {
        func parse(_ text: String) -> [Int]? {
            let base = text.prefix { $0 != "-" && $0 != "+" }
            let parts = base.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
                  parts.allSatisfy({ Int($0) != nil }) else { return nil }
            return parts.compactMap { Int($0) }
        }
        var folder = url.deletingLastPathComponent()
        for _ in 0..<6 {
            let package = folder.appendingPathComponent("package.json")
            if let data = try? Data(contentsOf: package),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = object["name"] as? String,
               ["@anthropic-ai/claude-code", "@openai/codex"].contains(name),
               let text = object["version"] as? String, let result = parse(text) { return result }
            folder.deleteLastPathComponent()
        }
        let parts = url.pathComponents
        for index in parts.indices where index > 0 {
            if (["versions", "claude-code", "codex", "claude"].contains(parts[index - 1]) || parts.prefix(index).contains("Caskroom")),
               let result = parse(parts[index]) { return result }
        }
        return nil
    }

    static func environment(adding extra: [String: String], executable: URL? = nil) -> [String: String] {
        let home = NSHomeDirectory()
        var environment = [
            "HOME": home,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(),
            "PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
        environment.merge(extra) { _, new in new }
        if let executable {
            environment["PATH"] = executable.deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "")
        }
        return environment
    }

    /// Runs a tool to completion, keeping stdout and stderr separately.
    static func run(
        _ tool: String,
        _ arguments: [String],
        environment extra: [String: String],
        timeout: TimeInterval,
        directories: [String]? = nil
    ) async throws -> CLIResult {
        guard let executable = locate(tool, directories: directories) else { throw ProviderError.toolMissing(tool) }
        return try await run(executable: executable, arguments, environment: extra, timeout: timeout)
    }

    static func run(executable: URL, _ arguments: [String], environment extra: [String: String], timeout: TimeInterval) async throws -> CLIResult {
        let box = ProcessBox()
        let process = box.process
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment(adding: extra, executable: executable)
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let out = LockedData()
        let err = LockedData()
        // A helper the tool leaves running can hold the pipes open, so after the tool exits
        // wait at most a second for the remaining output.
        let pipesClosed = DispatchGroup()
        pipesClosed.enter() // stdout EOF
        pipesClosed.enter() // stderr EOF
        let outClosed = Once()
        let errClosed = Once()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                if outClosed.claim() { pipesClosed.leave() }
            } else { out.append(chunk) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                if errClosed.claim() { pipesClosed.leave() }
            } else { err.append(chunk) }
        }
        defer {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
        }

        let result = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CLIResult, Error>) in
                let once = Once()
                box.process.terminationHandler = { finished in
                    let status = finished.terminationStatus
                    DispatchQueue.global().async {
                        _ = pipesClosed.wait(timeout: .now() + 1)
                        if once.claim() {
                            continuation.resume(returning: CLIResult(status: status, stdout: out.value, stderr: err.value))
                        }
                    }
                }
                do {
                    try box.run()
                } catch {
                    box.process.terminationHandler = nil
                    if once.claim() { continuation.resume(throwing: error) }
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard once.claim() else { return }
                    continuation.resume(throwing: ProviderError.timedOut)
                    box.stop()
                }
            }
        } onCancel: {
            box.stop()
        }
        try Task.checkCancellation()
        return result
    }

    /// Opens a provider sign-in page, accepting only the provider's own https hosts.
    @MainActor
    static func openSignInPage(_ text: String, allowedHosts: [String]) -> Bool {
        guard let url = URL(string: text), url.scheme == "https", let host = url.host?.lowercased(),
              allowedHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) })
        else { return false }
        return NSWorkspace.shared.open(url)
    }
}

/// Owns a `Process` so it can be handed to the escaping callbacks above.
final class ProcessBox: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var stopped = false

    func run() throws {
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            try process.run()
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}

final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
