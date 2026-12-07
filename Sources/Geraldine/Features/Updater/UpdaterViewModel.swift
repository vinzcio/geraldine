import SwiftUI
import AppKit

struct OutdatedApp: Identifiable, Hashable {
    let token: String
    let name: String
    let current: String
    let latest: String
    let applicationURL: URL?

    var id: String { token }
}

enum BrewCheckState: Equatable {
    case unchecked
    case unavailable(checkedAt: Date)
    case failed(message: String, output: String, checkedAt: Date)
    case noUpdates(checkedAt: Date)
    case updatesAvailable(checkedAt: Date)
}

enum UpdaterDisplayPhase: Hashable {
    case unchecked, checking, unavailable, failed, noUpdates, updatesAvailable
}

struct BrewCommandFeedback: Equatable {
    let ok: Bool
    let message: String
    let output: String
    let checkedAt: Date
}

struct UpdaterCommandResult: Equatable, Sendable {
    let status: Int32
    let stdout: String
    let output: String
    let finishedAt: Date
}

protocol UpdaterCommandRunning: Sendable {
    func locateBrew() async -> String?
    func run(_ launchPath: String, arguments: [String]) async -> UpdaterCommandResult
}

struct LiveUpdaterCommandRunner: UpdaterCommandRunning {
    func locateBrew() async -> String? {
        await Task.detached(priority: .userInitiated) { Shell.which("brew") }.value
    }

    func run(_ launchPath: String, arguments: [String]) async -> UpdaterCommandResult {
        await Task.detached {
            let result = Shell.run(launchPath, arguments)
            return UpdaterCommandResult(status: result.status, stdout: result.stdout,
                                        output: result.output, finishedAt: result.finishedAt)
        }.value
    }
}

protocol UpdaterClock: Sendable { func now() -> Date }
struct SystemUpdaterClock: UpdaterClock { func now() -> Date { Date() } }

struct UpdaterCaskRecord: Equatable, Sendable {
    let token: String
    let current: String
    let latest: String
}

@MainActor
final class UpdaterViewModel: ObservableObject {
    @Published var loading = true
    @Published var brewPath: String?
    @Published var outdated: [OutdatedApp] = []
    @Published var upgrading: Set<String> = []
    @Published var upgradeFeedback: [String: BrewCommandFeedback] = [:]
    @Published var completed: [OutdatedApp] = []
    @Published var checked = false
    @Published var checkState: BrewCheckState = .unchecked

    private let runner: any UpdaterCommandRunning
    private let clock: any UpdaterClock

    init(runner: any UpdaterCommandRunning = LiveUpdaterCommandRunner(),
         clock: any UpdaterClock = SystemUpdaterClock()) {
        self.runner = runner
        self.clock = clock
    }

    var hasBrew: Bool { brewPath != nil }
    var displayPhase: UpdaterDisplayPhase {
        if loading { return .checking }
        return switch checkState {
        case .unchecked: .unchecked
        case .unavailable: .unavailable
        case .failed: .failed
        case .noUpdates: .noUpdates
        case .updatesAvailable: .updatesAvailable
        }
    }

    var checkedAt: Date? {
        switch checkState {
        case .unchecked: nil
        case .unavailable(let date), .failed(_, _, let date), .noUpdates(let date), .updatesAvailable(let date): date
        }
    }

    func load() {
        loading = true
        checkState = .unchecked
        upgradeFeedback = [:]
        completed = []
        Task {
            let report = await Self.checkForUpdates(runner: runner, clock: clock)
            self.brewPath = report.brewPath
            self.outdated = report.outdated
            self.checkState = report.state
            self.loading = false
            self.checked = true
        }
    }

    func upgrade(_ app: OutdatedApp) {
        guard let brew = brewPath else { return }
        upgrading.insert(app.token)
        upgradeFeedback[app.token] = nil
        Task {
            let result = await runner.run(brew, arguments: ["upgrade", "--cask", app.token])
            let ok = result.status == 0
            let feedback = BrewCommandFeedback(
                ok: ok,
                message: ok ? "Updated \(app.name)." : "Homebrew could not update \(app.name).",
                output: result.output.trimmingCharacters(in: .whitespacesAndNewlines),
                checkedAt: result.finishedAt
            )
            self.upgrading.remove(app.token)
            self.upgradeFeedback[app.token] = feedback
            if ok {
                self.completed.removeAll { $0.token == app.token }
                self.completed.append(app)
                self.outdated.removeAll { $0.token == app.token }
                if self.outdated.isEmpty { self.checkState = .noUpdates(checkedAt: feedback.checkedAt) }
            }
        }
    }

    func copyInstallCommand() {
        let cmd = "/bin/bash -c \"$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
    }

    private nonisolated static func checkForUpdates(
        runner: any UpdaterCommandRunning, clock: any UpdaterClock
    ) async -> (brewPath: String?, outdated: [OutdatedApp], state: BrewCheckState) {
        guard let brew = await runner.locateBrew() else {
            return (nil, [], .unavailable(checkedAt: clock.now()))
        }
        let result = await runner.run(brew, arguments: ["outdated", "--cask", "--json=v2"])
        // Parse stdout only: brew routes warnings to stderr and may exit non-zero when updates exist.
        guard let casks = parseCasks(stdout: result.stdout) else {
            let message = result.status == 0
                ? "Homebrew returned output Geraldine could not read."
                : "Homebrew outdated check failed with exit code \(result.status)."
            return (brew, [], .failed(message: message,
                                      output: result.output.trimmingCharacters(in: .whitespacesAndNewlines),
                                      checkedAt: result.finishedAt))
        }

        let apps = casks.map { cask -> OutdatedApp in
            let fallbackName = cask.token.replacingOccurrences(of: "-", with: " ").capitalized
            let appURL = installedApplicationURL(token: cask.token, fallbackName: fallbackName)
            let name = appURL.flatMap(applicationDisplayName) ?? fallbackName
            return OutdatedApp(token: cask.token, name: name, current: cask.current,
                               latest: cask.latest, applicationURL: appURL)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        return (brew, apps, apps.isEmpty ? .noUpdates(checkedAt: result.finishedAt)
                                         : .updatesAvailable(checkedAt: result.finishedAt))
    }

    nonisolated static func parseCasks(stdout: String) -> [UpdaterCaskRecord]? {
        guard let data = stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let casks = root["casks"] as? [[String: Any]] else { return nil }
        return casks.compactMap { entry in
            guard let token = entry["name"] as? String else { return nil }
            return UpdaterCaskRecord(
                token: token,
                current: (entry["installed_versions"] as? [String])?.last ?? "-",
                latest: (entry["current_version"] as? String) ?? "-"
            )
        }
    }

    private nonisolated static func installedApplicationURL(token: String, fallbackName: String) -> URL? {
        let fm = FileManager.default
        let roots = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                     fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        let names = [fallbackName, token, token.replacingOccurrences(of: "-", with: " ")]
        for root in roots {
            for name in names {
                let candidate = root.appendingPathComponent(name).appendingPathExtension("app")
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    private nonisolated static func applicationDisplayName(_ url: URL) -> String? {
        guard let bundle = Bundle(url: url) else { return nil }
        return (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
    }
}
