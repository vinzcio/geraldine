import Foundation
import GeraldineControl

enum ControlScanError: Error, LocalizedError {
    case pathNotFound(String), notADirectory(String), invalidMinimumSize

    var errorDescription: String? {
        switch self {
        case .pathNotFound(let path): "No folder exists at \(path)."
        case .notADirectory(let path): "\(path) is not a folder."
        case .invalidMinimumSize: "Minimum size must be positive whole megabytes representable in bytes."
        }
    }
}

struct ControlScanKey: Hashable, Sendable {
    let command: String
    let rootPath: String?
    let minSizeMB: Int?

    init(command: String, rootPath: String? = nil, minSizeMB: Int? = nil) {
        self.command = command; self.rootPath = rootPath; self.minSizeMB = minSizeMB
    }
}

/// Opt-in TTL scan cache with single-flight coalescing. Cancelling one waiter
/// cancels only its continuation; the underlying detached scan is cancelled only
/// when the last waiter leaves. Incomplete/failed scans are never cached.
@MainActor
final class ControlScanCache {
    struct Entry: Sendable {
        let output: ControlOutput
        let cachedAt: Date
    }

    @MainActor
    private final class Flight {
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Entry, Error>] = [:]
        var settled: Result<Entry, Error>?

        func settle(with result: Result<Entry, Error>) {
            guard settled == nil else { return }
            settled = result
            let pending = Array(waiters.values)
            waiters.removeAll()
            for waiter in pending { waiter.resume(with: result) }
        }

        func cancelWaiter(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }
    }

    private let maxEntries: Int
    private let now: @Sendable () -> Date
    private var sequence = 0
    private var entries: [ControlScanKey: (entry: Entry, seq: Int)] = [:]
    private var inFlight: [ControlScanKey: Flight] = [:]

    var count: Int { entries.count }

    init(maxEntries: Int = 32, now: @escaping @Sendable () -> Date = { Date() }) {
        self.maxEntries = maxEntries; self.now = now
    }

    func resolve(
        key: ControlScanKey, useCache: Bool, maxAge: TimeInterval?,
        execute: @escaping @Sendable () async throws -> ControlOutput
    ) async throws -> (entry: Entry, cached: Bool) {
        if useCache, let existing = entries[key]?.entry,
           maxAge.map({ now().timeIntervalSince(existing.cachedAt) <= $0 }) ?? true {
            return (existing, true)
        }
        try Task.checkCancellation()
        let flight: Flight
        let isLeader: Bool
        if let active = inFlight[key], active.settled == nil {
            flight = active
            isLeader = false
        } else {
            let fresh = Flight()
            inFlight[key] = fresh
            flight = fresh
            isLeader = true
        }
        let waiterID = UUID()
        let clock = now
        let entry: Entry = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Entry, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if isLeader, flight.waiters.isEmpty {
                        flight.settled = .failure(CancellationError())
                        if inFlight[key] === flight { inFlight[key] = nil }
                    }
                    return
                }
                if let settled = flight.settled { continuation.resume(with: settled); return }
                flight.waiters[waiterID] = continuation
                if isLeader {
                    flight.task = Task.detached(priority: .userInitiated) { [weak self] in
                        let result: Result<Entry, Error>
                        do { result = .success(Entry(output: try await execute(), cachedAt: clock())) }
                        catch { result = .failure(error) }
                        let cache = self
                        await MainActor.run {
                            flight.settle(with: result) // Always settles, even if cache deallocated.
                            guard let cache, cache.inFlight[key] === flight else { return }
                            cache.inFlight[key] = nil
                            if case .success(let entry) = result, Self.isCacheable(entry.output.result) {
                                cache.store(entry, for: key)
                            }
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                flight.cancelWaiter(waiterID)
                if flight.waiters.isEmpty, flight.settled == nil {
                    flight.settled = .failure(CancellationError())
                    flight.task?.cancel()
                    if self?.inFlight[key] === flight { self?.inFlight[key] = nil }
                }
            }
        }
        return (entry, false)
    }

    static func isCacheable(_ result: JSONValue) -> Bool {
        guard let diagnostics = result["diagnostics"]?.objectValue else { return true }
        if diagnostics["cancelled"] == .bool(true) { return false }
        if let failure = diagnostics["failure"], failure != .null { return false }
        return true
    }

    private func store(_ entry: Entry, for key: ControlScanKey) {
        guard maxEntries > 0 else { return }
        sequence += 1
        entries[key] = (entry, sequence)
        while entries.count > maxEntries {
            guard let oldest = entries.min(by: { ($0.value.entry.cachedAt, $0.value.seq) < ($1.value.entry.cachedAt, $1.value.seq) })?.key else { break }
            entries.removeValue(forKey: oldest)
        }
    }
}

