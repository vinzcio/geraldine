import Foundation

/// One quota window from a provider (5-hour, weekly, included pool, a model).
struct AIUsageWindow: Equatable, Identifiable, Codable, Sendable {
    var id: String
    var title: String
    /// 0...100 used.
    var usedPercent: Double
    var resetsAt: Date?
    var durationSeconds: TimeInterval? = nil
    /// The CLI printed a reset day without a time (Cursor: "Resets Oct 6").
    var resetIsDateOnly: Bool = false

    var remainingPercent: Double { AIUsageMath.clampPercent(100 - usedPercent) }
}

enum AIUsageStatus: Equatable, Codable, Sendable {
    case disconnected, needsSignIn, loading, ready
    case error(String)

    var isConnected: Bool { self != .disconnected }
}

struct AIUsageSnapshot: Equatable, Codable, Sendable {
    var provider: AICodingProvider
    var status: AIUsageStatus
    var plan: String?
    var windows: [AIUsageWindow]
    var fetchedAt: Date?
    var sourceLabel: String?
    var accountEmail: String? = nil

    var cachedSourceDescription: String? {
        guard sourceLabel == ClaudeUsageCache.sourceLabel, let fetchedAt else { return nil }
        return "Claude Code cache · updated " + fetchedAt.formatted(date: .abbreviated, time: .shortened)
    }

    static func disconnected(_ provider: AICodingProvider) -> Self {
        Self(provider: provider, status: .disconnected, plan: nil, windows: [], fetchedAt: nil, sourceLabel: nil)
    }

    static func needsSignIn(_ provider: AICodingProvider) -> Self {
        Self(provider: provider, status: .needsSignIn, plan: nil, windows: [], fetchedAt: nil, sourceLabel: nil)
    }

    static func loading(_ provider: AICodingProvider, preserving previous: Self? = nil) -> Self {
        preserving(provider, status: .loading, previous: previous)
    }

    static func failed(_ provider: AICodingProvider, message: String, preserving previous: Self? = nil) -> Self {
        preserving(provider, status: .error(message), previous: previous)
    }

    private static func preserving(_ provider: AICodingProvider, status: AIUsageStatus, previous: Self?) -> Self {
        Self(provider: provider, status: status, plan: previous?.plan, windows: previous?.windows ?? [],
             fetchedAt: previous?.fetchedAt, sourceLabel: previous?.sourceLabel, accountEmail: previous?.accountEmail)
    }

    /// Display actual quota windows. Claude keeps weekly scopes and its five-hour window
    /// without truncation; Codex Plus splits supplied windows; other Codex plans and Grok stay pooled.
    var displayWindows: [AIUsageWindow] {
        switch provider {
        case .codex:
            let standard = windows.filter { $0.id == "primary" || $0.id == "secondary" }
            if plan?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "plus",
               standard.contains(where: { $0.durationSeconds == 5 * 60 * 60 }) {
                return standard.sorted { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
            }
            return windows.min { $0.remainingPercent < $1.remainingPercent }.map { [$0] } ?? Array(windows.prefix(1))
        case .grok:
            return windows.first { $0.id == "pool" }.map { [$0] } ?? Array(windows.prefix(1))
        case .cursor:
            let pair = ["autoPercentUsed", "apiPercentUsed"].compactMap { id in windows.first { $0.id == id } }
            return pair.isEmpty ? Array(windows.prefix(2)) : pair
        case .claude:
            let allModels = windows.first { $0.id == "seven_day" }
            let fable = windows.first {
                $0.id == "seven_day_overage_included"
                    || $0.id.lowercased().contains("fable")
                    || $0.title.lowercased().contains("fable")
            }
            let fiveHour = windows.first { $0.id == "five_hour" }
            let shown = [allModels, fable, fiveHour].compactMap { $0 }
            return shown.isEmpty ? Array(windows.prefix(1)) : shown
        case .antigravity, .opencode, .pi, .muse:
            return windows
        }
    }

    /// Tightest remaining window among the bars we draw.
    var headline: AIUsageWindow? {
        let visible = displayWindows
        let source = visible.isEmpty ? windows : visible
        return source.min { lhs, rhs in
            lhs.remainingPercent == rhs.remainingPercent ? lhs.title < rhs.title : lhs.remainingPercent < rhs.remainingPercent
        }
    }

    var remainingPercent: Double? { headline?.remainingPercent }

    /// One reset when every drawn window shares it (within 60 s and same date-only flag).
    var sharedReset: AIUsageWindow? {
        let visible = displayWindows
        guard let first = visible.first, let date = first.resetsAt,
              visible.allSatisfy({ w in
                  guard let other = w.resetsAt else { return false }
                  return abs(other.timeIntervalSince(date)) < 60 && w.resetIsDateOnly == first.resetIsDateOnly
              }) else { return nil }
        return first
    }

    var hasDisplayableUsage: Bool { status == .ready || !windows.isEmpty }
}

struct AIUsageParseError: Error, Equatable {
    var message: String
}

enum AIUsageMath {
    static func clampPercent(_ value: Double) -> Double {
        value.isFinite ? min(100, max(0, value)) : 0
    }

    /// Values in 0...1 are treated as fractions; larger values are already percent.
    static func percent(from raw: Double) -> Double {
        guard raw.isFinite else { return 0 }
        let converted = (raw >= 0 && raw <= 1) ? raw * 100 : raw
        return clampPercent((converted * 100).rounded() / 100)
    }
}
