import Foundation
import GeraldineControl
import IOKit.pwr_mgt

// MARK: - JSON helpers

/// One JSON representation for every control response. Doubles are sanitized
/// because JSONEncoder throws on NaN and infinity, and live metrics can
/// legitimately arrive empty before the first sample.
enum ControlJSON {
    static func number(_ value: Double) -> JSONValue {
        value.isFinite ? .double(value) : .null
    }

    static func optionalNumber(_ value: Double?) -> JSONValue {
        value.map(number) ?? .null
    }

    static func bytes(_ value: UInt64) -> JSONValue {
        .int(Int(clamping: value))
    }

    /// Safe Double → UInt64 for live measurements. Never traps on NaN or an
    /// out-of-range value; those become zero.
    static func uint64(_ value: Double) -> UInt64 {
        guard value.isFinite, value > 0 else { return 0 }
        return UInt64(exactly: value.rounded(.towardZero)) ?? 0
    }

    static func date(_ value: Date?) -> JSONValue {
        value.map { .string(ControlFormat.iso($0)) } ?? .null
    }

    static func string(_ value: String?) -> JSONValue {
        value.map(JSONValue.string) ?? .null
    }
}

enum ControlFormat {
    private static let isoFormatter = ISO8601DateFormatter()

    static func iso(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }

    static func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}

/// A finished command's machine and human renderings. Both are Sendable, so
/// heavy scans build them entirely off the main actor.
struct ControlOutput: Sendable {
    var result: JSONValue
    var text: [String]
}

// MARK: - Power assertions

/// A read-only view of Geraldine's own IOPM assertions. The API is queried on
/// demand, never polled, so the control surface adds no idle wakeups.
struct PowerAssertionSnapshot: Sendable {
    var available: Bool
    var idleSleep: Bool
    var displaySleep: Bool
    var names: [String]

    static let unavailable = PowerAssertionSnapshot(available: false, idleSleep: false, displaySleep: false, names: [])

    var count: Int { names.count }

    static func current(pid: pid_t = getpid()) -> PowerAssertionSnapshot {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let dictionary = raw?.takeRetainedValue() as NSDictionary? else {
            return .unavailable
        }
        // No entry for this process is a valid empty result once the API has
        // succeeded; only an API failure is "unavailable".
        var snapshot = PowerAssertionSnapshot(available: true, idleSleep: false, displaySleep: false, names: [])
        for (key, value) in dictionary {
            let owner = (key as? NSNumber)?.int32Value ?? (key as? String).flatMap { Int32($0) }
            guard owner == pid else { continue }
            let list = (value as? [[String: Any]]) ?? (value as? NSArray)?.compactMap { $0 as? [String: Any] } ?? []
            for assertion in list {
                let name = assertion["AssertName"] as? String ?? assertion[kIOPMAssertionNameKey as String] as? String ?? ""
                guard name == "Geraldine Keep Awake" else { continue }
                snapshot.names.append(name)
                let type = assertion["AssertType"] as? String ?? assertion[kIOPMAssertionTypeKey as String] as? String ?? ""
                if type == (kIOPMAssertionTypeNoIdleSleep as String) {
                    snapshot.idleSleep = true
                } else if type == (kIOPMAssertionTypePreventUserIdleDisplaySleep as String) {
                    snapshot.displaySleep = true
                }
            }
        }
        return snapshot
    }

    var json: JSONValue {
        .object([
            "available": .bool(available),
            "systemSleepPrevented": .bool(idleSleep),
            "displaySleepPrevented": .bool(displaySleep),
            "assertionCount": .int(count)
        ])
    }

    var humanLine: String {
        guard available else { return "Power assertions: unavailable" }
        guard count > 0 else { return "Power assertions: none held" }
        var parts: [String] = []
        if idleSleep { parts.append("system sleep prevented") }
        if displaySleep { parts.append("display sleep prevented") }
        if parts.isEmpty { parts.append("\(count) held") }
        return "Power assertions: " + parts.joined(separator: ", ")
    }
}

// MARK: - Scan reports

/// The control view of a scanner's grouped report. Every item and diagnostic
/// reaches the JSON; only the human summary abbreviates.
struct ControlScanReport {
    var groups: [ScanGroup]
    var diagnostics: ScanDiagnostics
    var scannedItems: Int?
    var extra: [String: JSONValue] = [:]

    static func report(_ report: ScanReport) -> ControlScanReport {
        ControlScanReport(groups: report.groups, diagnostics: report.diagnostics)
    }

    var totalBytes: UInt64 { groups.reduce(0) { $0 + $1.totalSize } }
    var totalItems: Int { groups.reduce(0) { $0 + $1.items.count } }

    var json: JSONValue {
        var object: [String: JSONValue] = [
            "groups": .array(groups.map { group in
                .object([
                    "title": .string(group.title),
                    "itemCount": .int(group.items.count),
                    "totalBytes": ControlJSON.bytes(group.totalSize),
                    "safeByDefault": .bool(group.safeByDefault),
                    "items": .array(group.items.map { item in
                        .object(["name": .string(item.name), "path": .string(item.url.path),
                                 "detail": .string(item.detail), "bytes": ControlJSON.bytes(item.size)])
                    })
                ])
            }),
            "totals": .object(["bytes": ControlJSON.bytes(totalBytes), "items": .int(totalItems)]),
            "diagnostics": Self.diagnostics(diagnostics, complete: true)
        ]
        object["scannedItems"] = scannedItems.map(JSONValue.int)
        object.merge(extra) { _, extra in extra }
        return .object(object)
    }

    func humanLines(title: String) -> [String] {
        var lines = ["\(title): \(ControlFormat.plural(groups.count, "group")), \(Fmt.size(totalBytes)) across \(ControlFormat.plural(totalItems, "item"))."]
        for group in groups {
            lines.append("  \(group.title) — \(Fmt.size(group.totalSize)), \(ControlFormat.plural(group.items.count, "item"))")
            lines += group.items.prefix(3).map { "    \($0.name) — \(Fmt.size($0.size))" }
            if group.items.count > 3 {
                lines.append("    …\(group.items.count - 3) more items omitted from this summary; --json includes all scanned items.")
            }
        }
        if let failure = diagnostics.failure { lines.append("Scan failed: \(failure)") }
        if diagnostics.cancelled { lines.append("Scan was cancelled; results may be incomplete.") }
        if diagnostics.skippedTotal > 0 {
            lines.append("Skipped \(diagnostics.skippedTotal) unreadable path\(diagnostics.skippedTotal == 1 ? "" : "s"). Grant Full Disk Access for complete results.")
        }
        lines.append("Read-only scan. Nothing was deleted or moved.")
        return lines
    }

    func output(title: String) -> ControlOutput {
        ControlOutput(result: json, text: humanLines(title: title))
    }

    /// Scans report every diagnostic field; application and launch-item lists
    /// keep their established subset.
    static func diagnostics(_ diagnostics: ScanDiagnostics, complete: Bool) -> JSONValue {
        var object: [String: JSONValue] = [
            "skippedTotal": .int(diagnostics.skippedTotal),
            "skipped": .array(diagnostics.skipped.map { .string("\($0.path): \($0.message)") }),
            "failure": ControlJSON.string(diagnostics.failure)
        ]
        if complete {
            object["scannedItems"] = .int(diagnostics.scannedItems)
            object["cancelled"] = .bool(diagnostics.cancelled)
            object["finishedAt"] = ControlJSON.date(diagnostics.finishedAt)
        }
        return .object(object)
    }
}
