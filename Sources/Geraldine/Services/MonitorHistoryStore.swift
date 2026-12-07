import Foundation

protocol MonitorHistoryStoring {
    func load() -> MonitorHistorySnapshot?
    func save(_ snapshot: MonitorHistorySnapshot) throws
}

struct MonitorHistorySnapshot: Codable, Equatable {
    static let currentVersion = 1

    private struct SampleIdentity: Hashable { var timestamp: TimeInterval; var sessionID: UUID? }
    private struct CadenceBucket: Hashable { var index: Int64; var sessionID: UUID? }

    var version: Int = Self.currentVersion
    var savedAt: TimeInterval
    var cpu: [MetricSample]
    var memory: [MetricSample]
    var battery: [MetricSample]
    var disk: [MetricSample]
    var network: [NetworkSample]
    var thermal: [MetricSample]

    static func empty(savedAt: TimeInterval) -> Self {
        Self(savedAt: savedAt, cpu: [], memory: [], battery: [], disk: [], network: [], thermal: [])
    }

    func normalized(now: TimeInterval) -> Self {
        let live = SystemMonitor.liveHistoryWindow
        let long = SystemMonitor.longHistoryWindow
        let cadence = SystemMonitor.longHistorySampleInterval
        return Self(
            savedAt: min(savedAt, now),
            cpu: Self.normalize(cpu, now: now, window: live),
            memory: Self.normalize(memory, now: now, window: live),
            battery: Self.normalize(battery, now: now, window: long, minimumInterval: cadence),
            disk: Self.normalize(disk, now: now, window: long, minimumInterval: cadence),
            network: Self.normalize(network, now: now, window: live),
            thermal: Self.normalize(thermal, now: now, window: live)
        )
    }

    /// Drops non-finite/out-of-window samples, keeps last per (timestamp, session),
    /// sorts chronologically, and bounds count.
    private static func normalize<S: FiniteTimelineSample>(
        _ samples: [S], now: TimeInterval, window: TimeInterval, minimumInterval: TimeInterval = 0
    ) -> [S] {
        let cutoff = now - window
        var byIdentity: [SampleIdentity: S] = [:]
        for sample in samples where sample.timestamp.isFinite && sample.hasFiniteValues
            && sample.timestamp >= cutoff && sample.timestamp <= now {
            byIdentity[SampleIdentity(timestamp: sample.timestamp, sessionID: sample.sessionID)] = sample
        }
        let sorted = byIdentity.values.sorted(by: chronological)
        guard minimumInterval > 0 else { return Array(sorted.suffix(SystemMonitor.maximumLiveHistorySamples)) }
        var byBucket: [CadenceBucket: S] = [:]
        for sample in sorted {
            let bucket = Int64((sample.timestamp / minimumInterval).rounded(.down))
            byBucket[CadenceBucket(index: bucket, sessionID: sample.sessionID)] = sample
        }
        return Array(byBucket.values.sorted(by: chronological).suffix(SystemMonitor.maximumLongHistorySamples))
    }

    private static func chronological<S: TimelineSample>(_ lhs: S, _ rhs: S) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        return (lhs.sessionID?.uuidString ?? "") < (rhs.sessionID?.uuidString ?? "")
    }
}

protocol FiniteTimelineSample: TimelineSample { var hasFiniteValues: Bool { get } }
extension MetricSample: FiniteTimelineSample { var hasFiniteValues: Bool { value.isFinite } }
extension NetworkSample: FiniteTimelineSample { var hasFiniteValues: Bool { down.isFinite && up.isFinite } }

struct MonitorHistoryStore: MonitorHistoryStoring {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    let fileURL: URL
    private let fileManager: FileManager

    init(fileURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.fileURL = fileURL ?? Self.defaultFileURL(fileManager: fileManager)
    }

    func load() -> MonitorHistorySnapshot? {
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? Self.decoder.decode(MonitorHistorySnapshot.self, from: data),
              snapshot.version == MonitorHistorySnapshot.currentVersion else { return nil }
        return snapshot
    }

    func save(_ snapshot: MonitorHistorySnapshot) throws {
        try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(snapshot).write(to: fileURL, options: .atomic)
    }

    private static func defaultFileURL(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent(SupportDirectory.folderName, isDirectory: true)
            .appendingPathComponent("monitor-history-v1.json", isDirectory: false)
    }
}
