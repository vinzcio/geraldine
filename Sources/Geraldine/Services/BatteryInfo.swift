import Darwin
import Foundation
import IOKit
import IOKit.ps
import os

// MARK: - Models

/// A single battery-charge reading reconstructed from the system power log.
struct ChargeSample: Equatable, Identifiable, Sendable {
    var date: Date
    var level: Double   // 0…1
    var onAC: Bool      // drawing from the adapter for the interval starting here

    var id: Date { date }
}

/// Rendering policy for the sparse, event-based readings produced by `pmset`.
/// Intervals beyond 90 minutes usually reflect sleep or shutdown and remain disconnected.
enum BatteryHistoryPolicy {
    static let maximumContinuousGap: TimeInterval = 90 * 60

    /// Combines system-log and in-process readings chronologically. On exact
    /// timestamp collisions, live wins over pmset; within one source, last wins.
    static func merge(pmset: [ChargeSample], live: [ChargeSample]) -> [ChargeSample] {
        struct Candidate {
            let sample: ChargeSample
            let sourcePriority: Int
            let ordinal: Int
        }
        var candidates: [Candidate] = []
        candidates.reserveCapacity(pmset.count + live.count)
        for (i, sample) in pmset.enumerated() { candidates.append(Candidate(sample: sample, sourcePriority: 0, ordinal: i)) }
        for (i, sample) in live.enumerated() { candidates.append(Candidate(sample: sample, sourcePriority: 1, ordinal: i)) }
        candidates.sort { lhs, rhs in
            if lhs.sample.date != rhs.sample.date { return lhs.sample.date < rhs.sample.date }
            if lhs.sourcePriority != rhs.sourcePriority { return lhs.sourcePriority < rhs.sourcePriority }
            return lhs.ordinal < rhs.ordinal
        }
        var merged: [ChargeSample] = []
        merged.reserveCapacity(candidates.count)
        for candidate in candidates {
            if merged.last?.date == candidate.sample.date {
                merged[merged.count - 1] = candidate.sample
            } else {
                merged.append(candidate.sample)
            }
        }
        return merged
    }

    /// Linearly scans normalized input, returning visible samples split across gaps.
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
    var condition: String? = nil         // "Normal" / "Service Recommended"
    var temperatureC: Double? = nil
    var voltageV: Double? = nil
    var designCapacity: Int? = nil       // mAh
    var currentMaxCapacity: Int? = nil   // mAh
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

/// Reads battery history, energy consumers, and lifecycle details off the main actor.
enum BatteryInfo {

    // MARK: Charge history (pmset -g log)

    private struct HistoryCache {
        var fingerprint: [String]
        var samples: [ChargeSample]
    }

    private struct EnergyCacheEntry: Sendable {
        var capacity: Int
        var rows: [EnergyConsumer]
    }

    private static let historyCache = OSAllocatedUnfairLock<HistoryCache?>(initialState: nil)
    private static let energyCache = CoalescedTTLCache<EnergyCacheEntry>(ttl: .seconds(3))
    private static let powerLogDirectory = URL(fileURLWithPath: "/private/var/log/powermanagement", isDirectory: true)

    /// Reconstructs the charge-level timeline from `pmset -g log`, streaming in
    /// 64 KiB chunks so multi-megabyte logs are never materialized as one String.
    /// Reused until powerd's log files change.
    static func chargeHistory() -> [ChargeSample] {
        let fingerprint = powerLogFingerprint()
        if let fingerprint, let cached = historyCache.withLock({ $0 }), cached.fingerprint == fingerprint {
            return cached.samples
        }
        guard let samples = streamChargeHistory() else { return [] }
        if let fingerprint {
            historyCache.withLock { $0 = HistoryCache(fingerprint: fingerprint, samples: samples) }
        }
        return samples
    }

    private static func streamChargeHistory() -> [ChargeSample]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        proc.arguments = ["-g", "log"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }

