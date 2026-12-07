import Foundation

/// Reads Cursor account meters from the Agent CLI `/usage` pager via PTY.
struct CursorCLIUsage: ProviderUsageReading {
    static let sourceLabel = "Cursor CLI"
    var timeout: TimeInterval = 45

    private static let signedOutMarkers = [
        "Not logged in", "Press any key to log in", "Signing in with the browser", "If your browser didn't open"
    ]
    private static let windowPatterns: [(id: String, title: String, regex: NSRegularExpression)] = [
        ("totalPercentUsed", "Included", try! NSRegularExpression(
            pattern: #"Included[:\s]+([0-9]+(?:\.[0-9]+)?)%\s+used"#, options: [.caseInsensitive])),
        ("autoPercentUsed", "Cursor models", try! NSRegularExpression(
            pattern: #"Auto[:\s]+([0-9]+(?:\.[0-9]+)?)%\s+used"#, options: [.caseInsensitive])),
        ("apiPercentUsed", "Other models", try! NSRegularExpression(
            pattern: #"API[:\s]+([0-9]+(?:\.[0-9]+)?)%\s+used"#, options: [.caseInsensitive]))
    ]
    private static let planRegex = try! NSRegularExpression(pattern: #"Usage\s*[•·]\s*(\S+)"#)

    /// `--disable-auto-update` prevents a background self-update during capture.
    static func arguments(workspace: URL) -> [String] {
        ["--disable-auto-update", "--trust", "--workspace", workspace.path]
    }

    static let promptReplies = [
        AgentPTY.PromptReply(containing: "Continue without approval", write: Data("c".utf8))
    ]

    func snapshot(homeDirectory: URL, now: Date) async -> AIUsageSnapshot {
        await snapshotOffMain { read(homeDirectory: homeDirectory, now: now) }
    }

    private func read(homeDirectory: URL, now: Date) -> AIUsageSnapshot {
        guard let executable = AgentCLI.executable(named: "cursor-agent", homeDirectory: homeDirectory) else {
            return .failed(.cursor, message: "Cursor Agent CLI was not found.")
        }
        let workspace = AgentCLI.usageWorkspace(homeDirectory: homeDirectory)
        let text = AgentPTY.capture(
            executable: executable,
            arguments: Self.arguments(workspace: workspace),
            homeDirectory: homeDirectory,
            workingDirectory: workspace,
            environment: ["TERM": "xterm-256color", "COLORFGBG": "15;0"],
            replyColorQuery: true,
            steps: [
                .init(afterContaining: "Plan, search", afterSeconds: 0.3, write: Data("/usage".utf8)),
                .init(afterContaining: "Show plan and on-demand usage", afterSeconds: 0.2, write: Data("\r".utf8))
            ],
            promptReplies: Self.promptReplies,
            stopContaining: ["Included", "% used", "Not logged in", "Monthly plan and on-demand"],
            abortContaining: Array(Self.signedOutMarkers.dropFirst()),
            timeout: timeout
        )
        switch Self.parse(Data(text.utf8), now: now) {
        case .success(let snapshot): return snapshot
        case .failure(let error): return .failed(.cursor, message: Self.failureMessage(screen: text) ?? error.message)
        }
    }

    static func failureMessage(screen: String) -> String? {
        let text = AgentPTY.stripANSI(screen)
        if signedOutMarkers.contains(where: { AgentPTY.containsLoose(text, $0) }) {
            return "Cursor Agent is signed out. Sign in to the Cursor Agent CLI, then refresh."
        }
        if let approval = text.range(of: "MCP Server Approval Required", options: .backwards),
           !AgentPTY.containsLoose(String(text[approval.upperBound...]), "Plan, search") {
            return "Cursor Agent stopped on its MCP approval screen."
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Cursor Agent CLI did not start."
        }
        if !AgentPTY.containsLoose(text, "Show plan and on-demand usage") {
            return "Cursor Agent did not open /usage in time."
        }
        return nil
    }

    static func parse(_ data: Data, now: Date) -> Result<AIUsageSnapshot, AIUsageParseError> {
        if let snapshot = parseTerminal(String(data: data, encoding: .utf8) ?? "", now: now) {
            return .success(snapshot)
        }
        let hint = AICodingProvider.cursor.usageUnavailableHint
        guard let json = AIUsageJSON.object(from: data),
              AIUsageJSON.string(json["type"]) != "error",
              AIUsageJSON.string(json["status"]) != "unauthenticated",
              json["isAuthenticated"] as? Bool != false else {
            return .failure(.init(message: hint))
        }
        if AIUsageJSON.number(json["num_turns"]).map({ $0 != 0 }) == true {
            return .failure(.init(message: "Cursor CLI used a model turn instead of structured usage."))
        }
        guard case .success(var snapshot) = AIUsageParser.cursor(from: data, now: now) else {
            return .failure(.init(message: hint))
        }
        snapshot.sourceLabel = sourceLabel
        return .success(snapshot)
    }

    static func parseTerminal(_ text: String, now: Date) -> AIUsageSnapshot? {
        let stripped = AgentPTY.stripANSI(text)
        guard !signedOutMarkers.prefix(3).contains(where: { stripped.localizedCaseInsensitiveContains($0) }),
              stripped.localizedCaseInsensitiveContains("show plan and on-demand usage")
                || stripped.localizedCaseInsensitiveContains("monthly plan and on-demand")
                || stripped.contains("Included") else { return nil }
        let reset = AIUsageResetParser.parsePhrase(in: stripped, now: now)
        let fullRange = NSRange(stripped.startIndex..., in: stripped)
        let windows = windowPatterns.compactMap { item -> AIUsageWindow? in
            guard let match = item.regex.firstMatch(in: stripped, range: fullRange),
                  let range = Range(match.range(at: 1), in: stripped),
                  let used = Double(stripped[range]), (0...100).contains(used) else { return nil }
            return AIUsageWindow(id: item.id, title: item.title, usedPercent: used,
                                 resetsAt: reset?.date, resetIsDateOnly: reset?.dateOnly ?? false)
        }
        guard !windows.isEmpty else { return nil }
        let plan = planRegex.firstMatch(in: stripped, range: fullRange)
            .flatMap { Range($0.range(at: 1), in: stripped) }
            .map { String(stripped[$0]).trimmingCharacters(in: .whitespacesAndNewlines) }
        return AIUsageSnapshot(provider: .cursor, status: .ready, plan: plan,
                               windows: windows, fetchedAt: now, sourceLabel: sourceLabel)
    }
}
