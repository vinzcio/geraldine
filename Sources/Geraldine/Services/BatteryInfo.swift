import Foundation
import IOKit
import IOKit.ps
import os

// MARK: - Models

/// A single battery-charge reading reconstructed from the system power log.
struct ChargeSample: Equatable, Identifiable, Sendable {
    var date: Date
    var level: Double   // 0…1
    var onAC: Bool       // drawing from the adapter for the interval starting here

    var id: Date { date }
}

/// Rendering policy for the sparse, event-based readings produced by `pmset`.
/// Percentage and power-source events can naturally be many minutes apart, so the
/// threshold is deliberately more forgiving than Geraldine's one-second live charts.
/// A longer interval usually represents sleep, shutdown, or unavailable log data and
/// must remain visibly disconnected.
enum BatteryHistoryPolicy {
    static let maximumContinuousGap: TimeInterval = 90 * 60

    /// Combines system-log and in-process readings in chronological order. Exact
    /// timestamp collisions are deduplicated; a live reading wins because it reflects
    /// the newer observation source. Within one source, the last supplied value wins.
    static func merge(pmset: [ChargeSample], live: [ChargeSample]) -> [ChargeSample] {
        struct Candidate {
            let sample: ChargeSample
            let sourcePriority: Int
            let ordinal: Int
        }

        let pmsetCandidates = pmset.enumerated().map {
            Candidate(sample: $0.element, sourcePriority: 0, ordinal: $0.offset)
        }
        let liveCandidates = live.enumerated().map {
            Candidate(sample: $0.element, sourcePriority: 1, ordinal: $0.offset)
        }
        let sorted = (pmsetCandidates + liveCandidates).sorted { lhs, rhs in
            if lhs.sample.date != rhs.sample.date { return lhs.sample.date < rhs.sample.date }
            if lhs.sourcePriority != rhs.sourcePriority { return lhs.sourcePriority < rhs.sourcePriority }
            return lhs.ordinal < rhs.ordinal
        }

        var merged: [ChargeSample] = []
        for candidate in sorted {
            if merged.last?.date == candidate.sample.date {
                merged[merged.count - 1] = candidate.sample
            } else {
                merged.append(candidate.sample)
            }
        }
        return merged
    }

    /// Linearly scans already normalized (sorted and deduplicated) input, returning
    /// only visible samples and splitting intervals for which the source did not report
    /// a reading. Normalization belongs at the data-owner boundary so hover and
    /// accessibility inspection never repeat an O(n log n) sort.
    static func segments(
        normalizedSamples samples: [ChargeSample],
        start: Date,
        end: Date,
        gapThreshold: TimeInterval = maximumContinuousGap
    ) -> [[ChargeSample]] {
        var result: [[ChargeSample]] = []
        var current: [ChargeSample] = []
        var previousDate: Date?
        for sample in samples {
            if sample.date < start { continue }
            if sample.date > end { break }
            if let previousDate, sample.date.timeIntervalSince(previousDate) > gapThreshold {
                result.append(current)
                current.removeAll(keepingCapacity: true)
            }
            current.append(sample)
            previousDate = sample.date
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}

/// One app's energy impact, mirroring Activity Monitor's "Energy" tab.
struct EnergyConsumer: Identifiable, Sendable {
    let pid: Int
    var name: String
    var impact: Double

    var id: Int { pid }
}

/// Detailed battery condition & lifecycle, like CleanMyMac's battery popup.
struct BatteryDetail: Sendable {
    var hasBattery: Bool = false
    var maxCapacityPercent: Int? = nil   // health, e.g. 93 (matches macOS Battery Health)
    var cycleCount: Int? = nil
    var condition: String? = nil          // "Normal" / "Service Recommended"
    var temperatureC: Double? = nil
    var voltageV: Double? = nil
    var designCapacity: Int? = nil        // mAh
    var currentMaxCapacity: Int? = nil    // mAh
    var isCharging: Bool = false
    var fullyCharged: Bool = false
    var externalConnected: Bool = false
    var minutesToFull: Int? = nil
    var minutesToEmpty: Int? = nil
    var adapterConnected: Bool = false
    var adapterName: String? = nil
    var adapterWatts: Int? = nil

    /// Health as a 0…1 fraction, preferring the system-reported percentage.
    var healthFraction: Double? {
        if let p = maxCapacityPercent { return Double(p) / 100 }
        if let m = currentMaxCapacity, let d = designCapacity, d > 0 { return Double(m) / Double(d) }
        return nil
    }
}

enum HistoryRange: String, CaseIterable, Identifiable {
    case day = "Last 24 Hours"
    case tenDays = "Last 10 Days"
    var id: String { rawValue }
    var seconds: TimeInterval { self == .day ? 86_400 : 86_400 * 10 }
}

// MARK: - Data source

/// AppleSmartBattery's registry entry. macOS 27 moved the raw mAh capacities
/// into the nested `BatteryData` dictionary, so each capacity falls back there;
/// the top-level `MaxCapacity` is a percentage and never stands in for mAh.
struct SmartBatteryRegistry {
    private let properties: [String: Any]

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var raw: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dictionary = raw?.takeRetainedValue() as? [String: Any] else { return nil }
        properties = dictionary
    }

    func int(_ key: String) -> Int? { (properties[key] as? NSNumber)?.intValue }
    func bool(_ key: String) -> Bool { (properties[key] as? NSNumber)?.boolValue ?? false }

    private func capacity(_ key: String) -> Int? {
        int(key) ?? ((properties["BatteryData"] as? [String: Any])?[key] as? NSNumber)?.intValue
    }

    var designCapacity: Int? { capacity("DesignCapacity") }
    var maxCapacity: Int? { capacity("AppleRawMaxCapacity") }
    var hasBattery: Bool {
        bool("BatteryInstalled") || [designCapacity, maxCapacity, int("CurrentCapacity")].contains { ($0 ?? 0) > 0 }
    }
    var health: Double? {
        guard let maxCapacity, let designCapacity, designCapacity > 0 else { return nil }
        return min(1, Double(maxCapacity) / Double(designCapacity))
    }
}

/// Reads battery history, energy consumers, and lifecycle details. All calls are
/// safe to run off the main actor (they shell out or read the IO registry) and
/// return `Sendable` values, so the view model can hop them back to `@MainActor`.
enum BatteryInfo {