        let fd = pipe.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var pending: [UInt8] = []
        var samples: [ChargeSample] = []

        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            chunk.withUnsafeBufferPointer { base in
                let slice = UnsafeBufferPointer(start: base.baseAddress, count: count)
                forEachLine(in: slice, pending: &pending) { line in
                    if let sample = parseChargeHistoryLine(line) { samples.append(sample) }
                }
            }
        }
        if !pending.isEmpty, let sample = pending.withUnsafeBufferPointer(parseChargeHistoryLine) {
            samples.append(sample)
        }
        try? pipe.fileHandleForReading.close()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return BatteryHistoryPolicy.merge(pmset: samples, live: [])
    }

    private static func findByte(_ byte: Int32, from base: UnsafePointer<UInt8>,
                                 offset: Int, length: Int) -> Int? {
        guard length > 0, let found = memchr(base + offset, byte, length) else { return nil }
        return UnsafeRawPointer(found) - UnsafeRawPointer(base)
    }

    private static func forEachLine(
        in buffer: UnsafeBufferPointer<UInt8>,
        pending: inout [UInt8],
        consume: (UnsafeBufferPointer<UInt8>) -> Void
    ) {
        guard let base = buffer.baseAddress else { return }
        let count = buffer.count
        var start = 0
        while let end = findByte(10, from: base, offset: start, length: count - start) {
            if pending.isEmpty {
                consume(UnsafeBufferPointer(start: base + start, count: end - start))
            } else {
                pending.append(contentsOf: buffer[start..<end])
                pending.withUnsafeBufferPointer(consume)
                pending.removeAll(keepingCapacity: true)
            }
            start = end + 1
        }
        if start < count { pending.append(contentsOf: buffer[start..<count]) }
    }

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
        var copy = log
        var samples: [ChargeSample] = []
        copy.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return }
            let count = bytes.count
            var start = 0
            while start < count {
                let end = findByte(10, from: base, offset: start, length: count - start) ?? count
                if let sample = parseChargeHistoryLine(UnsafeBufferPointer(start: base + start, count: end - start)) {
                    samples.append(sample)
                }
                start = end + 1
            }
        }
        return BatteryHistoryPolicy.merge(pmset: samples, live: [])
    }

    private static func parseChargeHistoryLine(_ line: UnsafeBufferPointer<UInt8>) -> ChargeSample? {
        // Shortest valid line: 25-byte timestamp + "Using AC(Charge:0)" = 43 bytes.
        guard line.count >= 43,
              let match = scanChargeMatch(line, startingAt: 25),
              let date = ASCIIDateParser.pmsetTimestamp(line) else { return nil }
        return ChargeSample(date: date, level: Double(match.pct) / 100, onAC: match.onAC)
    }

    static func chargeMatch(in s: String) -> (source: String, pct: Int)? {
        var copy = s
        return copy.withUTF8 { bytes in
            guard let match = scanChargeMatch(bytes, startingAt: 0) else { return nil }
            return (String(decoding: bytes[match.sourceRange], as: UTF8.self), match.pct)
        }
    }

    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 32 || b == 9 || b == 13 || b == 11 || b == 12
    }

    /// SIMD `memchr`-anchored zero-allocation scanner equivalent to:
    /// `Using\s+(AC|BATT)\s*\(Charge\s*:\s*([0-9]{1,3})\s*%?\s*\)` (case-insensitive).
    private static func scanChargeMatch(
        _ bytes: UnsafeBufferPointer<UInt8>, startingAt start: Int
    ) -> (onAC: Bool, sourceRange: Range<Int>, pct: Int)? {
        guard let base = bytes.baseAddress else { return nil }
        let count = bytes.count
        var search = start + 8 // Minimum prefix before '(' is "Using AC" (8 bytes).
        while let open = findByte(40, from: base, offset: search, length: count - search - 9) {
            search = open + 1
            guard (base[open + 1] | 0x20) == 99, (base[open + 2] | 0x20) == 104,
                  (base[open + 3] | 0x20) == 97, (base[open + 4] | 0x20) == 114,
                  (base[open + 5] | 0x20) == 103, (base[open + 6] | 0x20) == 101 else { continue }

            var back = open
            while back > start && isASCIIWhitespace(base[back - 1]) { back -= 1 }
            let sourceEnd = back
            let onAC: Bool
            if sourceEnd - start >= 2,
               (base[sourceEnd - 2] | 0x20) == 97, (base[sourceEnd - 1] | 0x20) == 99 {
                onAC = true; back = sourceEnd - 2
            } else if sourceEnd - start >= 4,
                      (base[sourceEnd - 4] | 0x20) == 98, (base[sourceEnd - 3] | 0x20) == 97,
                      (base[sourceEnd - 2] | 0x20) == 116, (base[sourceEnd - 1] | 0x20) == 116 {
                onAC = false; back = sourceEnd - 4
            } else { continue }
            let sourceStart = back
            guard back > start && isASCIIWhitespace(base[back - 1]) else { continue }
            while back > start && isASCIIWhitespace(base[back - 1]) { back -= 1 }
            guard back - start >= 5,
                  (base[back - 5] | 0x20) == 117, (base[back - 4] | 0x20) == 115,
                  (base[back - 3] | 0x20) == 105, (base[back - 2] | 0x20) == 110,
                  (base[back - 1] | 0x20) == 103 else { continue }

            var p = open + 7
            while p < count && isASCIIWhitespace(base[p]) { p += 1 }
            guard p < count && base[p] == 58 else { continue }
            p += 1
            while p < count && isASCIIWhitespace(base[p]) { p += 1 }
            let digitStart = p
            var pct = 0
            while p < count && p - digitStart < 3 && base[p] >= 48 && base[p] <= 57 {
                pct = pct * 10 + Int(base[p] - 48)
                p += 1
            }
            guard p > digitStart else { continue }
            while p < count && isASCIIWhitespace(base[p]) { p += 1 }
            if p < count && base[p] == 37 {
                p += 1
                while p < count && isASCIIWhitespace(base[p]) { p += 1 }
            }
            guard p < count && base[p] == 41 else { continue }
            return pct <= 100 ? (onAC, sourceStart..<sourceEnd, pct) : nil
        }
        return nil
    }

    // MARK: Energy consumers (top)

    /// Top processes by energy impact via setuid `top -l 2` (baseline + real interval).
    /// Overlapping/rapid calls share one subprocess for up to 3 seconds.
    static func energyConsumers(limit: Int = 6) -> [EnergyConsumer] {
        guard limit > 0 else { return [] }
        let fetchCount = max(limit, 20)
        guard let entry = energyCache.get(satisfies: { $0.capacity >= limit }, load: {
            let r = Shell.run("/usr/bin/top", ["-l", "2", "-s", "1", "-o", "power",
                                               "-stats", "pid,power", "-n", String(fetchCount)])
            guard r.status == 0 else { return nil }
            let rows = parseEnergyConsumers(r.stdout, limit: fetchCount).map {
                EnergyConsumer(pid: $0.pid, name: processName($0.pid) ?? "PID \($0.pid)", impact: $0.impact)
            }
            return EnergyCacheEntry(capacity: fetchCount, rows: rows)
        }) else { return [] }
        return Array(entry.rows.prefix(limit))
    }

    static func parseEnergyConsumers(_ output: String, limit: Int) -> [(pid: Int, impact: Double)] {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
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
        // 65535 / 0 mean "still calculating".
        func minutes(_ key: String) -> Int? {
            guard let v = battery.int(key), v > 0, v != 65535 else { return nil }
            return v
        }
        d.minutesToFull = minutes("AvgTimeToFull")
        d.minutesToEmpty = minutes("AvgTimeToEmpty") ?? minutes("TimeRemaining")
        return d
    }

    private static func applyAdapterDetails(into d: inout BatteryDetail) {
        guard let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] else { return }
        d.adapterConnected = true
        d.adapterWatts = (adapter[kIOPSPowerAdapterWattsKey as String] as? NSNumber)?.intValue
        d.adapterName = (adapter["Name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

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
        return h > 0 ? "\(h)h" : "\(m)m"
    }
}