/// Read-only scans for the control surface. Heavy scans execute and render JSON
/// on a detached task so only the finished `ControlOutput` crosses back to MainActor.
@MainActor
enum ControlScans {
    static func run(_ request: ControlRequest, cache: ControlScanCache? = nil) async throws -> ControlOutput {
        let maxAge = request.options["maxAge"].flatMap(ControlRequestValidation.positiveSeconds)
        let useCache = request.options["cached"] == "true" || maxAge != nil
        let (key, rootOverride, work) = try prepare(request)
        if let cache {
            let (entry, cached) = try await cache.resolve(key: key, useCache: useCache, maxAge: maxAge, execute: work)
            return decorate(entry, cached: cached, rootOverride: rootOverride)
        }
        let task = Task.detached(priority: .userInitiated, operation: work)
        let output = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        return decorate(ControlScanCache.Entry(output: output, cachedAt: Date()), cached: false, rootOverride: rootOverride)
    }

    private static func prepare(_ request: ControlRequest) throws -> (ControlScanKey, String?, @Sendable () async throws -> ControlOutput) {
        switch request.command {
        case "cleanup":
            return (ControlScanKey(command: "cleanup"), nil, {
                ControlScanReport.report(await CleanupViewModel.buildGroups { _ in }).output(title: "Cleanup scan")
            })
        case "privacy":
            return (ControlScanKey(command: "privacy"), nil, {
                ControlScanReport.report(await PrivacyViewModel.buildGroupsConcurrently()).output(title: "Privacy scan")
            })
        case "large-files":
            // Validate size and folder existence before any cache lookup.
            let megabytes = request.options["minSizeMB"].flatMap(Int.init) ?? 100
            guard let minBytes = ControlRequestValidation.largeFileMinimumBytes(megabytes: megabytes) else {
                throw ControlScanError.invalidMinimumSize
            }
            let root = request.options["path"].map(expand) ?? FileManager.default.homeDirectoryForCurrentUser
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
                throw ControlScanError.pathNotFound(root.path)
            }
            guard isDirectory.boolValue else { throw ControlScanError.notADirectory(root.path) }
            let key = ControlScanKey(command: "large-files", rootPath: root.standardizedFileURL.path, minSizeMB: megabytes)
            return (key, root.path, {
                var report = ControlScanReport.report(LargeFilesViewModel.scan(root: root, minBytes: minBytes))
                report.scannedItems = report.diagnostics.scannedItems
                report.extra = ["root": .string(root.path), "minSizeMB": .int(megabytes)]
                return report.output(title: "Large and old files")
            })
        case "storage":
            return (ControlScanKey(command: "storage"), nil, { try await storage() })
        case "smart-care":
            return (ControlScanKey(command: "smart-care"), nil, { await smartCare() })
        case "uninstaller":
            return (ControlScanKey(command: "uninstaller"), nil, { appList(await UninstallerViewModel.discoverConcurrently()) })
        default:
            let sources = loginItemSources()
            return (ControlScanKey(command: request.command), nil, { loginItems(sources: sources) })
        }
    }

    private static func decorate(_ entry: ControlScanCache.Entry, cached: Bool, rootOverride: String?) -> ControlOutput {
        let iso = ControlFormat.iso(entry.cachedAt)
        var output = entry.output
        if case .object(var object) = output.result {
            if let rootOverride { object["root"] = .string(rootOverride) }
            object["cached"] = .bool(cached)
            object["cachedAt"] = .string(iso)
            output.result = .object(object)
        }
        if cached { output.text.append("Cached result from \(iso).") }
        return output
    }

    private static func storage() async throws -> ControlOutput {
        guard let measurement = await StorageViewModel.measureForControl() else {
            throw ControlScanError.pathNotFound("the startup volume")
        }
        let total = ControlJSON.uint64(measurement.capacity.total)
        let free = ControlJSON.uint64(measurement.capacity.free)
        let used = total >= free ? total - free : 0
        let usedPercent = total > 0 ? Double(used) / Double(total) * 100 : 0
        let categories = measurement.categories.map {
            (label: $0.label, detail: $0.detail, bytes: ControlJSON.uint64($0.value),
             confidence: $0.confidence == .measured ? "measured" : "estimated")
        }
        let result = JSONValue.object([
            "capacity": .object(["totalBytes": ControlJSON.bytes(total), "usedBytes": ControlJSON.bytes(used),
                                 "freeBytes": ControlJSON.bytes(free), "usedPercent": ControlJSON.number(usedPercent)]),
            "categories": .array(categories.map {
                .object(["label": .string($0.label), "detail": .string($0.detail),
                         "bytes": ControlJSON.bytes($0.bytes), "confidence": .string($0.confidence)])
            })
        ])
        let lines = ["Startup volume: \(Fmt.size(total)) total, \(Fmt.size(free)) free (\(Int(usedPercent.rounded()))% used)."]
            + categories.map { "  \($0.label) — \(Fmt.size($0.bytes)) (\($0.confidence))" }
            + ["Read-only measurement. Nothing was deleted or moved."]
        return ControlOutput(result: result, text: lines)
    }

    private static func smartCare() async -> ControlOutput {
        let monitor = AppState.shared.monitor
        let diskTotal = monitor.diskTotal, diskFree = max(0, diskTotal - monitor.diskUsed), memoryFraction = monitor.memoryFraction
        let extras = await SmartCareViewModel.gather()
        let evaluation = SmartCareViewModel.evaluate(diskFraction: monitor.diskFraction, memFraction: memoryFraction,
                                                     diskTotal: diskTotal, diskFree: diskFree, extras: extras)
        let total = ControlJSON.uint64(diskTotal), free = ControlJSON.uint64(diskFree)
        let result = JSONValue.object([
            "score": .int(evaluation.score),
            "findings": .array(evaluation.findings.map {
                .object(["title": .string($0.title), "detail": .string($0.detail), "scope": .string($0.scope),
                         "confidence": .string(String(describing: $0.confidence)), "severity": .string(String(describing: $0.severity)),
                         "actionable": .bool($0.isActionable), "module": ControlJSON.string($0.module?.rawValue),
                         "actionTitle": ControlJSON.string($0.actionTitle)])
            }),
            "vitals": .object([
                "diskFreeBytes": ControlJSON.bytes(free), "diskTotalBytes": ControlJSON.bytes(total),
                "diskUsedPercent": ControlJSON.number(total > 0 ? Double(total - free) / Double(total) * 100 : 0),
                "memoryUsedPercent": ControlJSON.number(memoryFraction * 100),
                "reviewableJunkBytes": ControlJSON.bytes(extras.junk), "userLaunchAgents": .int(extras.startupItems)
            ])
        ])
        let lines = ["Mac health: \(evaluation.score)/100"]
            + evaluation.findings.map { "  [\(String(describing: $0.severity).uppercased())] \($0.title) — \($0.detail)" }
            + ["Read-only check. Open the named module to review any action."]
        return ControlOutput(result: result, text: lines)
    }

    private nonisolated static func appList(_ found: UninstallerDiscovery) -> ControlOutput {
        let apps = found.apps
        let totalBytes = apps.reduce(UInt64(0)) { $0 + $1.size }
        let result = JSONValue.object([
            "apps": .array(apps.map {
                .object(["name": .string($0.name), "bundleID": .string($0.bundleID), "version": .string($0.version),
                         "bytes": ControlJSON.bytes($0.size), "path": .string($0.url.path),
                         "protected": .bool($0.protectedReason != nil), "protectedReason": ControlJSON.string($0.protectedReason)])
            }),
            "count": .int(apps.count), "scannedItems": .int(found.diagnostics.scannedItems),
            "diagnostics": ControlScanReport.diagnostics(found.diagnostics, complete: false), "totalBytes": ControlJSON.bytes(totalBytes)
        ])
        var lines = ["\(apps.count) applications, \(Fmt.size(totalBytes)) total."]
            + apps.prefix(20).map { "  \($0.name) — \(Fmt.size($0.size))" + ($0.protectedReason.map { " (protected: \($0))" } ?? "") }
        if apps.count > 20 { lines.append("  …and \(apps.count - 20) more; use --json for the full list.") }
        let skipped = found.diagnostics.skippedTotal
        if skipped > 0 { lines.append("Skipped \(skipped) unreadable path\(skipped == 1 ? "" : "s").") }
        lines.append("Read-only list. Nothing was uninstalled.")
        return ControlOutput(result: result, text: lines)
    }

    private static func loginItemSources() -> [LoginItemsScanSource] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            LoginItemsScanSource(directory: home.appendingPathComponent("Library/LaunchAgents"), scope: .user, enabled: true),
            LoginItemsScanSource(directory: home.appendingPathComponent("Library/Application Support/Geraldine/DisabledLaunchAgents"), scope: .user, enabled: false),
            LoginItemsScanSource(directory: URL(fileURLWithPath: "/Library/LaunchAgents"), scope: .global, enabled: true),
            LoginItemsScanSource(directory: URL(fileURLWithPath: "/Library/LaunchDaemons"), scope: .daemon, enabled: true)
        ]
    }

    private nonisolated static func loginItems(sources: [LoginItemsScanSource]) -> ControlOutput {
        let scan = LoginItemsViewModel.scan(sources: sources)
        let items = scan.items
        let result = JSONValue.object([
            "items": .array(items.map {
                .object(["label": .string($0.label), "name": .string($0.displayName), "program": .string($0.program),
                         "plistPath": .string($0.plistURL.path), "scope": .string($0.scope.rawValue),
                         "enabled": .bool($0.enabled), "editable": .bool($0.editable)])
            }),
            "count": .int(items.count), "diagnostics": ControlScanReport.diagnostics(scan.diagnostics, complete: false)
        ])
        var lines = ["\(items.count) launch items."]
            + items.prefix(25).map { "  [\($0.enabled ? "on" : "off")] \($0.displayName) — \($0.label) (\($0.scope.rawValue))" }
        if items.count > 25 { lines.append("  …and \(items.count - 25) more; use --json for the full list.") }
        lines.append("Read-only list. No launchd state was changed.")
        return ControlOutput(result: result, text: lines)
    }

    private static func expand(_ path: String) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))) }
        return URL(fileURLWithPath: path)
    }
}
