import SwiftUI
import AppKit

struct StorageCapacity: Equatable {
    var total: Double
    var free: Double

    init(total: Double, free: Double) {
        self.total = max(0, total)
        self.free = min(max(0, free), self.total)
    }

    var used: Double { max(0, total - free) }
    var usedFraction: Double { total > 0 ? used / total : 0 }
}

struct StorageCategory: Identifiable {
    var label: String
    var detail: String
    var value: Double
    var color: Color
    var chartColor: Color
    var confidence: Confidence
    var route: Route

    var id: String { label }

    enum Confidence: Equatable {
        case measured, derived
        var label: String { self == .measured ? "Measured" : "Estimated" }
        var color: Color { self == .measured ? Theme.good : Theme.warn }
    }

    enum Route {
        case reveal(URL)
        case module(Module)
        case none
    }
}

@MainActor
final class StorageViewModel: ObservableObject {
    enum Status: Hashable { case idle, ready, cancelled, failed(String) }

    enum MeasurementStage: String, Hashable {
        case applications = "Measuring Applications"
        case personalFiles = "Measuring Personal Folders"
        case library = "Measuring The User Library"
        case finalizing = "Calculating System And Other"
    }

    @Published private(set) var capacity: StorageCapacity?
    @Published private(set) var loading = false
    @Published private(set) var categories: [StorageCategory] = []
    @Published private(set) var scannedAt: Date?
    @Published private(set) var status: Status = .idle
    @Published private(set) var measurementStage: MeasurementStage = .applications

    private var scanID = UUID()
    private var progressTask: Task<Void, Never>?
    private var workerTask: Task<Result, Never>?
    private var scanTask: Task<Void, Never>?

    var freshnessText: String {
        guard let scannedAt else { return loading ? "Measurement In Progress" : "Not Measured Yet" }
        return "Measured At \(CachedTimeFormat.shortTime(scannedAt))"
    }

    var measuredText: String {
        let measured = categories.filter { $0.confidence == .measured }.reduce(0) { $0 + $1.value }
        return measured > 0 ? "\(Fmt.size(measured)) Directly Measured" : "Waiting For Folder Measurements"
    }

    func load() {
        cancel()
        guard let capacity = Self.readCapacity() else {
            self.capacity = nil
            status = .failed("macOS did not return a usable APFS capacity for the startup volume.")
            return
        }

        let id = UUID()
        scanID = id
        self.capacity = capacity
        loading = true
        status = .idle
        measurementStage = .applications

        let (progress, continuation) = AsyncStream<ScanProgress>.makeStream()
        progressTask = Task { [weak self] in
            for await update in progress {
                guard let self, self.scanID == id else { return }
                self.measurementStage = update.stage
                self.categories = update.categories
            }
        }

        let worker = Task.detached(priority: .userInitiated) {
            let result = await Self.compute(capacity: capacity) { continuation.yield($0) }
            continuation.finish()
            return result
        }
        workerTask = worker

        scanTask = Task { [weak self] in
            let result = await worker.value
            guard let self, self.scanID == id, !Task.isCancelled else { return }
            self.workerTask = nil; self.progressTask = nil; self.scanTask = nil
            self.loading = false
            guard !result.cancelled else { return }
            self.categories = result.categories
            self.scannedAt = Date()
            self.status = .ready
        }
    }

    func cancel() {
        let wasLoading = loading
        scanID = UUID()
        workerTask?.cancel(); progressTask?.cancel(); scanTask?.cancel()
        workerTask = nil; progressTask = nil; scanTask = nil
        loading = false
        if wasLoading { status = .cancelled }
    }

