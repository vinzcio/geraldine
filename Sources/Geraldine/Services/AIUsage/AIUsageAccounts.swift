import Foundation

struct AIUsageAccount: Equatable, Identifiable, Codable, Sendable {
    var identity: AIUsageIdentity
    var name: String
    var id: String { identity.id }
}

/// Lists logins from folder names and Claude's profile file without opening credentials.
enum AIUsageAccountDiscovery {
    static func accounts(userHome: URL) -> [AIUsageAccount] {
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: userHome.path)) ?? []).sorted()
        var accounts: [AIUsageAccount] = []
        for provider in AICodingProvider.allCases {
            let siblings = siblingKeys(for: provider, folders: folders, userHome: userHome).map { key in
                let identity = AIUsageIdentity(provider, accountKey: key)
                return AIUsageAccount(identity: identity, name: identity.folderName ?? key)
            }
            var name = provider == .claude
                ? (ClaudeProfile.read(in: userHome)?.teamOrganization ?? "Personal")
                : "Personal"
            if siblings.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                name = "Default"
            }
            accounts.append(AIUsageAccount(identity: AIUsageIdentity(provider), name: name))
            accounts.append(contentsOf: siblings)
        }
        return accounts
    }

    private static func siblingKeys(for provider: AICodingProvider, folders: [String], userHome: URL) -> [String] {
        let prefix: String
        switch provider {
        case .claude: prefix = ".claude-"
        case .codex:  prefix = ".codex-"
        default:      return []
        }
        return folders.compactMap { folder in
            guard folder.hasPrefix(prefix), folder.count > prefix.count else { return nil }
            let directory = userHome.appendingPathComponent(folder, isDirectory: true)
            let signedIn = provider == .claude
                ? ClaudeProfile.read(in: directory) != nil
                : FileManager.default.fileExists(atPath: directory.appendingPathComponent("auth.json").path)
            return signedIn ? String(folder.dropFirst(prefix.count)) : nil
        }
    }
}