    // MARK: Charge history (pmset -g log)

    private struct HistoryCache {
        var fingerprint: [String]
        var samples: [ChargeSample]
    }

    private static let historyCache = OSAllocatedUnfairLock<HistoryCache?>(initialState: nil)
    private static let powerLogDirectory = URL(fileURLWithPath: "/private/var/log/powermanagement", isDirectory: true)

    /// Reconstructs the charge-level timeline from the system power-management log,
    /// the same source macOS Battery settings draws its 24-hour / 10-day graphs from.
    /// `pmset -g log` renders megabytes of text (seconds of CPU), so its parsed result
    /// is reused until powerd's log files change.
    static func chargeHistory() -> [ChargeSample] {
        let fingerprint = powerLogFingerprint()
        if let fingerprint, let cached = historyCache.withLock({ $0 }), cached.fingerprint == fingerprint {
            return cached.samples
        }
        let r = Shell.run("/usr/bin/pmset", ["-g", "log"])
        guard r.status == 0 else { return [] }
        let samples = parseChargeHistory(r.stdout)
        if let fingerprint {
            historyCache.withLock { $0 = HistoryCache(fingerprint: fingerprint, samples: samples) }
        }
        return samples
    }

    /// Names, sizes and modification times of powerd's log files; nil when unreadable,
    /// which disables reuse rather than risking a stale history.
    private static func powerLogFingerprint() -> [String]? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: powerLogDirectory, includingPropertiesForKeys: Array(keys)), !files.isEmpty else { return nil }
        return files.map { file in
            let values = try? file.resourceValues(forKeys: keys)
            let modified = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? -1
            return "\(file.lastPathComponent)|\(values?.fileSize ?? -1)|\(modified)"
        }.sorted()
    }

    static func parseChargeHistory(_ log: String) -> [ChargeSample] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

        var samples: [ChargeSample] = []
        for raw in log.split(separator: "\n") where raw.contains("Charge") && raw.contains("Using") {
            let line = String(raw)
            guard let stamp = firstMatch(timeRegex, in: line),
                  let date = formatter.date(from: stamp),
                  let (source, pct) = chargeMatch(in: line) else { continue }
            samples.append(ChargeSample(date: date,
                                        level: min(1, max(0, Double(pct) / 100)),
                                        onAC: source.uppercased() == "AC"))
        }
        return BatteryHistoryPolicy.merge(pmset: samples, live: [])
    }

    private static let timeRegex = try? NSRegularExpression(
        pattern: "^([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} [+-][0-9]{4})")
    private static let chargeRegex = try? NSRegularExpression(
        pattern: "Using\\s+(AC|BATT)\\s*\\(Charge\\s*:\\s*([0-9]{1,3})\\s*%?\\s*\\)",
        options: [.caseInsensitive])

    private static func firstMatch(_ regex: NSRegularExpression?, in s: String) -> String? {
        guard let regex,
              let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    static func chargeMatch(in s: String) -> (source: String, pct: Int)? {
        guard let regex = chargeRegex,
              let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 2,
              let sr = Range(m.range(at: 1), in: s),
              let pr = Range(m.range(at: 2), in: s),
              let pct = Int(s[pr]),
              (0...100).contains(pct) else { return nil }
        return (String(s[sr]), pct)
    }

    // MARK: Energy consumers (top)

    /// Top processes by energy impact. `top -l 2` is required: the first sample
    /// establishes a baseline and the second carries the real per-interval figures.
    /// `top` stays the source because it is setuid root: an unprivileged
    /// `proc_pid_rusage` cannot see system-owned processes such as WindowServer,
    /// and has no Energy Impact figure. PIDs (not `top`'s truncated command column)
    /// resolve to full names natively, so the list shows "WindowServer" rather
    /// than "WindowServ".
    static func energyConsumers(limit: Int = 6) -> [EnergyConsumer] {
        let r = Shell.run("/usr/bin/top", ["-l", "2", "-s", "1", "-o", "power",
                                           "-stats", "pid,power", "-n", "20"])
        guard r.status == 0 else { return [] }
        return parseEnergyConsumers(r.stdout, limit: limit).map {
            EnergyConsumer(pid: $0.pid, name: processName($0.pid) ?? "PID \($0.pid)", impact: $0.impact)
        }
    }

    static func parseEnergyConsumers(_ output: String, limit: Int) -> [(pid: Int, impact: Double)] {
        let lines = output.components(separatedBy: "\n")
        // Parse rows after the LAST column header, i.e. the second sample block.
        guard let headerIdx = lines.lastIndex(where: { $0.hasPrefix("PID") }) else { return [] }
        var ranked: [(pid: Int, impact: Double)] = []
        for line in lines[(headerIdx + 1)...] where ranked.count < limit {
            let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
            guard tokens.count >= 2, let pid = Int(tokens[0]),
                  let power = Double(tokens[tokens.count - 1]), power > 0 else { continue }
            ranked.append((pid, power))
        }
        return ranked
    }

    /// The executable's file name; `proc_pidpath` answers for every user's processes.
    static func processName(_ pid: Int) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(Int32(pid), &path, UInt32(path.count)) > 0 {
            let name = (String(cString: path) as NSString).lastPathComponent
            if !name.isEmpty { return name }
        }
        var short = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        guard proc_name(Int32(pid), &short, UInt32(short.count)) > 0 else { return nil }
        let name = String(cString: short)
        return name.isEmpty ? nil : name
    }

    // MARK: Lifecycle / health

    private struct HealthReport: Sendable {
        var cycleCount: Int?
        var maxCapacityPercent: Int?
        var condition: String?
    }

    private static let healthCache = OSAllocatedUnfairLock<HealthReport?>(initialState: nil)

    static func detail() -> BatteryDetail {
        var d = registryDetail()
        guard d.hasBattery else { return d }
        if let report = healthReport(cycleCount: d.cycleCount) {
            d.cycleCount = report.cycleCount ?? d.cycleCount
            d.maxCapacityPercent = report.maxCapacityPercent
            d.condition = report.condition
        }
        applyAdapterDetails(into: &d)
        return d
    }

    /// Reads AppleSmartBattery straight from the IO registry — no text parsing.
    private static func registryDetail() -> BatteryDetail {
        var d = BatteryDetail()
        guard let battery = SmartBatteryRegistry() else { return d }
        d.designCapacity = battery.designCapacity
        d.currentMaxCapacity = battery.maxCapacity
        d.hasBattery = battery.hasBattery
        guard d.hasBattery else { return d }

        d.cycleCount = battery.int("CycleCount")
        d.isCharging = battery.bool("IsCharging")
        d.fullyCharged = battery.bool("FullyCharged")
        d.externalConnected = battery.bool("ExternalConnected")
        if let t = battery.int("Temperature") { d.temperatureC = Double(t) / 100 }
        if let v = battery.int("Voltage") { d.voltageV = Double(v) / 1000 }

        // Time estimates: 65535 / 0 mean "still calculating".
        func minutes(_ key: String) -> Int? {
            guard let v = battery.int(key), v > 0, v != 65535 else { return nil }
            return v
        }
        d.minutesToFull = minutes("AvgTimeToFull")
        d.minutesToEmpty = minutes("AvgTimeToEmpty") ?? minutes("TimeRemaining")
        return d
    }

    /// The connected adapter as power management reports it.
    private static func applyAdapterDetails(into d: inout BatteryDetail) {
        guard let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] else { return }
        d.adapterConnected = true
        d.adapterWatts = (adapter[kIOPSPowerAdapterWattsKey as String] as? NSNumber)?.intValue
        d.adapterName = (adapter["Name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The official health percentage and condition shown in System Settings come
    /// only from System Information's battery model. Both move on the scale of
    /// charge cycles, so the report is reused until the cycle count changes.
    private static func healthReport(cycleCount: Int?) -> HealthReport? {
        if let cached = healthCache.withLock({ $0 }), cycleCount != nil, cached.cycleCount == cycleCount {
            return cached
        }
        let r = Shell.run("/usr/sbin/system_profiler", ["SPPowerDataType"])
        guard r.status == 0 else { return nil }
        let report = parseHealthReport(r.stdout)
        healthCache.withLock { $0 = report }
        return report
    }

    private static func parseHealthReport(_ output: String) -> HealthReport {
        var report = HealthReport()
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            func value(after label: String) -> String? {
                guard line.hasPrefix(label) else { return nil }
                return line.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
            }
            if let v = value(after: "Cycle Count:") { report.cycleCount = Int(v) ?? report.cycleCount }
            else if let v = value(after: "Condition:") { report.condition = v }
            else if let v = value(after: "Maximum Capacity:") { report.maxCapacityPercent = Int(v.filter(\.isNumber)) }
        }
        return report
    }

    /// "1h 23m" style duration from a minute count.
    static func durationString(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        if h > 0 && m > 0 { return "\(h)h \(m)m" }
        if h > 0 { return "\(h)h" }
        return "\(m)m"
    }
}
