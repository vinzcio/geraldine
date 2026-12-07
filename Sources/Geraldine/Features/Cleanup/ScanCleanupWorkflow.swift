import SwiftUI

enum ScanCleanupPhase: Hashable { case idle, scanning, results, cleaning, done }

/// Shared lifecycle for review-then-trash scan modules (Cleanup, Privacy, Large Files).
@MainActor
class ScanCleanupModel: ObservableObject {
    typealias Phase = ScanCleanupPhase
    typealias Work = @Sendable (_ progress: @escaping @Sendable (String) async -> Void) async -> ScanReport

    @Published var phase: Phase = .idle
    @Published var groups: [ScanGroup] = []
    @Published var selection: Set<String> = []
    @Published var result: TrashService.Result?
    @Published var diagnostics: ScanDiagnostics = .empty
    @Published private(set) var scanProgressText: String?

    private var scanTask: Task<ScanReport, Never>?
    private var scanID = UUID()

    var selectedItems: [ScanItem] { groups.items(in: selection) }

    func startScan(progress initialProgress: String, preselectSafeItems: Bool, _ work: @escaping Work) {
        scanTask?.cancel()
        let id = UUID()
        scanID = id
        diagnostics = .empty
        result = nil
        scanProgressText = initialProgress
        phase = .scanning
        let (progress, continuation) = AsyncStream<String>.makeStream()
        Task { [weak self] in
            for await text in progress {
                guard let self else { return }
                if self.scanID == id, self.phase == .scanning { self.scanProgressText = text }
            }
        }
        let worker = Task.detached(priority: .userInitiated) {
            let report = await work { continuation.yield($0) }
            continuation.finish()
            return report
        }
        scanTask = worker
        Task {
            let report = await worker.value
            guard self.scanID == id else { return }
            self.scanTask = nil
            self.groups = report.groups
            self.selection = preselectSafeItems ? report.groups.defaultSelection : []
            self.diagnostics = report.diagnostics
            self.phase = .results
        }
    }

    func cancelScan() {
        retireScan()
        diagnostics = .cancelledScan()
        phase = .results
    }

    func clean() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        phase = .cleaning
        Task {
            self.result = await Task.detached { TrashService.clean(items) }.value
            self.phase = .done
        }
    }

    func reset() {
        retireScan()
        result = nil
        diagnostics = .empty
        phase = .idle
    }

    private func retireScan() {
        scanID = UUID()
        scanTask?.cancel()
        scanTask = nil
        groups = []
        selection = []
    }
}

struct ScanCleanupConfirmation {
    var title: String
    var confirmTitle: String
    var message: String
    var cancelledNotice: String
    var isRequired: () -> Bool
}

/// Auto-dismissing notice following a cancelled destructive confirmation.
struct CancellationNoticeState: DynamicProperty {
    @State private var message: String?
    @State private var clearTask: Task<Void, Never>?

    var current: String? { message }

    func clear() {
        clearTask?.cancel(); clearTask = nil; message = nil
    }

    func note(_ text: String) {
        clearTask?.cancel()
        message = text
        clearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled, message == text else { return }
            message = nil; clearTask = nil
        }
    }

    func cancelPendingClear() { clearTask?.cancel() }
}

/// Shared page for review-then-trash scan modules.
struct ScanCleanupFlow<Model: ScanCleanupModel, Idle: View, ReviewAccessory: View>: View {
    @ObservedObject var model: Model
    let module: Module
    let scanningLabel: String
    let scanningIcon: String
    let emptyIcon: String
    let emptyTitle: String
    let emptyMessage: String
    let rescanTitle: String
    let emptyActionTitle: String
    let rescanStartsScan: Bool
    let actionTitle: String
    let confirmation: ScanCleanupConfirmation?
    let startScan: () -> Void
    let idle: Idle
    let accessoryOnTop: Bool
    let reviewAccessory: ReviewAccessory

