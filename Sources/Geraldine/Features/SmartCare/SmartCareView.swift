import SwiftUI

struct Finding: Identifiable {
    let id = UUID()
    var title: String
    var detail: String
    var scope: String
    var confidence: Confidence
    var severity: Severity
    var module: Module?
    var actionTitle: String?
    var actionIcon: String

    var isActionable: Bool { module != nil && severity != .good }

    enum Severity {
        case good, warn, bad

        var icon: String {
            switch self {
            case .good: "checkmark.circle.fill"
            case .warn: "exclamationmark.triangle.fill"
            case .bad: "exclamationmark.octagon.fill"
            }
        }
        var color: Color {
            switch self {
            case .good: Theme.good
            case .warn: Theme.warn
            case .bad: Theme.bad
            }
        }
        var penalty: Int {
            switch self {
            case .good: 0
            case .warn: 8
            case .bad: 18
            }
        }
    }

    enum Confidence {
        case high, medium, limited

        var label: String {
            switch self {
            case .high: "High Confidence"
            case .medium: "Medium Confidence"
            case .limited: "Limited Confidence"
            }
        }
        var color: Color {
            switch self {
            case .high: Theme.good
            case .medium: Theme.warn
            case .limited: .secondary
            }
        }
    }
}

struct SmartCareScanExtras: Sendable, Equatable {
    var junk: UInt64
    var startupItems: Int
}

typealias SmartCareScanner = @Sendable (UUID) async -> SmartCareScanExtras

@MainActor
final class SmartCareViewModel: ObservableObject {
    enum Phase: Hashable { case idle, scanning, results }
    @Published var phase: Phase = .idle
    @Published var score = 100
    @Published var findings: [Finding] = []
    @Published var scanDate: Date?
    private var scanID = UUID()
    private var scanTask: Task<Void, Never>?
    private let scanner: SmartCareScanner

    init(scanner: @escaping SmartCareScanner = { _ in await SmartCareViewModel.gather() }) {
        self.scanner = scanner
    }

    var healthLabel: String {
        switch score {
        case 85...: "Great"
        case 60..<85: "Fair"
        default: "Needs Attention"
        }
    }
    var actionableFindings: [Finding] { findings.filter(\.isActionable) }
    var freshnessText: String {
        scanDate.map { "Scanned At \(CachedTimeFormat.shortTime($0))" } ?? "Not Scanned Yet"
    }

