import AppKit
import SwiftUI

enum ReadinessStatus: Hashable {
    case ready, needsSetup, optional, onDemand, included

    var label: String { meta.label }
    var icon: String { meta.icon }
    var tint: Color { meta.tint }

    private var meta: (label: String, icon: String, tint: Color) {
        switch self {
        case .ready: ("Ready", "checkmark.circle.fill", Theme.good)
        case .needsSetup: ("Needs Setup", "exclamationmark.triangle.fill", Theme.warn)
        case .optional: ("Optional", "circle.dashed", .secondary)
        case .onDemand: ("On Demand", "arrow.triangle.2.circlepath", Theme.accent2)
        case .included: ("Included", "checkmark.circle.fill", Theme.good)
        }
    }
}

struct ReadinessStatusPill: View {
    var status: ReadinessStatus
    var labelOverride: String?

    var body: some View {
        HStack(spacing: 4) {
            WorkflowPhaseHost(phase: status) {
                Image(systemName: status.icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(status.tint)
            }
            .frame(width: 13, height: 13)
            .accessibilityHidden(true)
            Text(labelOverride ?? status.label)
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(status.tint.opacity(0.12), in: Capsule())
        .foregroundStyle(status.tint)
        .accessibilityElement(children: .combine)
    }
}

/// Central permissions page keeping required, optional, and on-demand access distinct.
struct PermissionsView: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var network: NetworkMonitor
    @State private var handoffTarget: PermissionKind?
    @State private var returningTarget: PermissionKind?
    @State private var returnTone: OutcomeTone?

    var body: some View {
        ModulePage(module: .permissions, headerStyle: .utility, widthRole: .readable) {
            readinessSummary

            SectionHeader("Required Access",
                          subtitle: "These two permissions unlock Geraldine's core care and automation features.")
            fullDiskCard
            accessibilityCard

            SectionHeader("Optional Access",
                          subtitle: "Geraldine remains useful without this; only the named detail is unavailable.")
            locationCard

            SectionHeader("On-Demand Access",
                          subtitle: "macOS asks only when an action needs a native picker or automation handoff.")
            automationAndFilesCard
        }
        .onAppear {
            state.refreshPermissions()
            network.refreshNameAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard let target = handoffTarget else { return }
            handoffTarget = nil
            recheck(target)
        }
    }

    private var requiredReadyCount: Int {
        (state.hasFullDiskAccess ? 1 : 0) + (state.hasAccessibility ? 1 : 0)
    }

    private var readinessSummary: some View {
        let missing = 2 - requiredReadyCount
        let ready = missing == 0
        return HStack(spacing: Theme.Spacing.lg) {
            WorkflowMark(state: ready ? .success : .warning, tint: Module.permissions.tint,
                         idleIcon: "lock.shield.fill", size: 74)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.xs) {
                    Text(ready ? "Geraldine Is Ready" : "Finish Geraldine Setup").font(.geraldineSection)
                    ReadinessStatusPill(status: ready ? .ready : .needsSetup,
                                        labelOverride: ready ? nil : "\(missing) Step\(missing == 1 ? "" : "s") Left")
                }
                Text(ready
                     ? "Core cleanup, disk insight, Power Tools, and Idle Activity can run without degraded results."
                     : "Complete the required access below. Optional Location and on-demand Finder prompts can wait until you need them.")
                    .font(.geraldineBody).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Theme.Spacing.xs) {
                    ProgressView(value: Double(requiredReadyCount), total: 2)
                        .tint(ready ? Theme.good : Module.permissions.tint).frame(maxWidth: 260)
                    Text("\(requiredReadyCount) of 2 required").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .outcomeWash(ready ? .success : .warning)
        .card(tier: .tinted(ready ? Theme.good : Module.permissions.tint))
    }

    private var fullDiskCard: some View {
        PermissionCard(
            icon: "externaldrive.fill", tint: Theme.accent, title: "Full Disk Access",
            requirement: .required, status: state.hasFullDiskAccess ? .ready : .needsSetup,
            summary: "Required for complete cleanup and disk insight.",
            impact: "Cleanup, Privacy cleanup, Large & Old Files, and Uninstaller leftover scans can miss protected folders without it.",
            note: state.hasFullDiskAccess ? nil : "If it still shows as off right after you allow it, quit and reopen Geraldine, then recheck.",
            returnTone: returningTarget == .fullDisk ? returnTone : nil
        ) {
            if !state.hasFullDiskAccess {
                Button("Open Settings") { openSystemSettings(.fullDisk) }.buttonStyle(.soft(Theme.accent))
            }
            Button("Recheck") { recheck(.fullDisk) }.buttonStyle(.quiet(Theme.accent))
        }
    }

    private var accessibilityCard: some View {
        PermissionCard(
            icon: "accessibility", tint: Module.powerTools.tint, title: "Accessibility",
            requirement: .required, status: state.hasAccessibility ? .ready : .needsSetup,
            summary: "Required for Power Tools and Idle Activity.",
            impact: "Window controls, Dock behavior, keyboard shortcuts, Idle Activity pulses, and other system-level helpers stay limited until macOS trusts Geraldine.",
            returnTone: returningTarget == .accessibility ? returnTone : nil
        ) {
            if !state.hasAccessibility {
                Button("Grant Access") {
                    handoffTarget = .accessibility
                    Permissions.requestAccessibilityAccess()
                    recheck(.accessibility)
                }
                .buttonStyle(.soft(Module.powerTools.tint))
            }
            Button("Open Settings") { openSystemSettings(.accessibility) }.buttonStyle(.quiet(Module.powerTools.tint))
            Button("Recheck") { recheck(.accessibility) }.buttonStyle(.quiet(Module.powerTools.tint))
        }
    }

    private var locationCard: some View {
        PermissionCard(
            icon: "location.fill", tint: Theme.accent2, title: "Location",
            requirement: .optional, status: network.nameAccess == .authorized ? .ready : .optional,
            summary: "Optional, only for showing the current Wi-Fi network name.",
            impact: "The menu bar network widget can still show connection type, signal, speed test, and traffic. Without Location, macOS hides the SSID.",
            note: network.nameAccess == .denied ? "Location is currently turned off for Geraldine in System Settings." : nil,
            returnTone: returningTarget == .location ? returnTone : nil
        ) {
            switch network.nameAccess {
            case .undetermined:
                Button("Allow Location") {
                    handoffTarget = .location
                    network.requestNameAccessAndOpenSettings()
                }
                .buttonStyle(.soft(Theme.accent2))
            case .denied:
                Button("Open Settings") { openSystemSettings(.location) }.buttonStyle(.soft(Theme.accent2))
            case .authorized:
                Button("Open Settings") { openSystemSettings(.location) }.buttonStyle(.quiet(Theme.accent2))
            }
            Button("Recheck") { recheck(.location) }.buttonStyle(.quiet(Theme.accent2))
        }
    }

    private var automationAndFilesCard: some View {
        PermissionCard(
            icon: "finder", tint: Module.loginItems.tint, title: "Apple Events, Finder & File Access",
            requirement: .onDemand, status: .onDemand,
            summary: "Handled by macOS when a feature actually needs it.",
            impact: "Finder automation reveals items, sends approved files to Trash, and coordinates file operations. File pickers grant access only to the folders or files you choose.",
            note: "These are not first-run setup switches. macOS may show an Automation, Files and Folders, or folder picker prompt at the moment Geraldine performs that action.",
            returnTone: nil
        ) { EmptyView() }
    }

    private func openSystemSettings(_ kind: PermissionKind) {
        handoffTarget = kind
        switch kind {
        case .fullDisk: Permissions.openFullDiskAccessSettings()
        case .accessibility: Permissions.openAccessibilitySettings()
        case .location: NetworkMonitor.openLocationSettings()
        }
    }

    private func recheck(_ kind: PermissionKind) {
        let ready: Bool
        switch kind {
        case .fullDisk: state.refreshFullDiskAccess(); ready = state.hasFullDiskAccess
        case .accessibility: state.refreshAccessibility(); ready = state.hasAccessibility
        case .location: network.refreshNameAccess(); ready = network.nameAccess == .authorized
        }
        returningTarget = kind
        returnTone = ready ? .success : .warning
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1800))
            if returningTarget == kind { returningTarget = nil; returnTone = nil }
        }
    }
}

