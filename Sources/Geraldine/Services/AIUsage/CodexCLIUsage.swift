import Darwin
import Foundation

/// Usage comes only from the Codex CLI app-server over stdio (no token files or HTTP).
struct CodexCLIUsage: ProviderUsageReading {
    static let sourceLabel = "Codex CLI"
    var timeout: TimeInterval = 20

    private static let requests = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"geraldine","version":"0.1.0"},"capabilities":{"experimentalApi":true}}}"#,
        #"{"jsonrpc":"2.0","method":"initialized","params":{}}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"account/read","params":{}}"#
    ]

    func snapshot(homeDirectory: URL, now: Date) async -> AIUsageSnapshot {
        await snapshot(for: AIUsageIdentity(.codex), homeDirectory: homeDirectory, now: now)
    }

    func snapshot(for identity: AIUsageIdentity, homeDirectory: URL, now: Date) async -> AIUsageSnapshot {
        await snapshotOffMain { read(identity: identity, homeDirectory: homeDirectory, now: now) }
    }

    private func read(identity: AIUsageIdentity, homeDirectory: URL, now: Date) -> AIUsageSnapshot {
        guard let executable = AgentCLI.executable(named: "codex", homeDirectory: homeDirectory) else {
            return .failed(.codex, message: "Codex CLI was not found.")
        }
        let input = Pipe()
        let output = Pipe()
        var environment = AgentCLI.environment(homeDirectory: homeDirectory)
        environment["CODEX_HOME"] = identity.accountKey.isEmpty
            ? nil
            : homeDirectory.appendingPathComponent(".codex-\(identity.accountKey)").path
        let process = AgentCLI.makeProcess(
            executable: executable,
            arguments: ["app-server", "--stdio"],
            homeDirectory: homeDirectory,
            environment: environment,
            standardInput: input,
            standardOutput: output
        )
        let writer = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        let exit = ProcessExitSignal(process)
        do { try process.run() } catch {
            return .failed(.codex, message: "Could not run Codex CLI usage.")
        }
        let sent = Self.requests.allSatisfy { AgentCLI.writeAll(Data(($0 + "\n").utf8), to: writer) }
        // Keep stdin open until both replies arrive; closing early exits app-server.
        let data = sent
            ? AgentCLI.read(from: output.fileHandleForReading.fileDescriptor,
                            until: Date().addingTimeInterval(timeout)) { collected in
                let text = String(decoding: collected, as: UTF8.self)
                return Self.hasReply(2, in: text) && Self.hasReply(3, in: text)
            }
            : Data()
        AgentCLI.finish(process, exit: exit, input: input)
        switch Self.parse(data, now: now) {
        case .success(let snapshot): return snapshot
        case .failure(let error): return .failed(.codex, message: error.message)
        }
    }

    private static func hasReply(_ id: Int, in text: String) -> Bool {
        text.contains(#""id":\#(id)"#) || text.contains(#""id": \#(id)"#)
    }

    static func parse(_ data: Data, now: Date) -> Result<AIUsageSnapshot, AIUsageParseError> {
        let text = String(data: data, encoding: .utf8) ?? ""
        var resultJSON: [String: Any]?
        var accountJSON: [String: Any]?
        for line in text.split(whereSeparator: \.isNewline) {
            guard let object = AIUsageJSON.object(from: Data(line.utf8)),
                  let result = AIUsageJSON.dictionary(object["result"]) else { continue }
            switch AIUsageJSON.number(object["id"]) {
            case 2?: resultJSON = result
            case 3?: accountJSON = AIUsageJSON.dictionary(result["account"])
            default: continue
            }
        }
        guard let resultJSON, let rate = AIUsageJSON.dictionary(resultJSON["rateLimits"]) else {
            return .failure(.init(message: "Codex CLI did not return structured usage. Run /usage in Codex and retry."))
        }
        let windows = [
            window(from: rate["primary"], id: "primary"),
            window(from: rate["secondary"], id: "secondary")
        ].compactMap { $0 }
        guard !windows.isEmpty else {
            return .failure(.init(message: "Codex CLI did not return any usage windows."))
        }
        return .success(AIUsageSnapshot(
            provider: .codex, status: .ready, plan: AIUsageJSON.string(rate["planType"]),
            windows: windows, fetchedAt: now, sourceLabel: sourceLabel,
            accountEmail: accountJSON.flatMap { AIUsageJSON.string($0["email"]) }
        ))
    }

    private static func window(from raw: Any?, id: String) -> AIUsageWindow? {
        guard let object = AIUsageJSON.dictionary(raw),
              let used = AIUsageJSON.number(object["usedPercent"]) else { return nil }
        let seconds = AIUsageJSON.number(object["windowDurationMins"]).map { $0 * 60 }
        let title: String
        switch seconds {
        case 18_000:  title = "5-hour"
        case 604_800: title = "Weekly"
        default:      title = id == "primary" ? "Session" : "Weekly"
        }
        return AIUsageWindow(id: id, title: title, usedPercent: AIUsageMath.percent(from: used),
                             resetsAt: AIUsageJSON.date(object["resetsAt"]), durationSeconds: seconds)
    }
}
