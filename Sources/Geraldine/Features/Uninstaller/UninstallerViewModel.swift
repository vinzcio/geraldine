import Foundation
import SwiftUI

struct AppEntry: Identifiable, Hashable {
    let url: URL
    let name: String
    let bundleID: String
    let version: String
    let size: UInt64
    let protectedReason: String?

    var id: String { url.standardizedFileURL.path }
    var isProtected: Bool { protectedReason != nil }
}

@MainActor
final class UninstallerViewModel: ObservableObject {
    @Published var apps: [AppEntry] = []
    @Published var loading = true
    @Published var query = ""
    @Published var diagnostics: ScanDiagnostics = .empty

    var filtered: [AppEntry] {
        guard !query.isEmpty else { return apps }
        return apps.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    func load() {
        loading = true
        diagnostics = .empty
        Task {
            let report = await Self.discoverConcurrently()
            self.apps = report.apps
            self.diagnostics = report.diagnostics
            self.loading = false
        }
    }

    private enum Probe: Sendable {
        case unreadableFolder(URL, String)
        case app(URL)
    }

    /// Shared by the app and the terminal surface: app bundles are sized concurrently
    /// and reassembled in probe-plan order.
    nonisolated static func discoverConcurrently() async -> UninstallerDiscovery {
        assemble(await ScanWork.map(probePlan(), limit: 6) { measure($0) })
    }

    private nonisolated static func probePlan() -> [Probe] {
        let fm = FileManager.default
        let dirs = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/Applications/Utilities"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        ]
        return dirs.flatMap { dir -> [Probe] in
            do {
                return try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                    .filter { $0.pathExtension == "app" }
                    .map(Probe.app)
            } catch {
                return [.unreadableFolder(dir, (error as NSError).localizedDescription)]
            }
        }
    }

    private nonisolated static func measure(_ probe: Probe) -> (AppEntry?, ScanDiagnostics) {
        var diagnostics = ScanDiagnostics()
        switch probe {
        case .unreadableFolder(let dir, let message):
            diagnostics.noteSkipped(dir.path, message: message)
            return (nil, diagnostics)
        case .app(let url):
            diagnostics.noteScanned()
            let bundle = Bundle(url: url)
            let bundleID = bundle?.bundleIdentifier ?? ""
            let version = (bundle?.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
            let entry = AppEntry(url: url, name: url.deletingPathExtension().lastPathComponent,
                                 bundleID: bundleID, version: version,
                                 size: DiskScan.size(of: url, diagnostics: &diagnostics),
                                 protectedReason: protectionReason(url: url, bundleID: bundleID))
            return (entry, diagnostics)
        }
    }

    private nonisolated static func assemble(_ measured: [(AppEntry?, ScanDiagnostics)]) -> UninstallerDiscovery {
        var diagnostics = ScanDiagnostics()
        measured.forEach { diagnostics.absorb($0.1) }
        diagnostics.finish()
        return UninstallerDiscovery(
            apps: measured.compactMap(\.0).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            diagnostics: diagnostics
        )
    }

    private nonisolated static func protectionReason(url: URL, bundleID: String) -> String? {
        let path = url.standardizedFileURL.path
        if bundleID.hasPrefix("com.apple.") { return "Protected Apple App" }
        if path.hasPrefix("/System/Applications/") { return "Protected System App" }
        if path.hasPrefix("/Applications/Utilities/") { return "Protected macOS Utility" }
        return nil
    }
}

struct UninstallerDiscovery {
    var apps: [AppEntry]
    var diagnostics: ScanDiagnostics
}

@MainActor
final class LeftoversModel: ObservableObject {
    enum Phase: Hashable { case scanning, results, uninstalling, done }
    @Published var phase: Phase = .scanning
    @Published var groups: [ScanGroup] = []
    @Published var selection: Set<String> = []
    @Published var result: TrashService.Result?
    @Published var diagnostics: ScanDiagnostics = .empty

    let app: AppEntry
    init(app: AppEntry) { self.app = app }

    func scan() {
        phase = .scanning
        let app = self.app
        Task {
            let report = await Task.detached(priority: .userInitiated) { await Self.findLeftovers(for: app) }.value
            self.groups = report.groups
            self.selection = report.groups.defaultSelection
            self.diagnostics = report.diagnostics
            self.phase = .results
        }
    }

    func uninstall() {
        guard !app.isProtected else { return }
        let items = groups.items(in: selection)
        guard !items.isEmpty else { return }
        phase = .uninstalling
        Task {
            self.result = await Task.detached { TrashService.clean(items) }.value
            self.phase = .done
        }
    }

    private nonisolated static func findLeftovers(for app: AppEntry) async -> ScanReport {
        var diagnostics = ScanDiagnostics()
        guard !app.isProtected else {
            diagnostics.failure = app.protectedReason ?? "This app is protected."
            diagnostics.finish()
            return ScanReport(groups: [], diagnostics: diagnostics)
        }

        let fm = FileManager.default
        let lib = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        let appItem = ScanItem(url: app.url, name: app.url.lastPathComponent,
                               detail: app.url.deletingLastPathComponent().path, size: app.size)

        let launchAgents = lib.appendingPathComponent("LaunchAgents")
        var launchAgentEntries: [LaunchAgentEntry] = []
        do {
            launchAgentEntries = try fm.contentsOfDirectory(at: launchAgents, includingPropertiesForKeys: nil)
                .compactMap { Self.launchAgentEntry(at: $0, within: launchAgents) }
        } catch {
            if fm.fileExists(atPath: launchAgents.path) { diagnostics.noteSkipped(launchAgents, error) }
        }

        let located = Self.locateLeftovers(
            identity: UninstallerAppIdentity(bundleID: app.bundleID, displayName: app.name),
            libraryRoot: lib, launchAgents: launchAgentEntries
        )
        let measured = await ScanWork.map(located) { candidate -> (MeasuredLeftover?, ScanDiagnostics) in
            var diagnostics = ScanDiagnostics()
            guard FileManager.default.fileExists(atPath: candidate.url.path) else { return (nil, diagnostics) }
            diagnostics.noteScanned()
            let item = ScanItem(url: candidate.url, name: candidate.url.lastPathComponent,
                                detail: candidate.url.deletingLastPathComponent().path,
                                size: DiskScan.size(of: candidate.url, diagnostics: &diagnostics))
            return (MeasuredLeftover(item: item, confidence: candidate.confidence), diagnostics)
        }
        measured.forEach { diagnostics.absorb($0.1) }
        diagnostics.finish()
        return ScanReport(groups: Self.buildGroups(application: appItem, leftovers: measured.compactMap(\.0)),
                          diagnostics: diagnostics)
    }

    nonisolated static func launchAgentEntry(at url: URL, within root: URL) -> LaunchAgentEntry? {
        guard url.pathExtension == "plist", isStrictlyContained(url, in: root),
              let dict = try? SafePlistReader.readDictionary(at: url, requireStableSize: false) else {
            return nil
        }
        return LaunchAgentEntry(url: url, label: dict["Label"] as? String)
    }
}

enum LeftoverMatchConfidence: Int, Equatable, Hashable {
    case displayName
    case bundleIdentifier
}

struct UninstallerAppIdentity: Equatable {
    let bundleID: String
    let displayName: String
}

struct LeftoverCandidate: Equatable, Hashable {
    let url: URL
    let confidence: LeftoverMatchConfidence
}

struct LaunchAgentEntry: Equatable, Hashable {
    let url: URL
    let label: String?
}

struct MeasuredLeftover {
    let item: ScanItem
    let confidence: LeftoverMatchConfidence
}

extension LeftoversModel {
    nonisolated static let supportedLeftoverRoots = [
        "Application Support", "Caches", "Containers", "HTTPStorages", "Logs",
        "Preferences", "Saved Application State", "WebKit", "Group Containers"
    ]

    nonisolated static func locateLeftovers(
        identity: UninstallerAppIdentity,
        libraryRoot: URL,
        launchAgents: [LaunchAgentEntry]
    ) -> [LeftoverCandidate] {
        let bundleID = validatedBundleIdentifier(identity.bundleID)
        let displayName = validatedDisplayName(identity.displayName)
        var candidates: [LeftoverCandidate] = []

        for relativeRoot in supportedLeftoverRoots {
            let root = libraryRoot.appendingPathComponent(relativeRoot, isDirectory: true)
            let ext = fileExtension(for: relativeRoot)
            if let bundleID {
                appendCandidate(to: &candidates, root: root, leaf: bundleID, pathExtension: ext, confidence: .bundleIdentifier)
            }
            if let displayName {
                appendCandidate(to: &candidates, root: root, leaf: displayName, pathExtension: ext, confidence: .displayName)
            }
        }

        if let bundleID {
            let root = libraryRoot.appendingPathComponent("LaunchAgents", isDirectory: true)
            for entry in launchAgents where entry.url.pathExtension == "plist" && isStrictlyContained(entry.url, in: root) {
                let basename = entry.url.deletingPathExtension().lastPathComponent
                // Exact identity avoids selecting another app's helper agent.
                guard basename == bundleID || entry.label == bundleID else { continue }
                appendCandidate(to: &candidates, candidate: LeftoverCandidate(url: entry.url, confidence: .bundleIdentifier))
            }
        }
        return candidates
    }

    nonisolated static func buildGroups(application: ScanItem, leftovers: [MeasuredLeftover]) -> [ScanGroup] {
        var strongestByPath: [String: MeasuredLeftover] = [:]
        for leftover in leftovers {
            let key = leftover.item.id
            if let existing = strongestByPath[key], leftover.confidence.rawValue <= existing.confidence.rawValue { continue }
            strongestByPath[key] = leftover
        }

        let sorted = strongestByPath.values.sorted { $0.item.size > $1.item.size }
        let exact = sorted.filter { $0.confidence == .bundleIdentifier }.map(\.item)
        let possible = sorted.filter { $0.confidence == .displayName }.map(\.item)
        var groups = [ScanGroup(title: "Application", icon: "app.fill", tint: Module.uninstaller.tint,
                                items: [application], safeByDefault: true)]
        if !exact.isEmpty {
            groups.append(ScanGroup(title: "Leftover Files", icon: "doc.on.doc.fill",
                                    tint: Theme.warn, items: exact, safeByDefault: true))
        }
        if !possible.isEmpty {
            groups.append(ScanGroup(title: "Possible Leftovers", icon: "questionmark.folder.fill",
                                    tint: Theme.warn, items: possible, safeByDefault: false))
        }
        return groups
    }

    private nonisolated static func appendCandidate(
        to candidates: inout [LeftoverCandidate], root: URL, leaf: String,
        pathExtension: String?, confidence: LeftoverMatchConfidence
    ) {
        var url = root.appendingPathComponent(leaf, isDirectory: pathExtension == nil)
        if let pathExtension { url.appendPathExtension(pathExtension) }
        guard isStrictlyContained(url, in: root) else { return }
        appendCandidate(to: &candidates, candidate: LeftoverCandidate(url: url, confidence: confidence))
    }

    private nonisolated static func appendCandidate(to candidates: inout [LeftoverCandidate], candidate: LeftoverCandidate) {
        let key = candidate.url.standardizedFileURL.path
        guard let index = candidates.firstIndex(where: { $0.url.standardizedFileURL.path == key }) else {
            candidates.append(candidate)
            return
        }
        if candidate.confidence.rawValue > candidates[index].confidence.rawValue { candidates[index] = candidate }
    }

    private nonisolated static func fileExtension(for relativeRoot: String) -> String? {
        switch relativeRoot {
        case "Preferences": "plist"
        case "Saved Application State": "savedState"
        default: nil
        }
    }

    private nonisolated static func validatedBundleIdentifier(_ value: String) -> String? {
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !value.hasPrefix("."), !value.hasSuffix("."),
              value.unicodeScalars.allSatisfy({ [45, 46].contains($0.value) || (48...57).contains($0.value) || (65...90).contains($0.value) || (97...122).contains($0.value) }) else {
            return nil
        }
        return value
    }

    private nonisolated static func validatedDisplayName(_ value: String) -> String? {
        guard !value.isEmpty, value != ".", value != "..",
              !value.unicodeScalars.contains(where: { $0 == "/" || $0 == ":" || $0.value == 0 }) else { return nil }
        return value
    }

    private nonisolated static func isStrictlyContained(_ candidate: URL, in root: URL) -> Bool {
        func isDescendant(_ child: [String], of parent: [String]) -> Bool {
            child.count > parent.count && child.prefix(parent.count).elementsEqual(parent)
        }
        return isDescendant(candidate.standardizedFileURL.pathComponents, of: root.standardizedFileURL.pathComponents)
            && isDescendant(candidate.resolvingSymlinksInPath().standardizedFileURL.pathComponents,
                            of: root.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
    }
}
