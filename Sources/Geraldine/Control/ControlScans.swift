import Foundation
import GeraldineControl

enum ControlScanError: Error, LocalizedError {
    case pathNotFound(String)
    case notADirectory(String)
    case invalidMinimumSize

    var errorDescription: String? {
        switch self {
        case .pathNotFound(let path): return "No folder exists at \(path)."
        case .notADirectory(let path): return "\(path) is not a folder."
        case .invalidMinimumSize: return "Minimum size must be positive whole megabytes representable in bytes."
        }
    }
}

/// Read-only scans for the control surface. Every scan runs on a detached task
/// and renders its JSON and summary there, so only the small finished
/// `ControlOutput` crosses back to the main actor. Cleanup, Privacy,
/// Uninstaller, Storage and Smart Care share the in-app concurrent measurement
/// paths, which reassemble results and diagnostics in sequential order.
@MainActor
enum ControlScans {
    /// Runs the scan named by an already-validated request.
    static func run(_ request: ControlRequest) async throws -> ControlOutput {
        switch request.command {
        case "cleanup":
            return await detached {
                ControlScanReport.report(await CleanupViewModel.buildGroups { _ in }).output(title: "Cleanup scan")
            }
        case "privacy":
            return await detached {
                ControlScanReport.report(await PrivacyViewModel.buildGroupsConcurrently()).output(title: "Privacy scan")
            }
        case "large-files":
            return try await largeFiles(path: request.options["path"], minSizeMB: request.options["minSizeMB"].flatMap(Int.init))
        case "storage":
            return try await storage()
        case "smart-care":
            return await smartCare()
        case "uninstaller":
            return await detached { appList(await UninstallerViewModel.discoverConcurrently()) }
        default:
            return await loginItems()
        }
    }

    private static func detached(_ work: @escaping @Sendable () async -> ControlOutput) async -> ControlOutput {
        await Task.detached(priority: .userInitiated, operation: work).value
    }

