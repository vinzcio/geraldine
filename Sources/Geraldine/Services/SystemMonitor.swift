import AppKit
import Darwin
import Foundation
import IOKit
import IOKit.ps

struct NetworkSample: Codable, Equatable, Identifiable, TimelineSample {
    var timestamp: TimeInterval
    var down: Double
    var up: Double
    var sessionID: UUID?

    var id: TimeInterval { timestamp }
    var date: Date { Date(timeIntervalSinceReferenceDate: timestamp) }

    init(timestamp: TimeInterval, down: Double, up: Double, sessionID: UUID? = nil) {
        self.timestamp = timestamp
        self.down = Self.rate(down)
        self.up = Self.rate(up)
        self.sessionID = sessionID
    }

    private enum CodingKeys: String, CodingKey { case timestamp, down, up, sessionID }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try container.decode(TimeInterval.self, forKey: .timestamp)
        down = Self.rate(try container.decode(Double.self, forKey: .down))
        up = Self.rate(try container.decode(Double.self, forKey: .up))
        sessionID = try container.decodeIfPresent(UUID.self, forKey: .sessionID)
    }

    private static func rate(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
}

/// Samples live system vitals on a timer. Drives both the menu bar and the dashboard.
@MainActor
final class SystemMonitor: ObservableObject {
    nonisolated static let defaultSampleInterval: TimeInterval = 1
    nonisolated static let liveHistoryWindow: TimeInterval = 5 * 60
    nonisolated static let longHistoryWindow: TimeInterval = 24 * 60 * 60
    nonisolated static let longHistorySampleInterval: TimeInterval = 60
    nonisolated static let checkpointInterval: TimeInterval = 12
    nonisolated static let maximumLiveHistorySamples = 600
    nonisolated static let maximumLongHistorySamples = 1_500
    nonisolated static let chartSampleGapThreshold: TimeInterval = 4

    private static let legacyDecoder = JSONDecoder()
    private static let diskSampleInterval: TimeInterval = 15
    private static let batteryRegistrySampleInterval: TimeInterval = 60

    @Published var cpuUsage: Double = 0
    @Published private(set) var gpuHistory = GPUHistory()
    @Published var memoryUsed: Double = 0
    @Published var memoryTotal: Double = 0
    @Published var diskUsed: Double = 0
    @Published var diskTotal: Double = 0
    @Published var hasBattery: Bool = false
    @Published var batteryLevel: Double? = nil
    @Published var batteryCharging: Bool = false
    @Published var batteryHealth: Double? = nil
    @Published var batteryCycles: Int? = nil
    @Published var batteryMinutesToEmpty: Int? = nil
    @Published var batteryMinutesToFull: Int? = nil
    @Published var batteryOnAC: Bool = true
    @Published var batteryDraining: Bool = false
    @Published var batteryFull: Bool = false
    @Published var netDown: Double = 0
    @Published var netUp: Double = 0

    @Published var cpuHistory: [MetricSample] = []
    @Published var memHistory: [MetricSample] = []
    @Published var batteryHistory: [MetricSample] = []
    @Published var diskHistory: [MetricSample] = []
    @Published var networkHistory: [NetworkSample] = []
    @Published var thermalHistory: [MetricSample] = []
    @Published var thermal: Thermal.Reading = .empty

    private let legacyNetworkHistoryKey = "geraldine.networkHistory.v1"
    private let defaults: UserDefaults
    private let historyStore: any MonitorHistoryStoring
    private let now: () -> Date
    private let readDisplaysAsleep: () -> Bool?
    private let screenSleepNotificationCenter: NotificationCenter
    private let sessionID = UUID()

    private var timer: Timer?
    private var timerInterval: TimeInterval = SystemMonitor.defaultSampleInterval
    private(set) var isRunning = false
    private(set) var demand = MonitorDemand.inactive
    @Published private(set) var displaysAsleep = false
    private var screenSleepObservers: [NSObjectProtocol] = []
    private(set) var lastRefreshAt: Date?
    private(set) var lastGPUSampleAt: Date?
    private(set) var lastThermalSampleAt: Date?
    var samplingInterval: TimeInterval { timerInterval }
    var isSamplingScheduled: Bool { timer?.isValid == true }
    private var lastDiskSampleAt: TimeInterval = -.infinity
    private var batteryRegistry: (sampledAt: TimeInterval, value: BatteryRegistryReading)?
    private var prevCPU: host_cpu_load_info?
    private var prevNet: (rx: UInt64, tx: UInt64, time: TimeInterval)?
    private var gpuInFlight = false
    private var thermalInFlight = false
    private var historyDirty = false
    private var lastCheckpointAt: TimeInterval
    private var legacyNetworkMigrationPending = false