    nonisolated static func readCapacity() -> StorageCapacity? {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey
        ])
        guard let total = values?.volumeTotalCapacity, total > 0 else { return nil }
        let free = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init) ?? 0
        return StorageCapacity(total: Double(total), free: Double(max(0, free)))
    }

    private struct ScanProgress {
        var stage: MeasurementStage
        var categories: [StorageCategory]
    }

    private struct Result {
        var categories: [StorageCategory] = []
        var cancelled = false
    }

    /// One-shot measurement for the terminal control surface.
    nonisolated static func measureForControl() async -> (capacity: StorageCapacity, categories: [StorageCategory])? {
        guard let capacity = readCapacity() else { return nil }
        let result = await compute(capacity: capacity) { _ in }
        return (capacity, result.categories)
    }

    nonisolated private static func compute(
        capacity: StorageCapacity,
        progress: @escaping @Sendable (ScanProgress) async -> Void
    ) async -> Result {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let applicationsURL = URL(fileURLWithPath: "/Applications")
        let systemApplicationsURL = URL(fileURLWithPath: "/System/Applications")
        let documentsURL = home.appendingPathComponent("Documents")
        let desktopURL = home.appendingPathComponent("Desktop")
        let downloadsURL = home.appendingPathComponent("Downloads")
        let libraryURL = home.appendingPathComponent("Library")
        var categories: [StorageCategory] = []

        func appendIfPresent(_ category: StorageCategory) {
            if category.value > 0 { categories.append(category) }
        }
        @Sendable func measure(_ url: URL) -> Double {
            Double(DiskScan.size(of: url, includingPackageContents: true))
        }

        async let applications = measure(applicationsURL) + measure(systemApplicationsURL)
        async let documents = measure(documentsURL)
        async let desktop = measure(desktopURL)
        async let downloads = measure(downloadsURL)
        async let library = measure(libraryURL)

        await progress(ScanProgress(stage: .applications, categories: categories))
        let applicationsSize = await applications
        guard !Task.isCancelled else { return Result(categories: categories, cancelled: true) }
        appendIfPresent(StorageCategory(
            label: "Applications", detail: "Apps installed for you and by macOS.",
            value: applicationsSize, color: Theme.accent, chartColor: Theme.Chart.purple,
            confidence: .measured, route: .reveal(applicationsURL)
        ))

        await progress(ScanProgress(stage: .personalFiles, categories: categories))
        let personal: [(String, String, URL, Color, Color, Double)] = [
            ("Documents", "Files in your Documents folder.", documentsURL, Theme.accent2, Theme.Chart.blue, await documents),
            ("Desktop", "Files and folders on your Desktop.", desktopURL, Theme.aqua, Theme.Chart.mint, await desktop),
            ("Downloads", "Files waiting in Downloads.", downloadsURL, Theme.orange, Theme.Chart.orange, await downloads)
        ]
        for (label, detail, url, color, chartColor, value) in personal {
            guard !Task.isCancelled else { return Result(categories: categories, cancelled: true) }
            appendIfPresent(StorageCategory(label: label, detail: detail, value: value, color: color,
                                            chartColor: chartColor, confidence: .measured, route: .reveal(url)))
            await progress(ScanProgress(stage: .personalFiles, categories: categories))
        }

        await progress(ScanProgress(stage: .library, categories: categories))
        let librarySize = await library
        guard !Task.isCancelled else { return Result(categories: categories, cancelled: true) }
        appendIfPresent(StorageCategory(
            label: "User Library", detail: "App support, containers, caches, and logs Geraldine can read.",
            value: librarySize, color: Theme.green, chartColor: Theme.Chart.green,
            confidence: .measured, route: .reveal(libraryURL)
        ))

        await progress(ScanProgress(stage: .finalizing, categories: categories))
        let measured = categories.reduce(0) { $0 + $1.value }
        appendIfPresent(StorageCategory(
            label: "System And Other",
            detail: "macOS, snapshots, protected data, other users, and unmeasured locations.",
            value: max(0, capacity.used - measured), color: Theme.slate, chartColor: Theme.Chart.plum,
            confidence: .derived, route: .none
        ))
        return Result(categories: categories)
    }
}

struct StorageView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var vm = StorageViewModel()

    var body: some View {
        VStack(spacing: 0) {
            ModuleHeader(module: .storage) {
                Button { vm.load() } label: {
                    Label(vm.loading ? "Measuring" : "Rescan", systemImage: "arrow.clockwise")
                }
                .disabled(vm.loading)
            }
            .frame(maxWidth: Theme.Layout.readingMaxWidth)
            .frame(maxWidth: .infinity)

            if let capacity = vm.capacity {
                ScrollView {
                    VStack(spacing: Theme.Layout.pageSpacing) {
                        StorageCapacityHero(capacity: capacity).geraldineEntrance()
                        StorageRouteButton(icon: "sparkles", title: "Free Up Space",
                                           detail: "Review safe cleanup candidates.",
                                           tint: Module.cleanup.tint) { state.open(.cleanup) }
                            .geraldineEntrance(delay: 0.06, distance: 6)
                        StorageBreakdownCard(
                            categories: vm.categories, freshness: vm.freshnessText, measured: vm.measuredText,
                            stage: vm.measurementStage, isLoading: vm.loading, isComplete: vm.status == .ready,
                            cancel: vm.cancel, open: open
                        )
                        .geraldineEntrance(delay: 0.12, distance: 6)
                    }
                    .padding(.horizontal, Theme.Layout.pagePadding)
                    .frame(maxWidth: Theme.Layout.readingMaxWidth)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.xl)
                }
            } else if case .failed(let message) = vm.status {
                CenteredWorkflowState(
                    state: .failure, tint: Module.storage.tint, icon: "externaldrive.badge.xmark",
                    markSize: 86, title: "Storage Could Not Be Read", titleFont: .rounded(20, .semibold),
                    message: message, messageFont: .callout, messageMaxWidth: 420
                ) {
                    PrimaryButton(title: "Try Again", icon: "arrow.clockwise", action: vm.load)
                }
            } else {
                ScanningState(tint: Module.storage.tint, icon: Module.storage.systemImage,
                              label: "Reading Your Startup Disk")
            }
        }
        .onAppear { if vm.capacity == nil { vm.load() } }
        .onDisappear { vm.cancel() }
    }

    private func open(_ route: StorageCategory.Route) {
        switch route {
        case .reveal(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .module(let module): state.open(module)
        case .none: break
        }
    }
}

