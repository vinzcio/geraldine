import SwiftUI

enum BrowserIdentity: String, CaseIterable, Identifiable {
    case safari = "Safari"
    case chrome = "Chrome"
    case brave = "Brave"
    case edge = "Edge"
    case firefox = "Firefox"

    var id: String { rawValue }

    var applicationURL: URL? {
        let names: [String]
        switch self {
        case .safari: names = ["/System/Applications/Safari.app", "/Applications/Safari.app"]
        case .chrome: names = ["/Applications/Google Chrome.app"]
        case .brave: names = ["/Applications/Brave Browser.app"]
        case .edge: names = ["/Applications/Microsoft Edge.app"]
        case .firefox: names = ["/Applications/Firefox.app"]
        }
        let fm = FileManager.default
        return names.lazy.map { URL(fileURLWithPath: $0) }
            .first { fm.fileExists(atPath: $0.path) }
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
        startScan(progress: "Checking Safari, Chromium browsers, and Firefox profiles.",
                  preselectSafeItems: true) { _ in
            await Self.buildGroupsConcurrently()
        }
    }

    private enum Category: String, Sendable { case cache = "Cache", cookies = "Cookies", history = "History" }

    private struct Probe: Sendable {
        let browser: String
        let category: Category
        let url: URL
    }

    /// Sequential pass for the terminal surface, which calls this synchronously.
    nonisolated static func buildGroups() -> ScanReport {
        let plan = probePlan()
        return assemble(plan.probes.map(measure), planDiagnostics: plan.diagnostics)
    }

    /// The in-app pass measures every browser location concurrently; results
    /// and diagnostics are reassembled in the same order as `buildGroups()`.
    nonisolated static func buildGroupsConcurrently() async -> ScanReport {
        let plan = probePlan()
        return assemble(await ScanWork.map(plan.probes, measure), planDiagnostics: plan.diagnostics)
    }

    private nonisolated static func probePlan() -> (probes: [Probe], diagnostics: ScanDiagnostics) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let caches = home.appendingPathComponent("Library/Caches")
        let support = home.appendingPathComponent("Library/Application Support")
        var diagnostics = ScanDiagnostics()

        // Safari
        var probes = [
            Probe(browser: "Safari", category: .cache, url: caches.appendingPathComponent("com.apple.Safari")),
            Probe(browser: "Safari", category: .history,
                  url: home.appendingPathComponent("Library/Safari/History.db"))
        ]

        // Chromium-family
        let chromium: [(String, String, String)] = [
            ("Chrome", "Google/Chrome", "Google/Chrome"),
            ("Brave", "BraveSoftware/Brave-Browser", "BraveSoftware/Brave-Browser"),
            ("Edge", "Microsoft Edge", "Microsoft Edge")
        ]
        for (name, cacheRel, supRel) in chromium {
            let def = support.appendingPathComponent("\(supRel)/Default")
            probes += [
                Probe(browser: name, category: .cache, url: caches.appendingPathComponent(cacheRel)),
                Probe(browser: name, category: .cookies, url: def.appendingPathComponent("Cookies")),
                Probe(browser: name, category: .history, url: def.appendingPathComponent("History"))
            ]
        }

        // Firefox (profile folders have random names). A listing failure is
        // recorded here; since it then yields no Firefox probes, appending it
        // after every probe keeps the sequential diagnostic order.
        let ffProfiles = support.appendingPathComponent("Firefox/Profiles")
        if fm.fileExists(atPath: ffProfiles.path) {
            do {
                let profiles = try fm.contentsOfDirectory(at: ffProfiles, includingPropertiesForKeys: nil)
                for p in profiles {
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