private enum PermissionKind: Hashable { case fullDisk, accessibility, location }

private enum PermissionRequirement: String {
    case required = "Required"
    case optional = "Optional"
    case onDemand = "On Demand"

    var meta: (icon: String, tint: Color) {
        switch self {
        case .required: ("asterisk.circle.fill", Theme.warn)
        case .optional: ("circle.dashed", .secondary)
        case .onDemand: ("hand.tap.fill", Theme.accent2)
        }
    }
}

private struct PermissionCard<Actions: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let requirement: PermissionRequirement
    let status: ReadinessStatus
    let summary: String
    let impact: String
    var note: String? = nil
    let returnTone: OutcomeTone?
    @ViewBuilder var actions: Actions

    @State private var showsImpact = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                ModuleGlyph(systemImage: icon, tint: tint, size: 42)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: Theme.Spacing.xs) {
                        Text(title).font(.geraldineSection)
                        StatusPill(title: requirement.rawValue, icon: requirement.meta.icon,
                                   tint: requirement.meta.tint, horizontalPadding: 7, backgroundOpacity: 0.09)
                        ReadinessStatusPill(status: status)
                    }
                    Text(summary).font(.geraldineBody).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Spacing.xs)
            }

            HStack(spacing: Theme.Spacing.xs) { actions }

            Button { showsImpact.toggle() } label: {
                HStack(spacing: 5) {
                    Text(showsImpact ? "Hide Feature Impact" : "What This Unlocks")
                    ContextualSymbol(inactive: "chevron.down", active: "chevron.up",
                                     isActive: showsImpact, tint: tint, size: 11)
                }
            }
            .buttonStyle(.quiet(tint))

            if showsImpact {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text(impact).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let note {
                        Label(note, systemImage: "info.circle")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(Theme.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surfaceMuted,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .transition(.opacity)
            }
        }
        .outcomeWash(returnTone)
        .interactiveCard(tier: cardTier)
        .geraldineAnimation(.standard, value: showsImpact)
    }

    private var cardTier: CardTier {
        switch status {
        case .ready, .included: .tinted(Theme.good)
        case .needsSetup: .tinted(Theme.warn)
        case .optional: .raised
        case .onDemand: .tinted(Theme.accent2)
        }
    }
}

/// Gentle Dashboard nudge shown only when Full Disk Access is off.
struct PermissionsBanner: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if !state.hasFullDiskAccess {
            HStack(spacing: Theme.Spacing.sm) {
                ModuleGlyph(systemImage: "lock.shield.fill", tint: Module.permissions.tint, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Finish Setting Up Geraldine").font(.rounded(14, .semibold))
                    Text("Full Disk Access is off, so cleanup, privacy cleanup, disk insight, and leftover scans may miss protected folders.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Review Permissions") { state.selection = .permissions }
                    .buttonStyle(.soft(Module.permissions.tint))
            }
            .card(padding: Theme.Spacing.md, tier: .tinted(Module.permissions.tint))
        }
    }
}
