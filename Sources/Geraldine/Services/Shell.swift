import Foundation
import os

/// Coalesces overlapping synchronous loads and caches the last successful result for `ttl`.
final class CoalescedTTLCache<Value: Sendable>: @unchecked Sendable {
    private final class Flight: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var value: Value?
        var waiters = 0
    }

    private struct State {
        var cached: (at: ContinuousClock.Instant, value: Value)?
        var flight: Flight?
    }

    private let ttl: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(ttl: Duration) { self.ttl = ttl }

    func get(satisfies: (Value) -> Bool = { _ in true }, load: () -> Value?) -> Value? {
        while true {
            let now = ContinuousClock.now
            let step: (cached: Value?, join: Flight?, run: Flight?) = state.withLock { s in
                if let entry = s.cached, now - entry.at < ttl, satisfies(entry.value) {
                    return (entry.value, nil, nil)
                }
                if let flight = s.flight {
                    flight.waiters += 1
                    return (nil, flight, nil)
                }
                let flight = Flight()
                s.flight = flight
                return (nil, nil, flight)
            }
            if let cached = step.cached { return cached }
            if let join = step.join {
                join.done.wait()
                guard let value = join.value else { return nil }
                if satisfies(value) { return value }
                continue
            }
            let flight = step.run!
            let loaded = load()
            flight.value = loaded
            let waiters = state.withLock { s -> Int in
                if let loaded { s.cached = (ContinuousClock.now, loaded) }
                if s.flight === flight { s.flight = nil }
                return flight.waiters
            }
            for _ in 0..<waiters { flight.done.signal() }
            return loaded
        }
    }

    func reset() {
        state.withLock { $0.cached = nil }
    }
}

enum Shell {
    struct RunResult {
        let status: Int32
        let stdout: String
        let stderr: String
        let startedAt: Date
        let finishedAt: Date

        /// Both streams, for human-facing logs and error reporting. Machine-output
        /// parsers should read `stdout` directly.
        var output: String {
            if stderr.isEmpty { return stdout }
            if stdout.isEmpty { return stderr }
            return stdout + "\n" + stderr
        }
    }

    struct AdminResult {
        let ok: Bool
        let output: String
        let startedAt: Date
        let finishedAt: Date
    }

    /// Run a non-interactive command and capture stdout and stderr separately.
    @discardableResult
    static func run(_ launchPath: String, _ args: [String]) -> RunResult {
        let startedAt = Date()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return RunResult(status: -1, stdout: "", stderr: (error as NSError).localizedDescription,
                             startedAt: startedAt, finishedAt: Date())
        }
        // Drain stderr alongside stdout so a chatty stream cannot fill its pipe and stall.
        var errData = Data()
        let errDrain = DispatchWorkItem { errData = errPipe.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global(qos: .utility).async(execute: errDrain)
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errDrain.wait()
        proc.waitUntilExit()
        return RunResult(status: proc.terminationStatus,
                         stdout: String(data: outData, encoding: .utf8) ?? "",
                         stderr: String(data: errData, encoding: .utf8) ?? "",
                         startedAt: startedAt, finishedAt: Date())
    }

    /// Locate a CLI tool across common locations (Homebrew included).
    static func which(_ tool: String) -> String? {
        let prefixes = ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/", "/bin/", "/usr/sbin/", "/sbin/"]
        for prefix in prefixes where FileManager.default.isExecutableFile(atPath: prefix + tool) {
            return prefix + tool
        }
        let r = run("/usr/bin/which", [tool])
        let path = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return (r.status == 0 && !path.isEmpty) ? path : nil
    }

    /// Run a shell command as administrator (one macOS password prompt) via osascript.
    @discardableResult
    static func runAdmin(_ command: String) -> AdminResult {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let r = run("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
        return AdminResult(ok: r.status == 0, output: r.output, startedAt: r.startedAt, finishedAt: r.finishedAt)
    }
}