    private static func largeFiles(path: String?, minSizeMB: Int?) async throws -> ControlOutput {
        let megabytes = minSizeMB ?? 100
        guard let minBytes = ControlRequestValidation.largeFileMinimumBytes(megabytes: megabytes) else {
            throw ControlScanError.invalidMinimumSize
        }
        let root = path.map(expand) ?? FileManager.default.homeDirectoryForCurrentUser
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            throw ControlScanError.pathNotFound(root.path)
        }
        guard isDirectory.boolValue else { throw ControlScanError.notADirectory(root.path) }
        return await detached {
            var report = ControlScanReport.report(LargeFilesViewModel.scan(root: root, minBytes: minBytes))
            report.scannedItems = report.diagnostics.scannedItems
            report.extra = ["root": .string(root.path), "minSizeMB": .int(megabytes)]
            return report.output(title: "Large and old files")
        }
    }

    private static func storage() async throws -> ControlOutput {
        guard let measurement = await StorageViewModel.measureForControl() else {
            throw ControlScanError.pathNotFound("the startup volume")
        }
        let total = ControlJSON.uint64(measurement.capacity.total)
        let free = ControlJSON.uint64(measurement.capacity.free)
        let used = total >= free ? total - free : 0
        let usedPercent = total > 0 ? Double(used) / Double(total) * 100 : 0
        let categories = measurement.categories.map { category in
            (label: category.label, detail: category.detail, bytes: ControlJSON.uint64(category.value),
             confidence: category.confidence == .measured ? "measured" : "estimated")
        }
        let result = JSONValue.object([
            "capacity": .object([
                "totalBytes": ControlJSON.bytes(total),
                "usedBytes": ControlJSON.bytes(used),
                "freeBytes": ControlJSON.bytes(free),
                "usedPercent": ControlJSON.number(usedPercent)
            ]),
            "categories": .array(categories.map { entry in
                .object([
                    "label": .string(entry.label),
                    "detail": .string(entry.detail),
                    "bytes": ControlJSON.bytes(entry.bytes),
                    "confidence": .string(entry.confidence)
                ])
            })
        ])
        var lines = ["Startup volume: \(Fmt.size(total)) total, \(Fmt.size(free)) free (\(Int(usedPercent.rounded()))% used)."]
        lines += categories.map { "  \($0.label) — \(Fmt.size($0.bytes)) (\($0.confidence))" }
        lines.append("Read-only measurement. Nothing was deleted or moved.")
        return ControlOutput(result: result, text: lines)
    }

    /// Vitals come from the live monitor on the main actor; the slow parts
    /// (junk and launch-agent counts) run in `gather()` off the main actor.
    private static func smartCare() async -> ControlOutput {
        let monitor = AppState.shared.monitor
        let diskTotal = monitor.diskTotal
        let diskFree = max(0, diskTotal - monitor.diskUsed)
        let memoryFraction = monitor.memoryFraction
        let extras = await SmartCareViewModel.gather()
        let evaluation = SmartCareViewModel.evaluate(
            diskFraction: monitor.diskFraction,
            memFraction: memoryFraction,
            diskTotal: diskTotal,
            diskFree: diskFree,
            extras: extras
        )
        let total = ControlJSON.uint64(diskTotal)
        let free = ControlJSON.uint64(diskFree)
        let result = JSONValue.object([
            "score": .int(evaluation.score),
            "findings": .array(evaluation.findings.map { finding in
                .object([
                    "title": .string(finding.title),
                    "detail": .string(finding.detail),
                    "scope": .string(finding.scope),
                    "confidence": .string(String(describing: finding.confidence)),
                    "severity": .string(String(describing: finding.severity)),
                    "actionable": .bool(finding.isActionable),
                    "module": ControlJSON.string(finding.module?.rawValue),
                    "actionTitle": ControlJSON.string(finding.actionTitle)
                ])
            }),
            "vitals": .object([
                "diskFreeBytes": ControlJSON.bytes(free),
                "diskTotalBytes": ControlJSON.bytes(total),
                "diskUsedPercent": ControlJSON.number(total > 0 ? Double(total - free) / Double(total) * 100 : 0),
                "memoryUsedPercent": ControlJSON.number(memoryFraction * 100),
                "reviewableJunkBytes": ControlJSON.bytes(extras.junk),
                "userLaunchAgents": .int(extras.startupItems)
            ])
        ])
        var lines = ["Mac health: \(evaluation.score)/100"]
        lines += evaluation.findings.map { "  [\(String(describing: $0.severity).uppercased())] \($0.title) — \($0.detail)" }
        lines.append("Read-only check. Open the named module to review any action.")
        return ControlOutput(result: result, text: lines)
    }

    private nonisolated static func appList(_ found: UninstallerDiscovery) -> ControlOutput {
        let apps = found.apps
        let totalBytes = apps.reduce(UInt64(0)) { $0 + $1.size }
        let result = JSONValue.object([
            "apps": .array(apps.map { app in
                .object([
                    "name": .string(app.name),
                    "bundleID": .string(app.bundleID),
                    "version": .string(app.version),
                    "bytes": ControlJSON.bytes(app.size),
                    "path": .string(app.url.path),
                    "protected": .bool(app.protectedReason != nil),
                    "protectedReason": ControlJSON.string(app.protectedReason)
                ])
            }),
            "count": .int(apps.count),
            "scannedItems": .int(found.diagnostics.scannedItems),
            "diagnostics": ControlScanReport.diagnostics(found.diagnostics, complete: false),
            "totalBytes": ControlJSON.bytes(totalBytes)
        ])
        var lines = ["\(apps.count) applications, \(Fmt.size(totalBytes)) total."]
        lines += apps.prefix(20).map { app in
            "  \(app.name) — \(Fmt.size(app.size))" + (app.protectedReason.map { " (protected: \($0))" } ?? "")
        }
        if apps.count > 20 { lines.append("  …and \(apps.count - 20) more; use --json for the full list.") }
        let skipped = found.diagnostics.skippedTotal
        if skipped > 0 { lines.append("Skipped \(skipped) unreadable path\(skipped == 1 ? "" : "s").") }
        lines.append("Read-only list. Nothing was uninstalled.")
        return ControlOutput(result: result, text: lines)
    }

    /// The same four sources the Login Items page reads. The Geraldine-owned
    /// DisabledLaunchAgents folder is only listed, never created or changed.
    private static func loginItems() async -> ControlOutput {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let sources = [
            LoginItemsScanSource(directory: home.appendingPathComponent("Library/LaunchAgents"), scope: .user, enabled: true),
            LoginItemsScanSource(directory: home.appendingPathComponent("Library/Application Support/Geraldine/DisabledLaunchAgents"),
                                 scope: .user, enabled: false),
            LoginItemsScanSource(directory: URL(fileURLWithPath: "/Library/LaunchAgents"), scope: .global, enabled: true),
            LoginItemsScanSource(directory: URL(fileURLWithPath: "/Library/LaunchDaemons"), scope: .daemon, enabled: true)
        ]
        return await detached {
            let scan = LoginItemsViewModel.scan(sources: sources)
            let items = scan.items
            let result = JSONValue.object([
                "items": .array(items.map { item in
                    .object([
                        "label": .string(item.label),
                        "name": .string(item.displayName),
                        "program": .string(item.program),
                        "plistPath": .string(item.plistURL.path),
                        "scope": .string(item.scope.rawValue),
                        "enabled": .bool(item.enabled),
                        "editable": .bool(item.editable)
                    ])
                }),
                "count": .int(items.count),
                "diagnostics": ControlScanReport.diagnostics(scan.diagnostics, complete: false)
            ])
            var lines = ["\(items.count) launch items."]
            lines += items.prefix(25).map { "  [\($0.enabled ? "on" : "off")] \($0.displayName) — \($0.label) (\($0.scope.rawValue))" }
            if items.count > 25 { lines.append("  …and \(items.count - 25) more; use --json for the full list.") }
            lines.append("Read-only list. No launchd state was changed.")
            return ControlOutput(result: result, text: lines)
        }
    }

    private static func expand(_ path: String) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))) }
        return URL(fileURLWithPath: path)
    }
}
