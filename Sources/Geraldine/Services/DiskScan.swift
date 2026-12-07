import CThermal
import Foundation

struct ScanIssue: Identifiable, Hashable {
    let path: String
    let message: String

    var id: String { "\(path)|\(message)" }

    init(url: URL, error: Error) {
        path = url.path
        message = (error as NSError).localizedDescription
    }

    init(path: String, message: String) {
        self.path = path
        self.message = message
    }
}

struct ScanDiagnostics: Hashable {
    var scannedItems = 0
    var skipped: [ScanIssue] = []
    /// Total skips, including those beyond the capped `skipped` sample list.
    var skippedTotal = 0
    var failure: String?
    var cancelled = false
    var finishedAt: Date?

    static let empty = ScanDiagnostics()

    /// How many skipped paths are kept as samples; `skippedTotal` counts the rest.
    static let maxSkippedSamples = 25

    static func cancelledScan() -> ScanDiagnostics {
        var diagnostics = ScanDiagnostics()
        diagnostics.finish(cancelled: true)
        return diagnostics
    }

    var hasVisibleIssues: Bool {
        cancelled || failure != nil || !skipped.isEmpty
    }

    mutating func noteScanned() {
        scannedItems += 1
    }

    mutating func noteSkipped(_ url: URL, _ error: Error) {
        noteSkipped(url.path, message: (error as NSError).localizedDescription)
    }

    mutating func noteSkipped(_ path: String, message: String) {
        skippedTotal += 1
        guard skipped.count < Self.maxSkippedSamples else { return }
        skipped.append(ScanIssue(path: path, message: message))
    }

    /// Folds a sub-scan into this one in sequential order, preserving the
    /// capped `skipped` sample list.
    mutating func absorb(_ other: ScanDiagnostics) {
        scannedItems += other.scannedItems
        skippedTotal += other.skippedTotal
        skipped.append(contentsOf: other.skipped.prefix(max(0, Self.maxSkippedSamples - skipped.count)))
    }

    mutating func finish(cancelled: Bool = false) {
        self.cancelled = cancelled
        finishedAt = Date()
    }
}

enum DiskScan {
    private static let sizeKeys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
    private static let walkKeys: Set<URLResourceKey> = sizeKeys.union([.isRegularFileKey, .isDirectoryKey, .isPackageKey])

    /// Allocated size of a single file (falls back through size keys).
    static func fileSize(_ url: URL) -> UInt64 {
        allocatedSize(try? url.resourceValues(forKeys: sizeKeys))
    }

