import AppKit
import SwiftUI

/// Coding assistants whose remaining usage can appear as popover widgets.
/// Each provider reads the local sign-in the official app or CLI already keeps on this Mac.
enum AICodingProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case antigravity, claude, codex, grok, cursor, opencode, pi, muse

    private struct Metadata {
        let title: String
        let systemImage: String
        let tint: Color
        let hint: String
        let appNames: [String]
        let fallbackURL: String
    }

    private static let historyOnlyHint =
        "Usage unavailable for allowances. Token history and cost are available in Coding Usage."

    private var metadata: Metadata {
        switch self {
        case .antigravity:
            return Metadata(title: "Antigravity", systemImage: "sparkle", tint: Theme.Chart.blue,
                            hint: "Usage unavailable. Run /usage in the Antigravity CLI (agy), then refresh.",
                            appNames: ["Antigravity"], fallbackURL: "https://antigravity.google")
        case .claude:
            return Metadata(title: "Claude", systemImage: "bubble.left.and.bubble.right.fill", tint: Theme.Chart.orange,
                            hint: "Usage unavailable. Run /usage in Claude Code, then refresh.",
                            appNames: ["Claude"], fallbackURL: "https://claude.ai/code")
        case .codex:
            return Metadata(title: "Codex", systemImage: "chevron.left.forwardslash.chevron.right", tint: Theme.Chart.green,
                            hint: "Usage unavailable. Run /usage in the Codex CLI, then refresh.",
                            appNames: ["Codex", "ChatGPT"], fallbackURL: "https://chatgpt.com/codex")
        case .grok:
            return Metadata(title: "Grok", systemImage: "bolt.fill", tint: Theme.Chart.silver,
                            hint: "Usage unavailable. Run /usage in the Grok CLI, then refresh.",
                            appNames: ["Grok"], fallbackURL: "https://grok.com")
        case .cursor:
            return Metadata(title: "Cursor", systemImage: "cursorarrow", tint: Theme.Chart.purple,
                            hint: "Usage unavailable. Run /usage in the Cursor Agent CLI, then refresh.",
                            appNames: ["Cursor"], fallbackURL: "https://cursor.com")
        case .opencode:
            return Metadata(title: "OpenCode", systemImage: "terminal", tint: Theme.Chart.blue,
                            hint: Self.historyOnlyHint, appNames: [], fallbackURL: "https://opencode.ai")
        case .pi:
            return Metadata(title: "Pi", systemImage: "terminal", tint: Theme.Chart.blue,
                            hint: Self.historyOnlyHint, appNames: [], fallbackURL: "https://pi.dev")
        case .muse:
            return Metadata(title: "Muse", systemImage: "terminal", tint: Theme.Chart.blue,
                            hint: Self.historyOnlyHint, appNames: [],
                            fallbackURL: "https://github.com/pingdotgg/t3code/blob/main/docs/user/usage.md")
        }
    }

    var id: String { rawValue }
    var title: String { metadata.title }
    var systemImage: String { metadata.systemImage }
    var tint: Color { metadata.tint }
    var usageUnavailableHint: String { metadata.hint }
    var applicationNames: [String] { metadata.appNames }
    var fallbackURL: URL { URL(string: metadata.fallbackURL)! }

    /// Dock icon for the official app when installed in `/Applications`.
    var appIcon: NSImage? {
        for name in applicationNames {
            if let icon = AppIcons.forFile(at: URL(fileURLWithPath: "/Applications/\(name).app")) {
                return icon
            }
        }
        return nil
    }
}

/// One remaining-usage watcher. Sibling configs (`~/.claude-<name>`, `~/.codex-<name>`)
/// use `accountKey` for the folder suffix.
struct AIUsageIdentity: Hashable, Codable, Identifiable, Sendable {
    var provider: AICodingProvider
    var accountKey: String

    init(_ provider: AICodingProvider, accountKey: String = "") {
        self.provider = provider
        self.accountKey = accountKey
    }

    var id: String { accountKey.isEmpty ? provider.rawValue : "\(provider.rawValue).\(accountKey)" }
    var widgetID: String { "ai.\(id)" }

    var folderName: String? {
        accountKey.isEmpty ? nil : accountKey.replacingOccurrences(of: "-", with: " ").localizedCapitalized
    }

    static func from(widgetID: String) -> AIUsageIdentity? {
        guard widgetID.hasPrefix("ai.") else { return nil }
        let rest = String(widgetID.dropFirst(3))
        if let provider = AICodingProvider(rawValue: rest) { return AIUsageIdentity(provider) }
        guard let dot = rest.firstIndex(of: ".") else { return nil }
        let key = String(rest[rest.index(after: dot)...])
        guard let provider = AICodingProvider(rawValue: String(rest[..<dot])), !key.isEmpty else { return nil }
        return AIUsageIdentity(provider, accountKey: key)
    }
}

struct AIUsageDisclosure: Equatable, Sendable {
    static let current = AIUsageDisclosure()

    var destinations: [String] { AICodingProvider.allCases.map(\.title) }

    var text: String {
        "Antigravity, Claude, Codex, Grok, and Cursor allowances use the local sign-in already on this Mac through each official CLI. Token history also supports OpenCode, Pi, and Muse. Cursor history uses its dashboard with file credentials; public model prices come from LiteLLM. No separate Geraldine sign-in or Keychain access. Show or hide usage tiles below."
    }
}