    @discardableResult
    func scan() -> UUID {
        let previousTask = scanTask
        previousTask?.cancel()
        let id = UUID()
        scanID = id
        phase = .scanning
        scanDate = nil
        let monitor = AppState.shared.monitor
        let diskFraction = monitor.diskFraction
        let memFraction = monitor.memoryFraction
        let diskTotal = monitor.diskTotal
        let diskFree = max(0, diskTotal - monitor.diskUsed)
        let scanner = scanner
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            if let previousTask { await previousTask.value }
            guard !Task.isCancelled else { return }
            let extras = await scanner(id)
            guard !Task.isCancelled else { return }
            await self?.publish(id: id, diskFraction: diskFraction, memFraction: memFraction,
                                diskTotal: diskTotal, diskFree: diskFree, extras: extras)
        }
        return id
    }

    func cancelScan() {
        guard phase == .scanning else { return }
        scanID = UUID()
        scanTask?.cancel()
        scanDate = nil
        phase = .idle
    }

    func ownedScanTaskForTesting() -> Task<Void, Never>? { scanTask }

    private func publish(id: UUID, diskFraction: Double, memFraction: Double,
                         diskTotal: Double, diskFree: Double, extras: SmartCareScanExtras) {
        guard scanID == id else { return }
        let evaluation = Self.evaluate(diskFraction: diskFraction, memFraction: memFraction,
                                       diskTotal: diskTotal, diskFree: diskFree, extras: extras)
        findings = evaluation.findings
        score = evaluation.score
        scanDate = Date()
        phase = .results
        scanTask = nil
    }

    /// Pure evaluation shared by the live scan and `geraldine smart-care scan`.
    nonisolated static func evaluate(
        diskFraction: Double,
        memFraction: Double,
        diskTotal: Double,
        diskFree: Double,
        extras: SmartCareScanExtras
    ) -> (score: Int, findings: [Finding]) {
        var results: [Finding] = []
        func check(_ flagged: Bool, scope: String, confidence: Finding.Confidence, icon: String,
                   flaggedAs flaggedFinding: (title: String, detail: String, severity: Finding.Severity,
                                              module: Module, action: String),
                   clear: (title: String, detail: String)) {
            results.append(flagged
                ? Finding(title: flaggedFinding.title, detail: flaggedFinding.detail, scope: scope,
                          confidence: confidence, severity: flaggedFinding.severity,
                          module: flaggedFinding.module, actionTitle: flaggedFinding.action, actionIcon: icon)
                : Finding(title: clear.title, detail: clear.detail, scope: scope,
                          confidence: confidence, severity: .good, module: nil, actionTitle: nil, actionIcon: icon))
        }

        if diskTotal <= 0 {
            results.append(Finding(
                title: "Disk Capacity Was Not Available",
                detail: "macOS did not return a usable volume total for this pass.",
                scope: "Live APFS capacity from the startup volume.",
                confidence: .limited, severity: .warn, module: .storage,
                actionTitle: "Open Storage", actionIcon: "chart.pie.fill"
            ))
        } else {
            check(diskFraction > MetricAttentionPolicy.storageUsage,
                  scope: "Live free space on the startup volume.", confidence: .high, icon: "chart.pie.fill",
                  flaggedAs: ("Low On Disk Space",
                              "Only \(Fmt.size(diskFree)) free. Review storage first, then clean selected items.",
                              .bad, .storage, "Review Storage"),
                  clear: ("Plenty Of Disk Space", "\(Fmt.size(diskFree)) free on the startup volume."))
        }

        check(extras.junk > 2_000_000_000,
              scope: "~/Library/Caches, ~/Library/Logs, and ~/.Trash.", confidence: .medium, icon: "sparkles",
              flaggedAs: ("\(Fmt.size(extras.junk)) Of Reviewable Junk",
                          "Caches, logs, and Trash can be reviewed before Geraldine moves or deletes anything.",
                          .warn, .cleanup, "Review Cleanup"),
              clear: ("Little Junk To Clean", "Only \(Fmt.size(extras.junk)) found in the standard cleanup locations."))

        check(memFraction > MetricAttentionPolicy.memoryUsage,
              scope: "Live memory use from Geraldine's system monitor.", confidence: .high, icon: "waveform.path.ecg",
              flaggedAs: ("Memory Is Running High",
                          "\(Fmt.percent(memFraction)) is in use. Check heavy apps before freeing inactive memory.",
                          .warn, .activity, "Open Activity"),
              clear: ("Memory Looks Healthy", "\(Fmt.percent(memFraction)) is in use."))

        check(extras.startupItems > 8,
              scope: "~/Library/LaunchAgents plist count; system launch daemons are not changed here.",
              confidence: .medium, icon: "power",
              flaggedAs: ("\(extras.startupItems) User Launch Agents",
                          "A larger login footprint can slow startup. Open Login Items for the reviewable controls.",
                          .warn, .loginItems, "Review Startup"),
              clear: ("Startup Is Lean", "\(extras.startupItems) user launch agents found."))

        let penalty = results.reduce(0) { $0 + $1.severity.penalty }
        return (score: max(5, 100 - penalty), findings: results.sorted { $0.severity.penalty > $1.severity.penalty })
    }

    nonisolated static func gather() async -> SmartCareScanExtras {
        let home = FileManager.default.homeDirectoryForCurrentUser
        @Sendable func size(_ path: String) -> UInt64 { DiskScan.size(of: home.appendingPathComponent(path)) }
        async let caches = size("Library/Caches")
        async let logs = size("Library/Logs")
        async let trash = size(".Trash")
        let agents = (try? FileManager.default.contentsOfDirectory(
            at: home.appendingPathComponent("Library/LaunchAgents"), includingPropertiesForKeys: nil
        ))?.filter { $0.pathExtension == "plist" }.count ?? 0
        return SmartCareScanExtras(junk: await caches + logs + trash, startupItems: agents)
    }
}