    init(
        defaults: UserDefaults = .standard,
        historyStore: any MonitorHistoryStoring = MonitorHistoryStore(),
        now: @escaping () -> Date = Date.init,
        performInitialRefresh: Bool = true,
        readDisplaysAsleep: @escaping () -> Bool? = { DisplaySleepState.read() },
        screenSleepNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.defaults = defaults
        self.historyStore = historyStore
        self.now = now
        self.readDisplaysAsleep = readDisplaysAsleep
        self.screenSleepNotificationCenter = screenSleepNotificationCenter
        let launchTime = now().timeIntervalSinceReferenceDate
        lastCheckpointAt = launchTime
        memoryTotal = Double(ProcessInfo.processInfo.physicalMemory)
        restoreHistory(now: launchTime)
        setDisplaysAsleep(readDisplaysAsleep() ?? false)
        if performInitialRefresh { refresh() }
    }

    func start(interval: TimeInterval = SystemMonitor.defaultSampleInterval) {
        timerInterval = interval
        isRunning = true
        observeScreenSleep()
        let asleep = readDisplaysAsleep() ?? false
        if asleep == displaysAsleep { installTimerIfNeeded() } else { setDisplaysAsleep(asleep) }
    }

    func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
        removeScreenSleepObservers()
    }

    func setDemand(_ newDemand: MonitorDemand) {
        var updated = newDemand
        updated.displaysAsleep = displaysAsleep
        let woke = (updated.samplesThermal && !demand.samplesThermal)
            || (updated.samplesGPU && !demand.samplesGPU)
        demand = updated
        if isRunning && woke { refresh() }
    }

    private func installTimerIfNeeded() {
        guard isRunning, !displaysAsleep else { return }
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: timerInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        t.tolerance = 0.4
        timer = t
    }

    /// Pauses the 1 Hz timer while displays sleep; wakes with one fresh refresh.
    private func observeScreenSleep() {
        guard screenSleepObservers.isEmpty else { return }
        let center = screenSleepNotificationCenter
        screenSleepObservers = [
            center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setDisplaysAsleep(true) }
            },
            center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.setDisplaysAsleep(false) }
            }
        ]
    }

    private func removeScreenSleepObservers() {
        for observer in screenSleepObservers { screenSleepNotificationCenter.removeObserver(observer) }
        screenSleepObservers.removeAll()
    }

    func setDisplaysAsleep(_ asleep: Bool) {
        guard displaysAsleep != asleep else { return }
        displaysAsleep = asleep
        demand.displaysAsleep = asleep
        if asleep {
            timer?.invalidate()
            timer = nil
        } else {
            installTimerIfNeeded()
            if isRunning { refresh() }
        }
    }

    func flushHistory() {
        guard historyDirty else { return }
        let timestamp = now().timeIntervalSinceReferenceDate
        lastCheckpointAt = timestamp
        saveHistory(at: timestamp)
    }

    private func saveHistory(at timestamp: TimeInterval) {
        do {
            try historyStore.save(historySnapshot(savedAt: timestamp))
            historyDirty = false
            if legacyNetworkMigrationPending {
                defaults.removeObject(forKey: legacyNetworkHistoryKey)
                legacyNetworkMigrationPending = false
            }
        } catch {
            historyDirty = true
        }
    }

    var memoryFraction: Double { memoryTotal > 0 ? memoryUsed / memoryTotal : 0 }
    var diskFraction: Double { diskTotal > 0 ? diskUsed / diskTotal : 0 }

    /// Render-only endpoint in the current monitor session so live charts match the headline.
    func batteryHistoryIncludingCurrent(at date: Date = Date()) -> [MetricSample] {
        guard hasBattery, let batteryLevel else { return batteryHistory }
        let current = MetricSample(timestamp: date.timeIntervalSinceReferenceDate, value: batteryLevel, sessionID: sessionID)
        var result = batteryHistory
        if result.last?.timestamp == current.timestamp { result[result.count - 1] = current }
        else { result.append(current) }
        return result
    }

    func refresh() {
        guard !displaysAsleep else { return }
        let date = now()
        let timestamp = date.timeIntervalSinceReferenceDate
        lastRefreshAt = date
        if demand.samplesGPU, !gpuInFlight {
            gpuInFlight = true
            Task.detached(priority: .utility) { [weak self] in
                await self?.applyGPU(GPUSampler.sample(), sampledAt: date)
            }
        }
        let sampledCPU = sampleCPU()
        if let sampledCPU { update(\.cpuUsage, sampledCPU) }
        let mem = Self.sampleMemory()
        update(\.memoryUsed, mem.used)
        if mem.total > 0 { update(\.memoryTotal, mem.total) }
        if timestamp - lastDiskSampleAt >= Self.diskSampleInterval {
            lastDiskSampleAt = timestamp
            let disk = Self.sampleDisk()
            update(\.diskUsed, disk.used)
            update(\.diskTotal, disk.total)
        }
        applyBattery(Self.sampleBattery(registry: currentBatteryRegistry(at: timestamp)))
        let networkSample = sampleNetwork()
        if let networkSample {
            update(\.netDown, networkSample.down)
            update(\.netUp, networkSample.up)
        }

        historyDirty = pruneHistories(now: timestamp) || historyDirty
        if let sampledCPU {
            historyDirty = Self.appendMetricSample(&cpuHistory, value: sampledCPU, timestamp: timestamp,
                                                   retaining: Self.liveHistoryWindow, sessionID: sessionID) || historyDirty
        }
        historyDirty = Self.appendMetricSample(&memHistory, value: memoryFraction, timestamp: timestamp,
                                               retaining: Self.liveHistoryWindow, sessionID: sessionID) || historyDirty
        historyDirty = Self.appendMetricSample(&batteryHistory, value: hasBattery ? batteryLevel : nil, timestamp: timestamp,
                                               retaining: Self.longHistoryWindow, minimumInterval: Self.longHistorySampleInterval,
                                               sessionID: sessionID) || historyDirty
        historyDirty = Self.appendMetricSample(&diskHistory, value: diskTotal > 0 ? diskFraction : nil, timestamp: timestamp,
                                               retaining: Self.longHistoryWindow, minimumInterval: Self.longHistorySampleInterval,
                                               sessionID: sessionID) || historyDirty
        if let networkSample { appendNetworkSample(networkSample) }
        checkpointIfNeeded(now: timestamp)

        // Thermal reads ~130 synchronous IOKit/SMC round-trips; run off the main actor.
        if demand.samplesThermal, !thermalInFlight {
            thermalInFlight = true
            Task.detached(priority: .utility) { [weak self] in
                await self?.applyThermal(Thermal.read(), sampledAt: date)
            }
        }
    }

    private func update<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<SystemMonitor, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    private func applyBattery(_ bat: BatterySample) {
        update(\.hasBattery, bat.hasBattery)
        update(\.batteryLevel, bat.level)
        update(\.batteryCharging, bat.charging)
        update(\.batteryHealth, bat.health)
        update(\.batteryCycles, bat.cycles)
        update(\.batteryMinutesToEmpty, bat.toEmpty)
        update(\.batteryMinutesToFull, bat.toFull)
        update(\.batteryOnAC, bat.onAC)
        update(\.batteryDraining, bat.draining)
        update(\.batteryFull, bat.full)
    }

    private func currentBatteryRegistry(at timestamp: TimeInterval) -> BatteryRegistryReading {
        if let cached = batteryRegistry, timestamp >= cached.sampledAt,
           timestamp - cached.sampledAt < Self.batteryRegistrySampleInterval {
            return cached.value
        }
        let reading = Self.batteryFromRegistry()
        batteryRegistry = (timestamp, reading)
        return reading
    }

    func selectGPUDevice(_ id: UInt64) { gpuHistory.selectDevice(id) }

    func applyGPU(_ readings: [GPUReading]?, sampledAt date: Date) {
        gpuInFlight = false
        lastGPUSampleAt = date
        gpuHistory.apply(readings, at: date.timeIntervalSinceReferenceDate)
    }

    func applyThermal(_ reading: Thermal.Reading, sampledAt date: Date) {
        thermalInFlight = false
        lastThermalSampleAt = date
        thermal = reading
        guard reading.available else { return }
        let timestamp = date.timeIntervalSinceReferenceDate
        historyDirty = Self.appendMetricSample(&thermalHistory, value: reading.cpu, timestamp: timestamp,
                                               retaining: Self.liveHistoryWindow, sessionID: sessionID) || historyDirty
        checkpointIfNeeded(now: timestamp)
    }

    @discardableResult
    nonisolated static func appendMetricSample(
        _ history: inout [MetricSample],
        value: Double?,
        timestamp: TimeInterval,
        retaining window: TimeInterval,
        minimumInterval: TimeInterval = 0,
        sessionID: UUID
    ) -> Bool {
        guard let value, value.isFinite, timestamp.isFinite else { return false }
        let originalCount = history.count
        prune(&history, cutoff: timestamp - window)
        if minimumInterval > 0, let last = history.last,
           last.sessionID == sessionID, timestamp - last.timestamp < minimumInterval {
            return history.count != originalCount
        }
        history.append(MetricSample(timestamp: timestamp, value: value, sessionID: sessionID))
        let maxCount = minimumInterval > 0 ? Self.maximumLongHistorySamples : Self.maximumLiveHistorySamples
        if history.count > maxCount { history.removeFirst(history.count - maxCount) }
        return true
    }

    // MARK: - Uptime & load

    var uptime: TimeInterval {
        guard let boot = SystemBoot.time() else { return 0 }
        return max(0, Date().timeIntervalSince(boot).rounded(.down))
    }

    var loadAverage: Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? loads[0] : 0
    }

    static func uptimeString(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let days = total / 86_400, hours = (total % 86_400) / 3600, mins = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(mins)m"
    }

    // MARK: - CPU, Memory, Disk

    private func sampleCPU() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        defer { prevCPU = info }
        guard let p = prevCPU else { return nil }
        let busy = Double(info.cpu_ticks.0 &- p.cpu_ticks.0)
            + Double(info.cpu_ticks.1 &- p.cpu_ticks.1)
            + Double(info.cpu_ticks.3 &- p.cpu_ticks.3)
        let total = busy + Double(info.cpu_ticks.2 &- p.cpu_ticks.2)
        return total > 0 ? max(0, min(1, busy / total)) : nil
    }

    private static func sampleMemory() -> (used: Double, total: Double) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard kr == KERN_SUCCESS else { return (0, total) }
        let page = Double(vm_page_size)
        let used = (Double(stats.active_count) + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
        return (used, total)
    }

    private static func sampleDisk() -> (used: Double, total: Double) {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey
        ]
        guard let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys) else { return (0, 0) }
        let total = Double(v.volumeTotalCapacity ?? 0)
        let available = Double(v.volumeAvailableCapacityForImportantUsage ?? v.volumeAvailableCapacity.map(Int64.init) ?? 0)
        return (max(0, total - available), total)
    }

    // MARK: - Battery

    struct BatteryRegistryReading {
        var hasBattery = false
        var health: Double?
        var cycles: Int?
    }

    private struct BatterySample {
        var hasBattery = false
        var level: Double?
        var charging = false
        var health: Double?
        var cycles: Int?
        var toEmpty: Int?
        var toFull: Int?
        var onAC = true
        var draining = false
        var full = false
    }

    private static func sampleBattery(registry reg: BatteryRegistryReading) -> BatterySample {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty else {
            return BatterySample(hasBattery: reg.hasBattery, health: reg.health, cycles: reg.cycles)
        }
        let descriptions = list.compactMap {
            IOPSGetPowerSourceDescription(blob, $0)?.takeUnretainedValue() as? [String: Any]
        }
        let internalBattery = descriptions.first {
            ($0[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String)
        }
        guard let desc = internalBattery ?? (reg.hasBattery ? descriptions.first : nil) else { return BatterySample() }

        var level: Double?
        if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
           let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int, maxCap > 0 {
            level = Double(cur) / Double(maxCap)
        }
        guard reg.hasBattery || level != nil else { return BatterySample() }
        func positive(_ key: String) -> Int? { (desc[key] as? Int).flatMap { $0 > 0 ? $0 : nil } }
        let onAC = (desc[kIOPSPowerSourceStateKey as String] as? String) == (kIOPSACPowerValue as String)
        return BatterySample(
            hasBattery: true,
            level: level,
            charging: (desc[kIOPSIsChargingKey as String] as? Bool) ?? false,
            health: reg.health,
            cycles: reg.cycles,
            toEmpty: positive(kIOPSTimeToEmptyKey as String),
            toFull: positive(kIOPSTimeToFullChargeKey as String),
            onAC: onAC,
            draining: onAC && ((desc[kIOPSCurrentKey as String] as? Int) ?? 0) < 0,
            full: (desc[kIOPSIsChargedKey as String] as? Bool) ?? false
        )
    }

    private static func batteryFromRegistry() -> BatteryRegistryReading {
        guard let battery = SmartBatteryRegistry(), battery.hasBattery else { return BatteryRegistryReading() }
        return BatteryRegistryReading(hasBattery: true, health: battery.health, cycles: battery.int("CycleCount"))
    }

    // MARK: - Network

    private func sampleNetwork() -> NetworkSample? {
        var rx: UInt64 = 0, tx: UInt64 = 0
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0 else { return nil }
        defer { freeifaddrs(addrs) }
        var ptr = addrs
        while let p = ptr {
            let flags = Int32(p.pointee.ifa_flags)
            if let addr = p.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK),
               (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
               let data = p.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                rx &+= UInt64(data.pointee.ifi_ibytes)
                tx &+= UInt64(data.pointee.ifi_obytes)
            }
            ptr = p.pointee.ifa_next
        }
        let timestamp = now().timeIntervalSinceReferenceDate
        defer { prevNet = (rx, tx, timestamp) }
        guard let prev = prevNet, timestamp > prev.time else { return nil }
        let dt = timestamp - prev.time
        return NetworkSample(
            timestamp: timestamp,
            down: rx >= prev.rx ? Double(rx - prev.rx) / dt : 0,
            up: tx >= prev.tx ? Double(tx - prev.tx) / dt : 0,
            sessionID: sessionID
        )
    }

    private func appendNetworkSample(_ sample: NetworkSample) {
        networkHistory.append(sample)
        if networkHistory.count > Self.maximumLiveHistorySamples {
            networkHistory.removeFirst(networkHistory.count - Self.maximumLiveHistorySamples)
        }
        historyDirty = true
    }

    private func pruneHistories(now timestamp: TimeInterval) -> Bool {
        let liveCutoff = timestamp - Self.liveHistoryWindow
        let longCutoff = timestamp - Self.longHistoryWindow
        var changed = false
        changed = Self.prune(&cpuHistory, cutoff: liveCutoff) || changed
        changed = Self.prune(&memHistory, cutoff: liveCutoff) || changed
        changed = Self.prune(&thermalHistory, cutoff: liveCutoff) || changed
        changed = Self.prune(&networkHistory, cutoff: liveCutoff) || changed
        changed = Self.prune(&batteryHistory, cutoff: longCutoff) || changed
        changed = Self.prune(&diskHistory, cutoff: longCutoff) || changed
        return changed
    }

    @discardableResult
    nonisolated private static func prune<S: TimelineSample>(_ history: inout [S], cutoff: TimeInterval) -> Bool {
        let expired = history.prefix { $0.timestamp < cutoff }.count
        guard expired > 0 else { return false }
        history.removeFirst(expired)
        return true
    }

    func checkpointIfNeeded(now timestamp: TimeInterval) {
        guard historyDirty, timestamp - lastCheckpointAt >= Self.checkpointInterval else { return }
        lastCheckpointAt = timestamp
        saveHistory(at: timestamp)
    }

    private func restoreHistory(now timestamp: TimeInterval) {
        if let saved = historyStore.load() {
            apply(saved.normalized(now: timestamp))
            return
        }
        guard let data = defaults.data(forKey: legacyNetworkHistoryKey),
              let legacy = try? Self.legacyDecoder.decode([NetworkSample].self, from: data) else { return }
        var migrated = MonitorHistorySnapshot.empty(savedAt: timestamp)
        migrated.network = legacy
        migrated = migrated.normalized(now: timestamp)
        apply(migrated)
        legacyNetworkMigrationPending = true
        saveHistory(at: timestamp)
    }

    private func apply(_ snapshot: MonitorHistorySnapshot) {
        cpuHistory = snapshot.cpu
        memHistory = snapshot.memory
        batteryHistory = snapshot.battery
        diskHistory = snapshot.disk
        networkHistory = snapshot.network
        thermalHistory = snapshot.thermal
    }

    private func historySnapshot(savedAt timestamp: TimeInterval) -> MonitorHistorySnapshot {
        MonitorHistorySnapshot(
            savedAt: timestamp, cpu: cpuHistory, memory: memHistory, battery: batteryHistory,
            disk: diskHistory, network: networkHistory, thermal: thermalHistory
        ).normalized(now: timestamp)
    }
}