    @State private var showConfirmation = false
    private var cancellation = CancellationNoticeState()

    init(model: Model, module: Module, scanningLabel: String, scanningIcon: String = "sparkles",
         emptyIcon: String, emptyTitle: String, emptyMessage: String,
         rescanTitle: String = "Rescan", emptyActionTitle: String = "Scan Again",
         rescanStartsScan: Bool = true, actionTitle: String = "Move to Trash",
         confirmation: ScanCleanupConfirmation? = nil, startScan: @escaping () -> Void,
         accessoryOnTop: Bool = false,
         @ViewBuilder idle: () -> Idle, @ViewBuilder reviewAccessory: () -> ReviewAccessory) {
        self.model = model
        self.module = module
        self.scanningLabel = scanningLabel
        self.scanningIcon = scanningIcon
        self.emptyIcon = emptyIcon
        self.emptyTitle = emptyTitle
        self.emptyMessage = emptyMessage
        self.rescanTitle = rescanTitle
        self.emptyActionTitle = emptyActionTitle
        self.rescanStartsScan = rescanStartsScan
        self.actionTitle = actionTitle
        self.confirmation = confirmation
        self.startScan = startScan
        self.accessoryOnTop = accessoryOnTop
        self.idle = idle()
        self.reviewAccessory = reviewAccessory()
    }

    private enum VisualPhase: Hashable { case idle, scanning, review, done }
    private var visualPhase: VisualPhase {
        switch model.phase {
        case .idle: .idle
        case .scanning: .scanning
        case .results, .cleaning: .review
        case .done: .done
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ModuleHeader(module: module) {
                if model.phase == .results || model.phase == .done {
                    Button(action: rescan) { Label(rescanTitle, systemImage: "arrow.clockwise") }
                        .buttonStyle(.soft(module.tint))
                }
            }

            WorkflowPhaseHost(phase: visualPhase) {
                switch model.phase {
                case .idle:
                    idle
                case .scanning:
                    ScanningState(tint: module.tint, icon: scanningIcon, label: scanningLabel,
                                  progressText: model.scanProgressText, onCancel: model.cancelScan)
                case .results, .cleaning:
                    if model.groups.isEmpty {
                        ScanEmptyState(icon: emptyIcon, title: emptyTitle, message: emptyMessage,
                                       tint: module.tint, diagnostics: model.diagnostics,
                                       actionTitle: emptyActionTitle, action: rescan)
                    } else {
                        review
                    }
                case .done:
                    CleanDoneState(result: model.result, again: rescan)
                }
            }
        }
        .confirmationDialog(confirmation?.title ?? "", isPresented: $showConfirmation) {
            if let confirmation {
                Button(confirmation.confirmTitle, role: .destructive, action: beginClean)
                Button("Cancel", role: .cancel) { cancellation.note(confirmation.cancelledNotice) }
            }
        } message: {
            if let confirmation { Text(confirmation.message) }
        }
        .onDisappear { cancellation.cancelPendingClear() }
    }

    private var review: some View {
        VStack(spacing: 0) {
            if accessoryOnTop { reviewAccessory }
            ScanResultsView(groups: model.groups, selection: $model.selection,
                            diagnostics: model.diagnostics, actionTitle: actionTitle,
                            isBusy: model.phase == .cleaning) {
                if confirmation?.isRequired() == true {
                    cancellation.clear()
                    showConfirmation = true
                } else {
                    beginClean()
                }
            }
            if let message = cancellation.current {
                CancellationReturnNotice(message: message).padding(.horizontal, 16).padding(.bottom, 8)
            }
            if !accessoryOnTop { reviewAccessory }
        }
        .geraldineAnimation(.standard, value: cancellation.current)
    }

    private func rescan() {
        cancellation.clear()
        model.reset()
        if rescanStartsScan { startScan() }
    }

    private func beginClean() {
        cancellation.clear()
        model.clean()
    }
}