struct SmartCareView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @StateObject private var vm = SmartCareViewModel()
    @State private var queuedFindingIDs = Set<UUID>()
    @State private var displayedScore = 0
    @State private var showResultContext = false
    @State private var revealedFindingCount = 0
    @State private var resultRevealCompleted = false
    @State private var revealTask: Task<Void, Never>?

    private var queuedFindings: [Finding] { vm.findings.filter { queuedFindingIDs.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            ModuleHeader(module: .smartCare) {
                if vm.phase == .results {
                    Button { rescan() } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                }
            }

            WorkflowPhaseHost(phase: vm.phase == .idle) {
                if vm.phase == .idle {
                    CenteredWorkflowState(
                        state: .idle, tint: Theme.accent, icon: "checkmark.seal.fill",
                        markSize: 120, spacing: 18,
                        title: "Smart Care", titleFont: .rounded(24, .bold),
                        message: "One tap checks live disk space, memory use, user caches, logs, Trash, and user launch agents. It suggests review routes; it does not clean anything without you opening the target module.",
                        messageFont: .callout, messageMaxWidth: 500
                    ) {
                        PrimaryButton(title: "Run Smart Care", icon: "sparkles", action: rescan)
                    }
                } else {
                    activeCareBody
                }
            }
        }
        .onAppear { if vm.phase == .idle { rescan() } }
        .onChange(of: vm.phase) { _, phase in
            if phase == .results { beginResultReveal() }
            else if phase == .scanning { resultRevealCompleted = false }
        }
        .onChange(of: reduceMotion) { _, _ in if vm.phase == .results, !resultRevealCompleted { finalizeResultReveal() } }
        .onChange(of: surfaceActive) { _, _ in if vm.phase == .results, !resultRevealCompleted { finalizeResultReveal() } }
        .onDisappear { vm.cancelScan(); revealTask?.cancel(); revealTask = nil }
    }

    private var activeCareBody: some View {
        let scanning = vm.phase == .scanning
        return VStack(spacing: Theme.Spacing.md) {
            Color.clear.frame(height: scanning ? Theme.Spacing.xl : 0).accessibilityHidden(true)

            SmartCareScoreHero(phase: scanning ? .scanning : .results,
                               displayedScore: scanning ? 0 : displayedScore,
                               score: vm.score,
                               tint: scanning ? Theme.Chart.purple : Theme.Chart.health(for: vm.score))
                .padding(.top, scanning ? 0 : Theme.Spacing.xs)

            if scanning {
                Text("Checking Your Mac").font(.rounded(17, .semibold))
                Text("Reading live vitals and the standard care locations. No cleanup action runs during this check.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 440)
                Spacer(minLength: Theme.Spacing.xl)
            } else {
                resultsContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .geraldineAnimation(.standard, value: scanning)
    }

    private var resultsContent: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.lg) {
                if showResultContext {
                    Text("Mac Health: \(vm.healthLabel)")
                        .font(.rounded(20, .semibold))
                        .foregroundStyle(Theme.Chart.health(for: vm.score))
                        .transition(.opacity)
                    SmartCareScanSummary(freshness: vm.freshnessText, actionableCount: vm.actionableFindings.count)
                        .transition(.opacity)
                }

                VStack(spacing: 0) {
                    if !queuedFindings.isEmpty {
                        QueuedActionsCard(
                            findings: queuedFindings,
                            openFirst: { if let first = queuedFindings.first { open(first) } },
                            clear: { GeraldineMotion.perform(.standard, reduceMotion: reduceMotion) { queuedFindingIDs.removeAll() } }
                        )
                        .transition(GeraldineMotion.stateTransition(reduceMotion: reduceMotion))
                    }
                }
                .clipped()
                .animation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion), value: queuedFindingIDs.count)

                VStack(spacing: Theme.Spacing.xs) {
                    ForEach(Array(vm.findings.enumerated()), id: \.element.id) { index, finding in
                        let revealed = index >= min(vm.findings.count, 4) || index < revealedFindingCount
                        FindingRow(finding: finding, isQueued: queuedFindingIDs.contains(finding.id),
                                   toggleQueue: { toggleQueue(for: finding) }, action: { open(finding) })
                            .opacity(revealed ? 1 : 0)
                            .offset(y: reduceMotion || revealed ? 0 : 8)
                            .accessibilityHidden(!revealed)
                            .animation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion),
                                       value: revealedFindingCount)
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.pagePadding)
            .padding(.bottom, Theme.Spacing.xl)
        }
    }

    private func rescan() {
        revealTask?.cancel()
        revealTask = nil
        queuedFindingIDs.removeAll()
        displayedScore = 0
        showResultContext = false
        revealedFindingCount = 0
        resultRevealCompleted = false
        vm.scan()
    }

    private func toggleQueue(for finding: Finding) {
        guard finding.isActionable else { return }
        GeraldineMotion.perform(.standard, reduceMotion: reduceMotion) {
            if queuedFindingIDs.remove(finding.id) == nil { queuedFindingIDs.insert(finding.id) }
        }
    }

    private func open(_ finding: Finding) {
        if let module = finding.module { state.selection = module }
    }

    private func beginResultReveal() {
        revealTask?.cancel(); revealTask = nil
        resultRevealCompleted = false
        displayedScore = reduceMotion ? vm.score : 0
        showResultContext = reduceMotion
        revealedFindingCount = reduceMotion ? vm.findings.count : 0
        guard !reduceMotion, surfaceActive else { finalizeResultReveal(); return }

        let targetScore = vm.score
        let staggeredCount = min(vm.findings.count, 4)
        revealTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled else { return }
            GeraldineMotion.perform(.emphasis, reduceMotion: false) { displayedScore = targetScore }

            try? await Task.sleep(for: .milliseconds(190))
            guard !Task.isCancelled else { return }
            GeraldineMotion.perform(.standard, reduceMotion: false) { showResultContext = true }

            if staggeredCount > 0 {
                for count in 1...staggeredCount {
                    try? await Task.sleep(for: .milliseconds(65))
                    guard !Task.isCancelled else { return }
                    revealedFindingCount = count
                }
            }
            resultRevealCompleted = true
            revealTask = nil
        }
    }

    private func finalizeResultReveal() {
        revealTask?.cancel(); revealTask = nil
        withTransaction(Transaction(animation: nil)) {
            displayedScore = vm.score
            showResultContext = true
            revealedFindingCount = vm.findings.count
            resultRevealCompleted = true
        }
    }
}

