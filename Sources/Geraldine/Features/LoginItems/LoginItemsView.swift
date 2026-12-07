import AppKit
import SwiftUI

struct LoginItemsView: View {
    @StateObject private var vm = LoginItemsViewModel()
    @State private var pendingRemoval: LaunchItem?
    @State private var expandedLockedItems: Set<String> = []

    private enum Phase: Hashable { case scanning, empty, ledger }
    private var phase: Phase {
        if vm.loading && vm.items.isEmpty { return .scanning }
        return vm.items.isEmpty ? .empty : .ledger
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenContent(widthRole: .readable) {
                PageHeader(module: .loginItems, style: .utility) {
                    Label("Changes Apply At Next Login", systemImage: "clock.arrow.circlepath")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            WorkflowPhaseHost(phase: phase) {
                switch phase {
                case .scanning:
                    ScanningState(tint: Module.loginItems.tint, icon: Module.loginItems.systemImage,
                                  label: "Reading startup items…")
                case .empty:
                    ScanEmptyState(
                        icon: "powerplug", title: "No Login Items Found",
                        message: vm.diagnostics.hasVisibleIssues
                            ? "Geraldine could not read every startup item location."
                            : "No editable or system startup items were found.",
                        tint: Module.loginItems.tint, diagnostics: vm.diagnostics,
                        actionTitle: "Check Again", action: vm.load
                    )
                case .ledger:
                    ledger
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { if vm.items.isEmpty { vm.load() } }
        .confirmationDialog("Remove login item?", isPresented: .isPresent($pendingRemoval),
                            presenting: pendingRemoval) { item in
            Button("Move Login Item to Trash", role: .destructive) { vm.remove(item) }
            Button("Cancel", role: .cancel) { vm.noteRemovalCancelled(item) }
        } message: { _ in
            Text("This moves the selected LaunchAgent plist to the Trash. The app or helper will stop launching automatically at your next login.")
        }
    }

    private var ledger: some View {
        VStack(spacing: 0) {
            statusBanner

            List {
                ForEach(LaunchItem.Scope.allCases, id: \.self) { scope in
                    let rows = vm.items(in: scope)
                    if !rows.isEmpty {
                        Section {
                            ForEach(rows) { item in
                                LoginItemLedgerRow(
                                    item: item,
                                    actionState: vm.actionState(for: item),
                                    explanationExpanded: expandedLockedItems.contains(item.id),
                                    toggle: { vm.toggle(item) },
                                    remove: { pendingRemoval = item },
                                    toggleExplanation: {
                                        if expandedLockedItems.remove(item.id) == nil {
                                            expandedLockedItems.insert(item.id)
                                        }
                                    }
                                )
                                .listRowInsets(EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                            }
                        } header: {
                            HStack(spacing: Theme.Spacing.xs) {
                                Text(scope.rawValue)
                                Spacer()
                                Text("\(rows.count)")
                                    .font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .font(.geraldineLabel).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
        .geraldineAnimation(.standard, value: vm.latestOutcome?.id)
    }

    @ViewBuilder private var statusBanner: some View {
        if let outcome = vm.latestOutcome {
            let (icon, tint): (String, Color) = switch outcome.kind {
            case .success: ("checkmark.circle.fill", Theme.good)
            case .failure: ("xmark.octagon.fill", Theme.bad)
            case .cancelled: ("arrow.uturn.backward.circle", .secondary)
            }
            InlineBanner(icon: icon, message: outcome.message, tint: tint)
                .padding(.horizontal, Theme.Layout.pagePadding)
                .padding(.bottom, Theme.Spacing.xs)
                .transition(.opacity)
        } else if let lastError = vm.lastError {
            InlineBanner(icon: "exclamationmark.triangle.fill", message: lastError,
                         tint: Theme.warn, textColor: .secondary, font: .caption)
                .padding(.horizontal, Theme.Layout.pagePadding)
                .padding(.bottom, Theme.Spacing.xs)
        } else if vm.diagnostics.hasVisibleIssues {
            ScanDiagnosticsBanner(diagnostics: vm.diagnostics)
                .padding(.horizontal, Theme.Layout.pagePadding)
                .padding(.bottom, Theme.Spacing.xs)
        }
    }
}

private struct LoginItemLedgerRow: View {
    let item: LaunchItem
    let actionState: LoginItemActionState?
    let explanationExpanded: Bool
    let toggle: () -> Void
    let remove: () -> Void
    let toggleExplanation: () -> Void

    @State private var isHovered = false

    private var rowTint: Color { item.editable ? Module.loginItems.tint : .secondary }

    var body: some View {
        CareLedgerRow(tint: rowTint, title: item.displayName, detail: detail, status: ledgerStatus) {
            if let appURL = item.appURL {
                FileIconPlate(url: appURL, size: 36).accessibilityHidden(true)
            } else {
                MonogramPlate(text: item.displayName, tint: rowTint, size: 36)
            }
        } accessory: {
            accessory
        }
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(rowBackground)
        }
        .onHover { isHovered = $0 }
        .geraldineAnimation(.quick, value: isHovered)
        .geraldineAnimation(.standard, value: actionState)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var accessory: some View {
        if actionState == .working {
            ProgressView().controlSize(.small)
                .frame(width: 72, height: Theme.Layout.minimumHitArea)
                .accessibilityLabel("Updating \(item.displayName)")
        } else if item.editable {
            HStack(spacing: Theme.Spacing.xs) {
                Toggle("", isOn: Binding(get: { item.enabled }, set: { _ in toggle() }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .help(item.enabled ? "Disable \(item.displayName)" : "Enable \(item.displayName)")
                Button(action: remove) { Image(systemName: "trash") }
                    .buttonStyle(.quiet(Theme.bad))
                    .help("Remove this startup item")
                    .accessibilityLabel("Remove \(item.displayName)")
            }
        } else {
            Button(action: toggleExplanation) {
                HStack(spacing: 5) {
                    Text("System").font(.caption2.weight(.semibold))
                    ContextualSymbol(inactive: "info.circle", active: "chevron.up.circle",
                                     isActive: explanationExpanded, tint: .secondary, size: 12)
                }
            }
            .buttonStyle(.quiet())
            .help(explanationExpanded ? "Hide locked-item explanation" : "Explain why this item is locked")
        }
    }

    private var detail: String? {
        if !item.editable && explanationExpanded {
            return "Managed by macOS or an administrator. Geraldine can inspect this item but cannot change it."
        }
        if item.label != item.displayName { return item.label }
        if !item.program.isEmpty { return item.program }
        return item.enabled ? "Enabled For Your Account" : "Disabled By Geraldine"
    }

    private var ledgerStatus: LedgerStatus {
        switch actionState {
        case .working: .working
        case .success, .failure, .cancelled: .neutral
        case nil: item.enabled && item.editable ? .selected : .neutral
        }
    }

    private var rowBackground: Color {
        switch actionState {
        case .success: Theme.good.opacity(0.08)
        case .failure: Theme.bad.opacity(0.08)
        case .cancelled: Color.secondary.opacity(0.06)
        case .working, nil: isHovered ? rowTint.opacity(0.06) : .clear
        }
    }
}
