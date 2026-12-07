import SwiftUI

@MainActor
final class BatteryViewModel: ObservableObject {
    @Published var detail = BatteryDetail()
    @Published private(set) var history: [ChargeSample] = []
    @Published private(set) var liveHistory: [ChargeSample] = []
    @Published private(set) var chartHistory: [ChargeSample] = []
    @Published var consumers: [EnergyConsumer] = []
    @Published var loadedHistory = false
    @Published var sampling = false

    private var detailTimer: Timer?
    private var consumerTimer: Timer?
    private var detailTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var consumerTask: Task<Void, Never>?
    private var lifecycleID = UUID()
    private var lastHistoryLoad: Date?

    func start() {
        detailTimer?.invalidate()
        consumerTimer?.invalidate()
        cancelInFlightWork()
        loadDetail()
        if !loadedHistory { loadHistory() }
        sampleConsumers()

        let dt = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.loadDetail()
                if let last = self?.lastHistoryLoad, Date().timeIntervalSince(last) >= 300 {
                    self?.loadHistory()
                }
            }
        }
        dt.tolerance = 4
        detailTimer = dt

        let ct = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleConsumers() }
        }
        ct.tolerance = 2
        consumerTimer = ct
    }

    func stop() {
        detailTimer?.invalidate(); detailTimer = nil
        consumerTimer?.invalidate(); consumerTimer = nil
        cancelInFlightWork()
    }

    func loadDetail() {
        detailTask?.cancel()
        detailTask = runScoped({ BatteryInfo.detail() }) { self.detail = $0; self.detailTask = nil }
    }

    func loadHistory() {
        historyTask?.cancel()
        historyTask = runScoped({ BatteryInfo.chargeHistory() }) {
            self.history = $0
            self.rebuildChartHistory()
            self.loadedHistory = true
            self.lastHistoryLoad = Date()
            self.historyTask = nil
        }
    }

    /// Keeps in-process live readings separate from the pmset snapshot.
    func recordLiveReading(level: Double, onAC: Bool, at date: Date = Date()) {
        guard level.isFinite else { return }
        let sample = ChargeSample(date: date, level: min(max(level, 0), 1), onAC: onAC)
        let cutoff = date.addingTimeInterval(-HistoryRange.tenDays.seconds)
        liveHistory = BatteryHistoryPolicy.merge(pmset: [], live: liveHistory + [sample])
            .filter { $0.date >= cutoff }
        rebuildChartHistory()
    }

    /// `top -l 2` blocks for ~2s, so guard against overlapping samples.
    private func sampleConsumers() {
        guard consumerTask == nil else { return }
        sampling = true
        consumerTask = runScoped({ BatteryInfo.energyConsumers(limit: 6) }) {
            self.consumers = $0
            self.sampling = false
            self.consumerTask = nil
        }
    }

    private func runScoped<T: Sendable>(
        _ work: @escaping @Sendable () -> T,
        apply: @escaping @MainActor (T) -> Void
    ) -> Task<Void, Never> {
        let lifecycleID = self.lifecycleID
        return Task { [weak self] in
            let value = await Task.detached(operation: work).value
            guard let self, !Task.isCancelled, self.lifecycleID == lifecycleID else { return }
            apply(value)
        }
    }

    private func cancelInFlightWork() {
        lifecycleID = UUID()
        detailTask?.cancel(); detailTask = nil
        historyTask?.cancel(); historyTask = nil
        consumerTask?.cancel(); consumerTask = nil
        sampling = false
    }

    private func rebuildChartHistory() {
        chartHistory = BatteryHistoryPolicy.merge(pmset: history, live: liveHistory)
    }
}
