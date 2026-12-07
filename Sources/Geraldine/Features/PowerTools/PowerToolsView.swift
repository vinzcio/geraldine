import AppKit
import SwiftUI

struct PowerToolsView: View {
    @EnvironmentObject private var powerTools: PowerToolsController
    @State private var showEmptyTrashConfirmation = false
    @State private var activeSection: ToolSectionID?
    @State private var activeActionID: String?
    @State private var cancellationMessage: String?
    @State private var permissionHandoffPending = false
    @State private var permissionReturnTone: OutcomeTone?

    private var tint: Color { Module.powerTools.tint }

    var body: some View {
        ModulePage(
            module: .powerTools,
            headerStyle: .utility,
            widthRole: .readable,
            trailing: { permissionControl }
        ) {
            permissionCard
            dockCard
            windowCard
            safetyCard
            finderCard
            utilitiesCard
        }
        .alert("Empty Trash Permanently?", isPresented: $showEmptyTrashConfirmation) {
            Button("Empty Trash", role: .destructive) {
                perform(section: .utilities, actionID: "emptyTrash", action: .emptyTrash)
            }
            Button("Cancel", role: .cancel) {
                noteCancellation(section: .utilities, message: "Cancelled · Trash was not changed.")
            }
        } message: {
            Text("This removes the items currently in your Trash. It cannot be undone.")
        }
        .onAppear { powerTools.refreshAccessibility() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            acknowledgePermissionReturnIfNeeded()
        }
    }

    private var permissionControl: some View {
        Button(action: requestAccessibility) {
            Label(powerTools.accessibilityTrusted ? "Accessibility On" : "Grant Access",
                  systemImage: powerTools.accessibilityTrusted ? "checkmark.shield.fill" : "lock.shield")
        }
        .buttonStyle(.soft(powerTools.accessibilityTrusted ? tint : Theme.warn))
    }

    private var permissionCard: some View {
        HStack(spacing: Theme.Spacing.sm) {
            ContextualSymbol(
                inactive: "exclamationmark.triangle.fill",
                active: "checkmark.circle.fill",
                isActive: powerTools.accessibilityTrusted,
                tint: powerTools.accessibilityTrusted ? Theme.good : Theme.warn,
                size: 24
            )
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 3) {
                Text(powerTools.accessibilityTrusted ? "Input Controls Are Ready" : "Accessibility Is Required")
                    .font(.geraldineSection)
                Text("Dock previews and clicks, traffic-light rewrites, keyboard safety, and Finder key handling need Accessibility permission.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Settings") {
                permissionHandoffPending = true
                Permissions.openAccessibilitySettings()
            }
            .buttonStyle(.quiet(powerTools.accessibilityTrusted ? tint : Theme.warn))
        }
        .outcomeWash(permissionReturnTone)
        .card(padding: 18,
              tier: .tinted(powerTools.accessibilityTrusted ? Theme.good : Theme.warn))
    }