    private static func allocatedSize(_ v: URLResourceValues?) -> UInt64 {
        UInt64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? v?.fileSize ?? 0)
    }

    /// Recursively sums sizes under a URL. Package contents (.app bundles etc.)
    /// are skipped unless `includingPackageContents` is set.
    static func size(of url: URL, includingPackageContents: Bool = false) -> UInt64 {
        var diagnostics = ScanDiagnostics()
        return size(of: url, includingPackageContents: includingPackageContents, diagnostics: &diagnostics)
    }

    /// Top-level subfolders are walked concurrently (bounded by GCD's pool);
    /// their counts and skips merge back in listing order.
    static func size(of url: URL, includingPackageContents: Bool = false,
                     diagnostics: inout ScanDiagnostics) -> UInt64 {
        withCancellationProbe { isCancelled in
            measure(url, includingPackageContents: includingPackageContents,
                    diagnostics: &diagnostics, isCancelled: isCancelled)
        }
    }

    private static func measure(_ url: URL, includingPackageContents: Bool,
                                diagnostics: inout ScanDiagnostics, isCancelled: () -> Bool) -> UInt64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        guard isDir.boolValue else { return fileSize(url) }

        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: Array(walkKeys), options: [])
        } catch {
            diagnostics.noteSkipped(url, error)
            return 0
        }
        var total: UInt64 = 0
        var folders: [URL] = []
        for entry in entries {
            if isCancelled() { break }
            diagnostics.noteScanned()
            let values = try? entry.resourceValues(forKeys: walkKeys)
            if values?.isRegularFile == true { total += allocatedSize(values) }
            if values?.isDirectory == true && (includingPackageContents || values?.isPackage != true) {
                folders.append(entry)
            }
        }
        guard !isCancelled() else { return total }
        let walks = concurrentMap(folders) { folder in
            walk(folder, includingPackageContents: includingPackageContents, isCancelled: isCancelled)
        }
        for result in walks {
            total += result.bytes
            diagnostics.absorb(result.diagnostics)
        }
        return total
    }

    private struct Walk: Sendable {
        var bytes: UInt64 = 0
        var diagnostics = ScanDiagnostics()
    }

    private final class BulkWalkContext {
        let isCancelled: () -> Bool
        var diagnostics = ScanDiagnostics()

        init(isCancelled: @escaping () -> Bool) {
            self.isCancelled = isCancelled
        }
    }

    private static let bulkCancelCallback: disk_walk_cancel_fn = { raw in
        guard let raw else { return false }
        return Unmanaged<BulkWalkContext>.fromOpaque(raw).takeUnretainedValue().isCancelled()
    }

    private static let bulkShouldDescendCallback: disk_walk_should_descend_fn = { path, _ in
        guard let path else { return true }
        let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        return (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage != true
    }

    private static let bulkSkipCallback: disk_walk_skip_fn = { path, err, raw in
        guard let path, let raw else { return }
        let context = Unmanaged<BulkWalkContext>.fromOpaque(raw).takeUnretainedValue()
        if context.diagnostics.skipped.count >= ScanDiagnostics.maxSkippedSamples {
            context.diagnostics.skippedTotal += 1
            return
        }
        let message = NSError(domain: NSPOSIXErrorDomain, code: Int(err)).localizedDescription
        context.diagnostics.noteSkipped(String(cString: path), message: message)
    }

    private static func walk(_ folder: URL, includingPackageContents: Bool,
                             isCancelled: () -> Bool) -> Walk {
        if let fast = walkBulk(folder, includingPackageContents: includingPackageContents, isCancelled: isCancelled) {
            return fast
        }
        return walkEnumerator(folder, includingPackageContents: includingPackageContents, isCancelled: isCancelled)
    }

    private static func walkBulk(_ folder: URL, includingPackageContents: Bool,
                                 isCancelled: () -> Bool) -> Walk? {
        withoutActuallyEscaping(isCancelled) { escapingCancel in
            let context = BulkWalkContext(isCancelled: escapingCancel)
            var stats = disk_walk_stats()
            let supported = folder.path.withCString { cPath in
                disk_walk_directory(
                    cPath,
                    includingPackageContents,
                    bulkCancelCallback,
                    includingPackageContents ? nil : bulkShouldDescendCallback,
                    bulkSkipCallback,
                    Unmanaged.passUnretained(context).toOpaque(),
                    &stats
                )
            }
            guard supported else { return nil }
            context.diagnostics.scannedItems += Int(clamping: stats.scanned)
            return Walk(bytes: stats.bytes, diagnostics: context.diagnostics)
        }
    }

    private static func walkEnumerator(_ folder: URL, includingPackageContents: Bool,
                                       isCancelled: () -> Bool) -> Walk {
        var skipped = ScanDiagnostics()
        var result = Walk()
        guard let en = FileManager().enumerator(
            at: folder, includingPropertiesForKeys: Array(walkKeys),
            options: includingPackageContents ? [] : [.skipsPackageDescendants],
            errorHandler: { skippedURL, error in
                skipped.noteSkipped(skippedURL, error)
                return true
            }) else {
            result.diagnostics.noteSkipped(folder.path, message: "Could not read this folder.")
            return result
        }
        for case let child as URL in en {
            if isCancelled() { break }
            result.diagnostics.noteScanned()
            let values = try? child.resourceValues(forKeys: walkKeys)
            if values?.isRegularFile == true { result.bytes += allocatedSize(values) }
        }
        result.diagnostics.absorb(skipped)
        return result
    }

    /// Top-level children of a directory paired with their recursive sizes.
    static func children(of dir: URL) -> [(url: URL, size: UInt64)] {
        var diagnostics = ScanDiagnostics()
        return children(of: dir, diagnostics: &diagnostics)
    }

    /// Children are measured concurrently; results and diagnostics keep listing order.
    static func children(of dir: URL, diagnostics: inout ScanDiagnostics) -> [(url: URL, size: UInt64)] {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        } catch {
            diagnostics.noteSkipped(dir, error)
            return []
        }
        let sized = withCancellationProbe { isCancelled in
            concurrentMap(entries) { entry -> (UInt64, ScanDiagnostics) in
                var own = ScanDiagnostics()
                let bytes = measure(entry, includingPackageContents: false, diagnostics: &own, isCancelled: isCancelled)
                return (bytes, own)
            }
        }
        return zip(entries, sized).map { entry, result in
            diagnostics.noteScanned()
            diagnostics.absorb(result.1)
            return (url: entry, size: result.0)
        }
    }

    private static func concurrentMap<T, R>(_ items: [T], _ transform: (T) -> R) -> [R] {
        guard items.count > 1 else { return items.map(transform) }
        var results = [R?](repeating: nil, count: items.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: items.count) { index in
            let value = transform(items[index])
            lock.withLock { results[index] = value }
        }
        return results.map { $0! }
    }

    /// `Task.isCancelled` reads the current task, which GCD worker threads do
    /// not have; capture the caller's task so workers observe its cancellation.
    private static func withCancellationProbe<R>(_ body: (() -> Bool) -> R) -> R {
        withUnsafeCurrentTask { task in
            body { task?.isCancelled ?? false }
        }
    }
}
