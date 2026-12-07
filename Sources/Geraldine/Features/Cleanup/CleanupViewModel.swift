import SwiftUI

@MainActor
final class CleanupViewModel: ScanCleanupModel {
    var selectedIncludesTrash: Bool { selectedItems.contains { TrashService.isInTrash($0.url) } }
    var emptyMessage: String {
        diagnostics.hasVisibleIssues
            ? "Geraldine did not find removable items in the readable locations."
            : "Trash, caches, logs, and old installers look clear right now."
    }

    func scan() {
        startScan(progress: "Preparing The Scan", preselectSafeItems: true) { progress in
            await Self.buildGroups(progress: progress)
        }
    }

    // MARK: - Scanning (background)

    private struct Location: Sendable {
        let progress: String
        let title: String
        let icon: String
        let tint: Color
        let directory: String
        let safe: Bool
        var installersOnly = false
    }

    private nonisolated static let locations = [
        Location(progress: "Checking The Trash", title: "Trash Bin", icon: "trash.fill",
                 tint: Theme.bad, directory: ".Trash", safe: false),
        Location(progress: "Measuring User Caches", title: "User Caches", icon: "shippingbox.fill",
                 tint: Theme.accent2, directory: "Library/Caches", safe: true),
        Location(progress: "Reading Diagnostic Logs", title: "Logs", icon: "doc.text.fill",
                 tint: Theme.orange, directory: "Library/Logs", safe: true),
        Location(progress: "Looking For Old Installers", title: "Old Installers", icon: "arrow.down.app.fill",
                 tint: Theme.warn, directory: "Downloads", safe: false, installersOnly: true)
    ]

    /// The four locations are independent, so they are measured concurrently;
    /// progress still names them in order and groups keep their fixed order.
    nonisolated static func buildGroups(
        progress: @escaping @Sendable (String) async -> Void
    ) async -> ScanReport {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let measured = await ScanWork.map(locations, awaiting: { await progress(locations[$0].progress) }) {
            location -> (ScanGroup?, ScanDiagnostics) in
            var diagnostics = ScanDiagnostics()
            if Task.isCancelled { return (nil, diagnostics) }
            let items = DiskScan.children(of: home.appendingPathComponent(location.directory),
                                          diagnostics: &diagnostics)
                .filter { $0.size > 0 && (!location.installersOnly || isInstaller($0.url)) }
                .sorted { $0.size > $1.size }
                .map { ScanItem(url: $0.url, detail: $0.url.deletingLastPathComponent().lastPathComponent, size: $0.size) }
            guard !items.isEmpty else { return (nil, diagnostics) }
            return (ScanGroup(title: location.title, icon: location.icon, tint: location.tint,
                              items: items, safeByDefault: location.safe), diagnostics)
        }

        await progress("Preparing Your Review")
        var diagnostics = ScanDiagnostics()
        measured.forEach { diagnostics.absorb($0.1) }
        diagnostics.finish(cancelled: Task.isCancelled)
        return ScanReport(groups: measured.compactMap(\.0), diagnostics: diagnostics)
    }

    private nonisolated static func isInstaller(_ url: URL) -> Bool {
        ["dmg", "pkg"].contains(url.pathExtension.lowercased())
    }
}