    private var dockCard: some View {
        toolSection(.dock, title: "Dock", subtitle: "Windows-like Dock actions for running apps.",
                    icon: "dock.rectangle") {
            toggle("Preview Windows On Dock Hover", $powerTools.dockWindowPreviewsEnabled, .dock)
                .accessibilityIdentifier("powerTools.dock.windowPreviews")
            Text("Hover over a running app in the Dock, then click the window you want. Minimized windows can be restored, too.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if powerTools.dockWindowPreviewsEnabled {
                if !powerTools.accessibilityTrusted {
                    Text("Grant Accessibility access above to list and select windows.")
                        .font(.caption)
                        .foregroundStyle(Theme.warn)
                }
                HStack(spacing: Theme.Spacing.sm) {
                    Label(
                        powerTools.screenRecordingTrusted
                            ? "Window thumbnails are available."
                            : "Screen Recording access adds live window thumbnails.",
                        systemImage: powerTools.screenRecordingTrusted ? "checkmark.shield" : "rectangle.on.rectangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if !powerTools.screenRecordingTrusted {
                        Button("Enable Thumbnails…") {
                            powerTools.requestDockPreviewThumbnails()
                        }
                        .buttonStyle(.quiet(tint))
                    }
                }
                Text(powerTools.screenRecordingTrusted
                     ? "Previews stay on this Mac and are not saved."
                     : "Previews stay on this Mac and are not saved. macOS may ask you to restart Geraldine after granting access.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            toggle("Enable Dock Click Actions", $powerTools.dockActionsEnabled, .dock)

            Grid(alignment: .leading, horizontalSpacing: Theme.Spacing.md, verticalSpacing: Theme.Spacing.sm) {
                GridRow {
                    Text("Active App Click").foregroundStyle(.secondary)
                    Picker("Active App Click",
                           selection: tracking($powerTools.activeDockClickBehavior, section: .dock)) {
                        ForEach(DockActiveClickBehavior.allCases) { behavior in
                            Text(behavior.label).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                GridRow {
                    Text("Middle Click").foregroundStyle(.secondary)
                    Picker("Middle Click",
                           selection: tracking($powerTools.middleClickBehavior, section: .dock)) {
                        ForEach(DockMiddleClickBehavior.allCases) { behavior in
                            Text(behavior.label).tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            toggle("Shift-Click A Running Dock App Opens A New Window", $powerTools.shiftClickNewWindow, .dock)
            toggle("Unminimize Windows When An App Is Activated", $powerTools.unminimizeOnActivation, .dock)
        }
    }

    private var windowCard: some View {
        toolSection(.windows, title: "Windows", subtitle: "Fast window actions and traffic-light behavior.",
                    icon: "macwindow.stack") {
            toolGrid(minimum: 170, ToolItem.windows, section: .windows)

            Divider()

            toggle("Green Traffic-Light Fills Or Restores The Window", $powerTools.greenButtonFillsWindow, .windows)
            toggle("Yellow Traffic-Light Hides The App", $powerTools.yellowButtonHidesApp, .windows)
            toggle("Two-Finger Tap Closes A Window In Mission Control",
                   $powerTools.missionControlTwoFingerClose, .windows)
            Text("Hold Option while clicking a traffic-light button to let macOS handle the original action.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Uses the trackpad’s two-finger secondary click while the Mission Control window overview is open.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var safetyCard: some View {
        toolSection(.safety, title: "Safety Keys", subtitle: "Guard accidental quits and closes.",
                    icon: "keyboard") {
            toggle("Require A Quick Second Press For Command-Q", $powerTools.commandQDoubleTap, .safety)
            toggle("Require A Quick Second Press For Command-W", $powerTools.commandWDoubleTap, .safety)
            Text("The first press is swallowed with a short beep; pressing the same shortcut again within about a second allows it through.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var finderCard: some View {
        toolSection(.finder, title: "Finder",
                    subtitle: "File actions without replacing macOS-owned pickers or prompts.",
                    icon: "folder") {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                toggle("Return Opens The Finder Selection", $powerTools.finderReturnOpens, .finder)
                toggle("Command-X / Command-V Cuts And Moves Finder Items", $powerTools.finderCutPaste, .finder)
                toggle("Option-N Creates A New Text File In Finder", $powerTools.finderOptionNNewFile, .finder)
                toggle("Backspace Moves The Finder Selection To Trash",
                       $powerTools.finderBackspaceMovesToTrash, .finder)
            }

            Divider()

            toolGrid(minimum: 180, ToolItem.finder, section: .finder)
        }
    }

    private var utilitiesCard: some View {
        toolSection(.utilities, title: "Utilities",
                    subtitle: "Small system actions with results kept beside their owner.",
                    icon: "switch.2") {
            toolGrid(minimum: 170, ToolItem.utilities, section: .utilities)
        }
    }

    private func toolSection<Content: View>(
        _ section: ToolSectionID,
        title: String,
        subtitle: String,
        icon: String,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        ToolSection(title: title, subtitle: subtitle, icon: icon, tint: tint,
                    isActive: activeSection == section,
                    result: activeSection == section ? powerTools.lastResult : nil,
                    cancellationMessage: activeSection == section ? cancellationMessage : nil,
                    content: content)
    }

    private func toggle(_ title: String, _ isOn: Binding<Bool>, _ section: ToolSectionID) -> some View {
        Toggle(title, isOn: tracking(isOn, section: section))
            .toggleStyle(.switch)
    }

    private func toolGrid(minimum: CGFloat, _ items: [ToolItem], section: ToolSectionID) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: Theme.Spacing.sm)],
                  spacing: Theme.Spacing.sm) {
            ForEach(items) { item in
                ToolButton(title: item.title, icon: item.icon, state: actionState(item.id), tint: tint,
                           role: item.action == nil ? .destructive : nil) {
                    if let action = item.action {
                        perform(section: section, actionID: item.id, action: action)
                    } else {
                        confirmEmptyTrash()
                    }
                }
            }
        }
    }

    /// Empty Trash is the one tool that confirms first; it claims its section
    /// and button so the outcome lands beside it either way.
    private func confirmEmptyTrash() {
        guard powerTools.runningActionID == nil else { return }
        activeSection = .utilities
        activeActionID = "emptyTrash"
        cancellationMessage = nil
        powerTools.clearResult()
        showEmptyTrashConfirmation = true
    }

    private func tracking<Value>(_ binding: Binding<Value>, section: ToolSectionID) -> Binding<Value> {
        Binding(
            get: { binding.wrappedValue },
            set: { value in
                markActive(section)
                binding.wrappedValue = value
            }
        )
    }

    private func markActive(_ section: ToolSectionID) {
        guard powerTools.runningActionID == nil else { return }
        activeSection = section
        activeActionID = nil
        cancellationMessage = nil
        powerTools.clearResult()
    }

    private func perform(section: ToolSectionID, actionID: String, action: PowerToolAction) {
        guard powerTools.runningActionID == nil else { return }
        activeSection = section
        activeActionID = actionID
        cancellationMessage = nil
        guard let ownership = powerTools.beginAction(actionID: actionID) else { return }

        Task { @MainActor in
            await Task.yield()
            let completed = await powerTools.perform(ownership: ownership, action: action)
            if completed, powerTools.lastResult?.status == .success {
                clearSuccessfulActionLater(actionID, ownership: ownership)
            }
        }
    }

    private func clearSuccessfulActionLater(
        _ id: String,
        ownership: PowerToolsOperationCoordinator.Ownership
    ) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if activeActionID == id, powerTools.isLatestResult(ownedBy: ownership) {
                activeActionID = nil
            }
        }
    }

    private func noteCancellation(section: ToolSectionID, message: String) {
        activeSection = section
        activeActionID = nil
        cancellationMessage = message
        powerTools.clearResult()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if cancellationMessage == message { cancellationMessage = nil }
        }
    }

    private func actionState(_ id: String) -> StatefulActionState {
        if powerTools.runningActionID == id { return .working }
        guard activeActionID == id, let result = powerTools.lastResult else { return .idle }
        switch result.status {
        case .success: return .success
        case .warning, .failure: return .failure
        }
    }

    private func requestAccessibility() {
        permissionHandoffPending = true
        powerTools.refreshAccessibility(prompt: true)
        showPermissionReturnTone()
    }

    private func acknowledgePermissionReturnIfNeeded() {
        guard permissionHandoffPending else { return }
        permissionHandoffPending = false
        powerTools.refreshAccessibility()
        showPermissionReturnTone()
    }

    private func showPermissionReturnTone() {
        permissionReturnTone = powerTools.accessibilityTrusted ? .success : .warning
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            permissionReturnTone = nil
        }
    }
}

private enum ToolSectionID: Hashable {
    case dock
    case windows
    case safety
    case finder
    case utilities
}

/// One action button in a Power Tools grid. A nil `action` marks the
/// destructive Empty Trash tool, which confirms before it runs.
private struct ToolItem: Identifiable {
    let id: String
    let title: String
    let icon: String
    let action: PowerToolAction?

    static let windows = [
        ToolItem(id: "hideAll", title: "Hide All", icon: "rectangle.compress.vertical", action: .hideAllWindows),
        ToolItem(id: "isolate", title: "Isolate", icon: "rectangle.on.rectangle.slash", action: .isolateFrontWindow),
        ToolItem(id: "minimizeAll", title: "Minimize All", icon: "arrow.down.right.and.arrow.up.left",
                 action: .minimizeAllWindows)
    ]

    static let finder = [
        ToolItem(id: "newText", title: "New Text File", icon: "doc.badge.plus",
                 action: .newFinderTextFile(markdown: false)),
        ToolItem(id: "newMarkdown", title: "New Markdown", icon: "doc.plaintext",
                 action: .newFinderTextFile(markdown: true)),
        ToolItem(id: "copyPaths", title: "Copy Paths", icon: "doc.on.doc", action: .copyFinderPaths),
        ToolItem(id: "copyHash", title: "Copy SHA-256", icon: "number", action: .copyFinderSHA256),
        ToolItem(id: "terminal", title: "Open Terminal", icon: "terminal", action: .openFinderTerminal),
        ToolItem(id: "copyTo", title: "Copy To", icon: "arrowshape.turn.up.right",
                 action: .copyFinderSelectionToFolder),
        ToolItem(id: "moveTo", title: "Move To", icon: "arrow.right.doc.on.clipboard",
                 action: .moveFinderSelectionToFolder)
    ]

    static let utilities = [
        ToolItem(id: "clearClipboard", title: "Clear Clipboard", icon: "clipboard", action: .clearClipboard),
        ToolItem(id: "sleepDisplays", title: "Sleep Displays", icon: "display", action: .sleepDisplays),
        ToolItem(id: "ejectDisks", title: "Eject Disks", icon: "externaldrive.badge.eject", action: .ejectDisks),
        ToolItem(id: "emptyTrash", title: "Empty Trash…", icon: "trash", action: nil)
    ]
}

private struct ToolSection<Content: View>: View {
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
    let isActive: Bool
    let result: PowerToolResult?
    let cancellationMessage: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.sm) {
                ModuleGlyph(systemImage: icon, tint: tint, size: 40)
                SectionHeader(title, subtitle: subtitle)
                Spacer()
                if isActive {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(tint.opacity(0.10), in: Capsule())
                }
            }

            content()

            if let result {
                ToolResultBanner(result: result)
                    .transition(.opacity)
            } else if let cancellationMessage {
                Label(cancellationMessage, systemImage: "arrow.uturn.backward.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(Theme.Spacing.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surfaceMuted,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
            }
        }
        .outcomeWash(result.map(outcomeTone))
        .interactiveCard(
            tier: isActive ? .tinted(tint) : .raised
        )
        .geraldineAnimation(.standard, value: feedbackKey)
    }

    private var feedbackKey: String {
        result?.message ?? cancellationMessage ?? ""
    }

    private func outcomeTone(_ result: PowerToolResult) -> OutcomeTone {
        switch result.status {
        case .success: .success
        case .warning: .warning
        case .failure: .failure
        }
    }
}

private struct ToolButton: View {
    @EnvironmentObject private var powerTools: PowerToolsController

    let title: String
    let icon: String
    let state: StatefulActionState
    let tint: Color
    var role: ButtonRole?
    let action: () -> Void

    var body: some View {
        WorkflowPhaseHost(phase: state) {
            content
        }
    }

    @ViewBuilder private var content: some View {
        if state == .success {
            HStack(spacing: Theme.Spacing.xs) {
                ContextualSymbol(inactive: icon,
                                 active: "checkmark",
                                 isActive: true,
                                 tint: Theme.good,
                                 size: 14)
                Text("Done").font(.rounded(13, .semibold))
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 42)
            .foregroundStyle(Theme.good)
            .background(Theme.good.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(title) completed")
        } else {
            Button(role: role, action: action) {
                HStack(spacing: Theme.Spacing.xs) {
                    if state == .working {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 18, height: 18)
                    } else {
                        ContextualSymbol(inactive: icon,
                                         active: "arrow.clockwise",
                                         isActive: state == .failure,
                                         tint: resolvedTint,
                                         size: 14)
                    }
                    Text(label).font(.rounded(13, .semibold))
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 42)
            }
            .buttonStyle(.quiet(resolvedTint))
            .disabled(state == .working || powerTools.runningActionID != nil)
            .accessibilityLabel(label)
        }
    }

    private var label: String {
        switch state {
        case .idle: title
        case .working: "Working…"
        case .success: "Done"
        case .failure: "Retry"
        }
    }

    private var resolvedTint: Color {
        if role == .destructive, state == .idle { return Theme.bad }
        switch state {
        case .success: return Theme.good
        case .failure: return Theme.bad
        case .idle, .working: return tint
        }
    }
}

private struct ToolResultBanner: View {
    let result: PowerToolResult

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: icon).foregroundStyle(color)
            Text(result.message).font(.caption.weight(.medium))
            Spacer()
        }
        .padding(Theme.Spacing.xs)
        .background(color.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch result.status {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.circle.fill"
        }
    }

    private var color: Color {
        switch result.status {
        case .success: Theme.good
        case .warning: Theme.warn
        case .failure: Theme.bad
        }
    }
}
