import SwiftUI

enum BrowserIdentity: String, CaseIterable, Identifiable {
    case safari = "Safari"
    case chrome = "Chrome"
    case brave = "Brave"
    case edge = "Edge"
    case firefox = "Firefox"

    var id: String { rawValue }

    var applicationURL: URL? {
        let paths: [String] = switch self {
        case .safari: ["/System/Applications/Safari.app", "/Applications/Safari.app"]
        case .chrome: ["/Applications/Google Chrome.app"]
        case .brave: ["/Applications/Brave Browser.app"]
        case .edge: ["/Applications/Microsoft Edge.app"]
        case .firefox: ["/Applications/Firefox.app"]
        }
        return paths.lazy.map(URL.init(fileURLWithPath:)).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func applicationURL(for browser: String) -> URL? {
        allCases.first { $0.rawValue == browser }?.applicationURL
    }
}

@MainActor
final class PrivacyViewModel: ScanCleanupModel {
    var emptyMessage: String {
        diagnostics.hasVisibleIssues
            ? "No removable browser data was found in the locations Geraldine could read."
            : "Browser caches, cookies, and history look clear right now."
    }
    var selectedIncludesCookiesOrHistory: Bool {
        groups.contains { group in
            (group.title.contains("Cookies") || group.title.contains("History"))
                && group.items.contains { selection.contains($0.id) }
        }
    }

    func scan() {
        startScan(progress: "Checking Safari, Chromium browsers, and Firefox profiles.", preselectSafeItems: true) { _ in
            await Self.buildGroupsConcurrently()
        }
    }

    private enum Category: String, Sendable { case cache = "Cache", cookies = "Cookies", history = "History" }
    private struct Probe: Sendable { let browser: String; let category: Category; let url: URL }

    /// Shared by the app and control surface: measures locations concurrently and reassembles in order.
    nonisolated static func buildGroupsConcurrently() async -> ScanReport {
        let plan = probePlan()
        return assemble(await ScanWork.map(plan.probes) { measure($0) }, planDiagnostics: plan.diagnostics)
    }

    private nonisolated static func probePlan() -> (probes: [Probe], diagnostics: ScanDiagnostics) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let caches = home.appendingPathComponent("Library/Caches")
        let support = home.appendingPathComponent("Library/Application Support")
        var diagnostics = ScanDiagnostics()

        var probes = [
            Probe(browser: "Safari", category: .cache, url: caches.appendingPathComponent("com.apple.Safari")),
            Probe(browser: "Safari", category: .history, url: home.appendingPathComponent("Library/Safari/History.db"))
        ]

        let chromium = [
            ("Chrome", "Google/Chrome"),
            ("Brave", "BraveSoftware/Brave-Browser"),
            ("Edge", "Microsoft Edge")
        ]
        for (name, rel) in chromium {
            let def = support.appendingPathComponent("\(rel)/Default")
            probes += [
                Probe(browser: name, category: .cache, url: caches.appendingPathComponent(rel)),
                Probe(browser: name, category: .cookies, url: def.appendingPathComponent("Cookies")),
                Probe(browser: name, category: .history, url: def.appendingPathComponent("History"))
            ]
        }

        let ffProfiles = support.appendingPathComponent("Firefox/Profiles")
        if fm.fileExists(atPath: ffProfiles.path) {
            do {
                for p in try fm.contentsOfDirectory(at: ffProfiles, includingPropertiesForKeys: nil) {
                    if Task.isCancelled { break }
                    probes += [
                        Probe(browser: "Firefox", category: .cache,
                              url: caches.appendingPathComponent("Firefox/Profiles/\(p.lastPathComponent)")),
                        Probe(browser: "Firefox", category: .cookies, url: p.appendingPathComponent("cookies.sqlite")),
                        Probe(browser: "Firefox", category: .history, url: p.appendingPathComponent("places.sqlite"))
                    ]
                }
            } catch {
                diagnostics.noteSkipped(ffProfiles, error)
            }
        }
        return (probes, diagnostics)
    }

    private nonisolated static func measure(_ probe: Probe) -> (Category, ScanItem?, ScanDiagnostics) {
        var diagnostics = ScanDiagnostics()
        guard !Task.isCancelled, FileManager.default.fileExists(atPath: probe.url.path) else {
            return (probe.category, nil, diagnostics)
        }
        let size = DiskScan.size(of: probe.url, diagnostics: &diagnostics)
        diagnostics.noteScanned()
        let item = ScanItem(url: probe.url, name: probe.browser, detail: probe.category.rawValue, size: size,
                            identityURL: BrowserIdentity.applicationURL(for: probe.browser))
        return (probe.category, item, diagnostics)
    }

    private nonisolated static func assemble(_ measured: [(Category, ScanItem?, ScanDiagnostics)],
                                             planDiagnostics: ScanDiagnostics) -> ScanReport {
        var diagnostics = ScanDiagnostics()
        measured.forEach { diagnostics.absorb($0.2) }
        diagnostics.absorb(planDiagnostics)

        func items(_ category: Category) -> [ScanItem] {
            measured.filter { $0.0 == category }.compactMap(\.1).sorted { $0.size > $1.size }
        }
        let groups = [
            ScanGroup(title: "Browser Caches", icon: "shippingbox.fill", tint: Theme.accent2,
                      items: items(.cache), safeByDefault: true),
            ScanGroup(title: "Cookies (Logs You Out)", icon: "circle.grid.cross.fill", tint: Theme.warn,
                      items: items(.cookies), safeByDefault: false),
            ScanGroup(title: "Browsing History", icon: "clock.arrow.circlepath", tint: Module.privacy.tint,
                      items: items(.history), safeByDefault: false)
        ].filter { !$0.items.isEmpty }
        diagnostics.finish(cancelled: Task.isCancelled)
        return ScanReport(groups: groups, diagnostics: diagnostics)
    }
}
