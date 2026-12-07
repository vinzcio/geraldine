import Darwin
import Foundation

protocol AntigravityUsageReading: Sendable {
    func snapshot(homeDirectory: URL, now: Date) async -> AIUsageSnapshot
}

/// Only agy's built-in usage command owns authentication and quota fetching.
/// Never inspect desktop processes, copy tokens, or send a model prompt.
struct AntigravityCLIUsage: AntigravityUsageReading {
    private static let httpCodeRegex = try! NSRegularExpression(pattern: #"(?<=\(code )\d{3}(?=\))"#)
    private static let orderedWindows: [(id: String, title: String)] = [
        ("gemini-weekly", "Gemini · Weekly"),
        ("gemini-5h", "Gemini · 5-hour"),
        ("3p-weekly", "Claude/GPT · Weekly"),
        ("3p-5h", "Claude/GPT · 5-hour")
    ]
    private static let titlesByID = Dictionary(uniqueKeysWithValues: orderedWindows.map { ($0.id, $0.title) })

    /// agy can spend over two minutes retrying quota checks; bound stuck runs here.
    var timeout: TimeInterval = 150

    func snapshot(homeDirectory: URL, now: Date) async -> AIUsageSnapshot {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: read(homeDirectory: homeDirectory, now: now))
            }
        }
    }

    private func read(homeDirectory: URL, now: Date) -> AIUsageSnapshot {
        // Keep exact candidate list including system Homebrew paths even for fake homes.
        let candidates = [
            homeDirectory.appendingPathComponent(".local/bin/agy"),
            homeDirectory.appendingPathComponent(".homebrew/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy")
        ]
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            return .failed(.antigravity, message: "Antigravity CLI (agy) was not found.")
        }
        let output = Pipe()
        let process = AgentCLI.makeProcess(
            executable: executable,
            arguments: ["--print", "/usage", "--output-format", "json"],
            homeDirectory: homeDirectory,
            standardOutput: output
        )
        let exit = ProcessExitSignal(process)
        do { try process.run() } catch {
            return .failed(.antigravity, message: "Could not run Antigravity CLI usage.")
        }
        let deadline = Date().addingTimeInterval(timeout)
        // Once agy exits, a helper inheriting stdout must not keep the read open.
        let data = AgentCLI.read(
            from: output.fileHandleForReading.fileDescriptor,
            until: deadline,
            pollInterval: 0.25,
            onIdle: { process.isRunning },
            done: { _ in false }
        )
        guard exit.wait(until: deadline) else {
            AgentCLI.stop(process, exit: exit, grace: 2)
            return .failed(.antigravity, message: "Antigravity CLI did not answer within \(Int(timeout)) seconds.")
        }
        guard process.terminationStatus == 0 else {
            return .failed(.antigravity,
                           message: Self.failureMessage(data) ?? AICodingProvider.antigravity.usageUnavailableHint)
        }
        switch Self.parse(data, now: now) {
        case .success(let snapshot): return snapshot
        case .failure(let error): return .failed(.antigravity, message: error.message)
        }
    }

    static func failureMessage(_ data: Data) -> String? {
        guard let json = AIUsageJSON.object(from: data),
              AIUsageJSON.string(json["status"]) == "ERROR",
              let error = AIUsageJSON.string(json["error"]) else { return nil }
        if let match = httpCodeRegex.firstMatch(in: error, range: NSRange(error.startIndex..., in: error)),
           let range = Range(match.range, in: error) {
            let code = error[range]
            return code == "503"
                ? "Antigravity's server is unavailable (HTTP 503)."
                : "Antigravity's server returned an error (HTTP \(code))."
        }
        if error.contains("dial tcp") || error.contains("no such host") {
            return "Antigravity CLI could not reach its server."
        }
        return "Antigravity CLI: \(error)"
    }

    static func parse(_ data: Data, now: Date) -> Result<AIUsageSnapshot, AIUsageParseError> {
        guard let json = AIUsageJSON.object(from: data),
              AIUsageJSON.string(json["status"]) == "SUCCESS",
              AIUsageJSON.number(json["num_turns"]) == 0,
              let command = AIUsageJSON.dictionary(json["command"]),
              AIUsageJSON.string(command["name"]) == "usage",
              let payload = AIUsageJSON.dictionary(command["data"]),
              let groups = AIUsageJSON.array(payload["groups"]) else {
            return .failure(.init(message: "Antigravity CLI did not return structured usage. Run agy /usage and retry."))
        }
        var windows: [String: AIUsageWindow] = [:]
        var disabled = Set<String>()
        for group in groups {
            guard let buckets = AIUsageJSON.dictionary(group).flatMap({ AIUsageJSON.array($0["buckets"]) }) else { continue }
            for raw in buckets {
                guard let bucket = AIUsageJSON.dictionary(raw),
                      let id = AIUsageJSON.string(bucket["id"]), let title = titlesByID[id] else { continue }
                if bucket["disabled"] as? Bool == true { disabled.insert(id); continue }
                guard let fraction = AIUsageJSON.number(bucket["remaining_fraction"]),
                      fraction.isFinite, (0...1).contains(fraction) else { continue }
                let reset = AIUsageJSON.date(bucket["reset_time"]).map { AIUsageResetParser.Reset(date: $0, dateOnly: false) }
                    ?? AIUsageResetParser.reset(in: bucket, now: now)
                windows[id] = AIUsageWindow(id: id, title: title, usedPercent: (1 - fraction) * 100,
                                            resetsAt: reset?.date, resetIsDateOnly: reset?.dateOnly ?? false)
            }
        }
        let ids = orderedWindows.map(\.id)
        guard ids.allSatisfy({ windows[$0] != nil || disabled.contains($0) }) else {
            return .failure(.init(message: "Antigravity CLI did not return all four quota windows."))
        }
        return .success(AIUsageSnapshot(provider: .antigravity, status: .ready, plan: nil,
                                        windows: ids.compactMap { windows[$0] }, fetchedAt: now,
                                        sourceLabel: "Antigravity CLI"))
    }
}
