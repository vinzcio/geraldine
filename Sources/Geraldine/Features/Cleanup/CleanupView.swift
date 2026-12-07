import SwiftUI

struct CleanupView: View {
    @StateObject private var vm = CleanupViewModel()

    var body: some View {
        ScanCleanupFlow(
            model: vm, module: .cleanup,
            scanningLabel: "Looking For Junk",
            emptyIcon: "checkmark.seal.fill",
            emptyTitle: "No Cleanup Items Found",
            emptyMessage: vm.emptyMessage,
            actionTitle: vm.selectedIncludesTrash ? "Clean Selected" : "Move to Trash",
            confirmation: ScanCleanupConfirmation(
                title: "Remove selected Trash items permanently?",
                confirmTitle: "Permanently Delete Trash Items",
                message: "Items already in the Trash cannot be restored after this. Other selected items will only be moved to the Trash.",
                cancelledNotice: "Cleanup cancelled · Selected files were not changed.",
                isRequired: { [vm] in vm.selectedIncludesTrash }
            ),
            startScan: vm.scan
        ) {
            ScanStart(module: .cleanup,
                      message: "Geraldine will look through your caches, logs, Trash, and old installers — then let you review everything before it moves a single file.",
                      action: vm.scan)
        } reviewAccessory: {
            Text(vm.selectedIncludesTrash
                 ? "Selected Trash items will be permanently deleted. Other selected files move to the Trash."
                 : "Files outside the Trash are moved to the Trash first, so you can restore them from Finder.")
                .font(.caption)
                .foregroundStyle(vm.selectedIncludesTrash ? Theme.bad : .secondary)
                .padding(.horizontal, 16).padding(.bottom, 8)
        }
    }
}

// MARK: - Shared scan-flow states

struct ScanStart: View {
    var module: Module
    var message: String
    var action: () -> Void

    var body: some View {
        CenteredWorkflowState(
            state: .idle, tint: module.tint, icon: module.systemImage,
            markSize: 96, spacing: 18,
            title: "Scan For \(module.title)", titleFont: .rounded(20, .semibold),
            message: message, messageFont: .callout, messageMaxWidth: 420
        ) {
            PrimaryButton(title: "Scan", icon: "magnifyingglass", action: action).padding(.top, 4)
        }
    }
}

struct ScanningState: View {
    var tint: Color
    var icon: String = "sparkles"
    var label: String
    var progressText: String? = nil
    var onCancel: (() -> Void)? = nil

    var body: some View {
        CenteredWorkflowState(
            state: .working, tint: tint, icon: icon, markSize: 76,
            title: label, titleFont: .rounded(16, .medium), titleColor: .secondary,
            message: progressText, messageFont: .caption, messageMaxWidth: 360
        ) {
            if let onCancel { Button("Cancel Scan", action: onCancel).buttonStyle(.soft(tint)) }
        }
    }
}

/// Neutral return notice after a cancelled destructive confirmation.
struct CancellationReturnNotice: View {
    private let motion = MotionGate()
    let message: String

    var body: some View {
        InlineBanner(
            icon: "arrow.uturn.backward.circle.fill", message: message,
            tint: .secondary, textColor: .secondary,
            verticalPadding: Theme.Spacing.xs,
            backgroundColor: Theme.decorativeFill(.secondary, strength: .subtle)
        )
        .transition(GeraldineMotion.stateTransition(reduceMotion: motion.isReduced))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(message)
    }
}

struct ScanEmptyState: View {
    var icon: String
    var title: String
    var message: String
    var tint: Color
    var diagnostics: ScanDiagnostics = .empty
    var actionTitle: String
    var action: () -> Void

    var body: some View {
        CenteredWorkflowState(
            state: diagnostics.hasVisibleIssues ? .warning : .success,
            tint: tint, icon: icon, markSize: 82,
            title: title, titleFont: .rounded(20, .semibold),
            message: message, messageFont: .callout, messageMaxWidth: 420
        ) {
            if diagnostics.hasVisibleIssues {
                ScanDiagnosticsBanner(diagnostics: diagnostics).frame(maxWidth: 460)
            }
            Button(action: action) { Label(actionTitle, systemImage: "arrow.clockwise") }
                .buttonStyle(.soft(tint)).padding(.top, 2)
        }
        .padding(20)
    }
}

struct CleanDoneState: View {
    var result: TrashService.Result?
    var actionTitle = "Scan Again"
    var actionIcon = "arrow.clockwise"
    var again: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            WorkflowMark(state: markState, tint: Theme.good, idleIcon: "sparkles", size: 96)
            CompletionSweep(tint: outcomeTint).frame(width: 180)
            if let r = result, r.removed > 0 {
                HStack(spacing: 5) {
                    Text("Freed")
                    AnimatedNumberText(Fmt.size(r.freed), value: Double(r.freed))
                }
                .font(.rounded(24, .bold))
                Text(resultMessage(r)).font(.callout).foregroundStyle(.secondary)
            } else {
                Text(result?.failures.isEmpty == false ? "Some Items Need Attention" : "All Clean")
                    .font(.rounded(24, .bold))
                Text(result.map(resultMessage) ?? "Nothing to tidy up right now.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            if let failure = result?.failures.first {
                Text("\(failure.url.path): \(failure.message)")
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(3).truncationMode(.middle).frame(maxWidth: 460)
            }
            Button(action: again) { Label(actionTitle, systemImage: actionIcon) }
                .buttonStyle(.soft(outcomeTint)).padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var markState: WorkflowMarkState {
        guard let result else { return .success }
        if result.removed == 0, !result.failures.isEmpty { return .failure }
        return result.failures.isEmpty ? .success : .warning
    }

    private var outcomeTint: Color {
        switch markState {
        case .failure: Theme.bad
        case .warning: Theme.warn
        case .success, .idle, .working: Theme.good
        }
    }

    private func resultMessage(_ result: TrashService.Result) -> String {
        var parts: [String] = []
        if result.trashed > 0 {
            parts.append("\(result.trashed) item\(result.trashed == 1 ? "" : "s") moved to the Trash")
        }
        if result.permanentlyDeleted > 0 {
            parts.append("\(result.permanentlyDeleted) item\(result.permanentlyDeleted == 1 ? "" : "s") permanently deleted")
        }
        if parts.isEmpty {
            parts.append("\(result.removed) item\(result.removed == 1 ? "" : "s") cleaned")
        }
        if !result.failures.isEmpty {
            parts.append("\(result.failures.count) failed or needed permission")
        }
        return parts.joined(separator: " · ")
    }
}

private struct CompletionSweep: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tint: Color
    @State private var completed = false

    var body: some View {
        Capsule()
            .fill(LinearGradient(colors: [tint.opacity(0.08), tint, tint.opacity(0.08)],
                                 startPoint: .leading, endPoint: .trailing))
            .frame(height: 2)
            .scaleEffect(x: reduceMotion || completed ? 1 : 0.08, anchor: .leading)
            .opacity(completed ? 0.65 : 0)
            .onAppear { GeraldineMotion.perform(.emphasis, reduceMotion: reduceMotion) { completed = true } }
    }
}