private struct SmartCareScoreHero: View {
    enum Phase: Hashable { case scanning, results }

    let phase: Phase
    let displayedScore: Int
    let score: Int
    let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @State private var scanRotation = -90.0
    @State private var sealBreathing = false

    private var isScanning: Bool { phase == .scanning }
    private var ringProgress: Double {
        isScanning || displayedScore == 0 ? 0.28 : max(0.001, min(1, Double(displayedScore) / 100))
    }

    var body: some View {
        let style: AnyShapeStyle = isScanning
            ? AnyShapeStyle(AngularGradient(colors: [tint.opacity(0), tint], center: .center))
            : AnyShapeStyle(tint.gradient)
        ZStack {
            Circle().stroke(Color.primary.opacity(0.08), lineWidth: 14)
            Circle()
                .trim(from: 0, to: ringProgress)
                .stroke(style, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                .rotationEffect(.degrees(isScanning ? scanRotation : -90))
                .shadow(color: tint.opacity(isScanning ? 0.24 : 0.18), radius: 8)
                .animation(
                    isScanning && surfaceActive && !reduceMotion
                        ? GeraldineMotion.spinner(reduceMotion: false)
                        : GeraldineMotion.animation(.standard, reduceMotion: reduceMotion || !surfaceActive),
                    value: scanRotation
                )
                .geraldineAnimation(.emphasis, value: ringProgress)

            if isScanning {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 47, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Theme.accent.gradient)
                    .scaleEffect(reduceMotion || !surfaceActive ? 1 : (sealBreathing ? 1.04 : 0.96))
                    .animation(sealBreathing ? GeraldineMotion.breathing(reduceMotion: false) : nil, value: sealBreathing)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else {
                VStack(spacing: 0) {
                    AnimatedNumberText("\(displayedScore)", value: Double(displayedScore))
                        .font(.rounded(40, .bold)).foregroundStyle(tint)
                    Text("/ 100").font(.caption).foregroundStyle(.secondary)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(width: 180, height: 180)
        .geraldineAnimation(.standard, value: phase)
        .onAppear(perform: updateActivity)
        .onDisappear { scanRotation = -90; sealBreathing = false }
        .onChange(of: phase) { _, _ in updateActivity() }
        .onChange(of: reduceMotion) { _, _ in updateActivity() }
        .onChange(of: surfaceActive) { _, _ in updateActivity() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isScanning ? "Smart Care scan in progress" : "Mac health score")
        .accessibilityValue(phase == .results ? "\(score) out of 100" : "Checking")
    }

    private func updateActivity() {
        let shouldAnimate = isScanning && surfaceActive && !reduceMotion
        scanRotation = shouldAnimate ? 270 : -90
        sealBreathing = shouldAnimate
    }
}

private struct SmartCareScanSummary: View {
    var freshness: String
    var actionableCount: Int

    var body: some View {
        SectionCard(padding: Theme.Spacing.md, cornerRadius: Theme.Radius.card, spacing: 12) {
            HStack(spacing: 10) {
                Label(freshness, systemImage: "clock")
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: "list.bullet.clipboard")
                    AnimatedNumberText("\(actionableCount)", value: Double(actionableCount))
                    Text("Next Step\(actionableCount == 1 ? "" : "s")")
                }
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)

            Divider().opacity(0.5)

            VStack(alignment: .leading, spacing: 6) {
                Label("Scope: startup volume capacity, live memory, user caches/logs/Trash, and user LaunchAgents.", systemImage: "scope")
                Label("Confidence: high for live vitals, medium for best-effort file scans. Protected locations are skipped unless macOS allows access.", systemImage: "checkmark.shield")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct QueuedActionsCard: View {
    var findings: [Finding]
    var openFirst: () -> Void
    var clear: () -> Void

    var body: some View {
        SectionCard(tier: .tinted(Theme.accent), padding: Theme.Spacing.md, cornerRadius: Theme.Radius.card, spacing: 10) {
            HStack {
                Label("Queued Next Steps", systemImage: "checklist").font(.rounded(14, .semibold))
                Spacer()
                Button("Clear", action: clear).font(.caption).buttonStyle(.quiet(Theme.accent))
            }
            ForEach(findings) { finding in
                CareLedgerRow(icon: finding.actionIcon, tint: finding.severity.color,
                              title: finding.actionTitle ?? "Open", detail: finding.title, status: .selected)
            }
            Button(action: openFirst) {
                Label("Open First Queued Step", systemImage: "arrow.forward.circle.fill")
            }
            .buttonStyle(BrandProminentButtonStyle())
        }
    }
}

private struct FindingRow: View {
    var finding: Finding
    var isQueued: Bool
    var toggleQueue: () -> Void
    var action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: finding.severity.icon)
                .font(.title3).foregroundStyle(finding.severity.color).frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(finding.title).font(.rounded(14, .semibold))
                Text(finding.detail).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    StatusPill(title: finding.confidence.label, tint: finding.confidence.color, horizontalPadding: 7)
                    Text(finding.scope).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                }
                if finding.isActionable {
                    HStack(spacing: 8) {
                        Button(action: toggleQueue) {
                            HStack(spacing: 6) {
                                ContextualSymbol(inactive: "plus.circle", active: "checkmark.circle.fill",
                                                 isActive: isQueued, tint: finding.severity.color, size: 14)
                                Text(isQueued ? "Queued" : "Queue")
                            }
                        }
                        .buttonStyle(.soft(finding.severity.color))

                        Button(action: action) {
                            Label(finding.actionTitle ?? "Open", systemImage: finding.actionIcon)
                        }
                        .buttonStyle(BrandProminentButtonStyle())
                    }
                    .font(.caption.weight(.semibold))
                }
            }
            Spacer(minLength: 8)
        }
        .interactiveCard(padding: Theme.Spacing.md, tier: .tinted(finding.severity.color))
    }
}