private struct StorageCapacityHero: View {
    let capacity: StorageCapacity
    private var tint: Color { Theme.Chart.status(for: capacity.usedFraction) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Theme.Spacing.xl) { capacityRing; summary }
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) { capacityRing.frame(maxWidth: .infinity); summary }
        }
        .card(padding: Theme.Spacing.xl, tier: .tinted(Module.storage.tint))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Startup disk")
        .accessibilityValue("\(Fmt.size(capacity.free)) available of \(Fmt.size(capacity.total)), \(Fmt.percent(capacity.usedFraction)) used")
    }

    private var capacityRing: some View {
        DonutChart(
            segments: [
                DonutSegment(label: "Used", value: capacity.used, color: tint),
                DonutSegment(label: "Available", value: capacity.free, color: Theme.Chart.silver)
            ],
            centerTitle: Fmt.size(capacity.free), centerSubtitle: "Available",
            lineWidth: 26, centerTitleColor: Theme.Chart.silver
        )
        .frame(width: 184, height: 184)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Label("Startup Disk", systemImage: "internaldrive.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            AnimatedNumberText(Fmt.percent(capacity.usedFraction), value: capacity.usedFraction * 100)
                .font(.rounded(28, .bold).monospacedDigit())
                .contentTransition(.numericText())
                .foregroundStyle(MetricPresentationPolicy.usageReadoutColor(capacity.usedFraction))
            Text("of the startup disk is in use").font(.callout).foregroundStyle(.secondary)
            StatBar(fraction: capacity.usedFraction, tint: tint, height: 8)
            HStack(spacing: Theme.Spacing.lg) {
                capacityMetric("Available", value: capacity.free, color: Theme.Chart.silver)
                capacityMetric("Used", value: capacity.used, color: tint)
                capacityMetric("Total", value: capacity.total, color: .secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func capacityMetric(_ title: String, value: Double, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            AnimatedNumberText(Fmt.size(value), value: value)
                .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(color)
        }
    }
}

private struct StorageBreakdownCard: View {
    var categories: [StorageCategory]
    var freshness: String
    var measured: String
    var stage: StorageViewModel.MeasurementStage
    var isLoading: Bool
    var isComplete: Bool
    var cancel: () -> Void
    var open: (StorageCategory.Route) -> Void

    var body: some View {
        SectionCard(padding: Theme.Spacing.lg, cornerRadius: Theme.Radius.card) {
            HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Folder Breakdown").font(.rounded(17, .semibold))
                    Text(isLoading ? stage.rawValue : "\(freshness) · \(measured)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: Theme.Spacing.sm)
                if isLoading {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Button("Stop", action: cancel).buttonStyle(.quiet(Theme.warn)).minimumHitArea()
                    }
                } else if isComplete {
                    Label("Complete", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.good)
                } else {
                    Label("Stopped", systemImage: "pause.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.warn)
                }
            }

            if categories.isEmpty, isLoading {
                HStack(spacing: Theme.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stage.rawValue).font(.callout.weight(.semibold))
                        Text("Capacity is ready while Geraldine measures readable folders.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(categories.enumerated()), id: \.element.id) { index, category in
                        if index > 0 { Divider().padding(.leading, 22) }
                        StorageCategoryRow(category: category, open: open).padding(.vertical, Theme.Spacing.sm)
                    }
                }
            }
        }
    }
}

private struct StorageCategoryRow: View {
    var category: StorageCategory
    var open: (StorageCategory.Route) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.sm) {
            Circle().fill(category.chartColor).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(category.label).font(.callout.weight(.semibold))
                    StatusPill(title: category.confidence.label, tint: category.confidence.color,
                               horizontalPadding: 6, verticalPadding: 2)
                }
                Text(category.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: Theme.Spacing.sm)
            VStack(alignment: .trailing, spacing: 4) {
                AnimatedNumberText(Fmt.size(category.value), value: category.value)
                    .font(.callout.weight(.medium).monospacedDigit()).foregroundStyle(category.chartColor)
                if let action = actionLabel {
                    Button { open(category.route) } label: { Label(action.title, systemImage: action.icon) }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.quiet(category.color))
                        .minimumHitArea()
                }
            }
        }
    }

    private var actionLabel: (title: String, icon: String)? {
        switch category.route {
        case .reveal: ("Reveal", "arrow.up.forward.app")
        case .module(let module): ("Open", module.systemImage)
        case .none: nil
        }
    }
}

private struct StorageRouteButton: View {
    var icon: String
    var title: String
    var detail: String
    var tint: Color
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.sm) {
                ModuleGlyph(systemImage: icon, tint: tint, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.rounded(14, .semibold)).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: Theme.Spacing.xs)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.actionableCard(padding: Theme.Spacing.sm, tier: .tinted(tint)))
    }
}
