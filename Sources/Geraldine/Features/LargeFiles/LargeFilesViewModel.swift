import SwiftUI
import AppKit

@MainActor
final class LargeFilesViewModel: ScanCleanupModel {
    @Published var root: URL = FileManager.default.homeDirectoryForCurrentUser
    @Published var minSizeMB: Double = 100

    var scannedCount: Int { diagnostics.scannedItems }
    var thresholdLabel: String {
        minSizeMB >= 1_000 ? "\(Int(minSizeMB / 1_000)) GB" : "\(Int(minSizeMB)) MB"
    }
    var emptyMessage: String {
        diagnostics.hasVisibleIssues
            ? "No files matched in the readable locations under \(root.path)."
            : "No files over \(thresholdLabel) or older large files were found under \(root.path)."
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = root
        if panel.runModal() == .OK, let url = panel.url { root = url }
    }

    func scan() {
        let root = self.root
        let minBytes = UInt64(minSizeMB * 1_000_000)
        let progress = "Reading \(root.lastPathComponent.isEmpty ? root.path : root.lastPathComponent) for files over \(thresholdLabel). Packages and hidden files stay out of scope."
        // Never pre-select user files.
        startScan(progress: progress, preselectSafeItems: false) { _ in
            Self.scan(root: root, minBytes: minBytes)
        }
    }

    nonisolated static func scan(root: URL, minBytes: UInt64) -> ScanReport {
        let fm = FileManager.default
        let now = Date()
        let cutoff = now.addingTimeInterval(-365 * 24 * 3600)
        // One formatter for the whole scan — building one per old file is needless work.
        let relativeFormatter = RelativeDateTimeFormatter()
        relativeFormatter.unitsStyle = .full
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey,
                                      .fileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey]
        var diagnostics = ScanDiagnostics()
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                     options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                     errorHandler: { skippedURL, error in
                                         diagnostics.noteSkipped(skippedURL, error)
                                         return true
                                     }) else {
            diagnostics.failure = "Geraldine could not open \(root.path)."
            diagnostics.finish(cancelled: Task.isCancelled)
            return ScanReport(groups: [], diagnostics: diagnostics)
        }

        var large: [ScanItem] = []
        var old: [ScanItem] = []
        while let url = en.nextObject() as? URL {
            if Task.isCancelled { break }
            diagnostics.noteScanned()
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            // The enumerator already prefetched the size keys; reuse them rather
            // than issuing a second resource lookup per file (DiskScan.fileSize order).
            let size = UInt64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
            let modified = v.contentModificationDate ?? Date()
            let detail = url.deletingLastPathComponent().path
            if size >= minBytes {
                large.append(ScanItem(url: url, detail: detail, size: size))
            } else if modified < cutoff && size > 5_000_000 {
                let changed = relativeFormatter.localizedString(for: modified, relativeTo: now)
                old.append(ScanItem(url: url,
                                    detail: "Last changed \(changed) · \(detail)",
                                    size: size))
            }
        }
        large.sort { $0.size > $1.size }; large = Array(large.prefix(400))
        old.sort { $0.size > $1.size };   old = Array(old.prefix(200))

        var groups: [ScanGroup] = []
        if !large.isEmpty {
            groups.append(ScanGroup(title: "Large Files", icon: "doc.fill",
                                    tint: Module.largeFiles.tint, items: large, safeByDefault: false))
        }
        if !old.isEmpty {
            groups.append(ScanGroup(title: "Old & Forgotten (1 Year+)", icon: "clock.fill",
                                    tint: Theme.warn, items: old, safeByDefault: false))
        }
        diagnostics.finish(cancelled: Task.isCancelled)
        return ScanReport(groups: groups, diagnostics: diagnostics)
    }
}
