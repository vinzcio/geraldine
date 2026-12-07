import SwiftUI

/// Shared attention classification so the header's "Needs Attention" label can never
/// disagree with whether a recommendation card actually renders.
private enum MenuBarAttention: Equatable {
    case lowDisk, highMemory

    @MainActor
    static func current(for monitor: SystemMonitor) -> Self? {
        if monitor.diskFraction > MetricAttentionPolicy.storageUsage { return .lowDisk }
        if monitor.memoryFraction > MetricAttentionPolicy.memoryUsage { return .highMemory }
        return nil
    }

    var meta: (title: String, subtitle: String, icon: String) {
        self == .lowDisk
            ? ("You're Low On Disk Space", "Run Cleanup To Free Some Up", "internaldrive.fill")
            : ("Memory Is Running High", "Free Up Inactive Memory", "memorychip")
    }
}

struct MenuBarView: View {
    @EnvironmentObject var state: AppState
    let onContentHeightChange: (CGFloat) -> Void
    @State private var contentHeight: CGFloat = 520
    @State private var hasSupportingContent = false

    init(onContentHeightChange: @escaping (CGFloat) -> Void = { _ in }) {
        self.onContentHeightChange = onContentHeightChange
    }

    /// Leave a small breathing edge around the right-side panel on shorter displays.
    private var maxHeight: CGFloat {
        (NSScreen.main?.visibleFrame.height ?? 860) - MenuBarPanelPlacement.edgeInset * 2
    }

    var body: some View {
        Group {
            if state.menuBarPopoverVisible {
                populatedPopover
            } else {
                // Keep the hosting view cheap while the panel is ordered out.
                // Mounting WidgetGrid here laid out at 60 fps and froze WindowServer.
                Color.clear.frame(width: MenuBarPanelPlacement.preferredWidth, height: 1)
            }
        }
        .geraldineSurfaceActive(state.menuBarPopoverVisible)
    }

    private var populatedPopover: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.raised, style: .continuous)
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 16) {
                PopoverRevealGroup(index: 0, isVisible: state.menuBarPopoverVisible) {
                    MenuBarHeader { state.open(.dashboard) }
                }
                PopoverRevealGroup(index: 1, isVisible: state.menuBarPopoverVisible) {
                    WidgetGrid()
                }
                MenuBarSupportingSection(
                    isVisible: state.menuBarPopoverVisible,
                    openCleanup: { state.open(.cleanup) },
                    onVisibilityChange: { if hasSupportingContent != $0 { hasSupportingContent = $0 } }
                )
                PopoverRevealGroup(index: hasSupportingContent ? 3 : 2, isVisible: state.menuBarPopoverVisible) {
                    footer
                }
            }
            .padding(16)
            .frame(width: MenuBarPanelPlacement.preferredWidth)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: MenuHeightKey.self, value: proxy.size.height)
            })
        }
        .scrollIndicators(.automatic)
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: MenuBarPanelPlacement.preferredWidth, height: min(contentHeight, maxHeight))
        .adaptiveMaterialBackground(.regular, in: shape)
        .overlay { shape.strokeBorder(Theme.separator, lineWidth: 1) }
        .clipShape(shape)
        .onPreferenceChange(MenuHeightKey.self) { height in
            guard height.isFinite, height > 0 else { return }
            let next = min(height, maxHeight)
            guard abs(next - contentHeight) >= 1 else { return }
            contentHeight = next
            onContentHeightChange(next)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack(spacing: 8) {
                menuRow("Run Smart Care", "checkmark.seal.fill") { state.open(.smartCare) }
                menuRow("Settings", "gearshape") { state.open(.settings) }
                Spacer(minLength: 4)
                Button { NSApp.terminate(nil) } label: { Label("Quit", systemImage: "power").font(.callout) }
                    .buttonStyle(.quiet(Theme.bad))
            }
        }
    }

    private func menuRow(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.quiet(Theme.accent))
    }
}

/// Scopes `SystemMonitor` observation to the header alone so 1 Hz ticks never re-evaluate `WidgetGrid`.
private struct MenuBarHeader: View {
    @EnvironmentObject private var monitor: SystemMonitor
    let openDashboard: () -> Void

    var body: some View {
        let attention = MenuBarAttention.current(for: monitor) != nil
        let batteryLow = (monitor.batteryLevel ?? 1) <= MetricAttentionPolicy.lowBattery && !monitor.batteryCharging
        Content(
            healthLabel: attention ? "Needs Attention" : (batteryLow ? "Battery Low" : "Looking Good"),
            healthColor: (attention || batteryLow) ? Theme.warn : Theme.good,
            thermalCelsius: monitor.thermal.available ? Int(monitor.thermal.cpu.rounded()) : nil,
            thermalColor: monitor.thermal.available ? Thermal.readoutColor(monitor.thermal.cpu) : Theme.good,
            openDashboard: openDashboard
        )
        .equatable()
    }

    private struct Content: View, Equatable {
        let healthLabel: String
        let healthColor: Color
        let thermalCelsius: Int?
        let thermalColor: Color
        let openDashboard: () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.healthLabel == rhs.healthLabel && lhs.healthColor == rhs.healthColor
                && lhs.thermalCelsius == rhs.thermalCelsius && lhs.thermalColor == rhs.thermalColor
        }

        var body: some View {
            HStack(spacing: 8) {
                GeraldineMark(size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Geraldine").font(.rounded(14, .bold))
                    HStack(spacing: 4) {
                        Text(healthLabel).font(.caption2).foregroundStyle(healthColor)
                        if let celsius = thermalCelsius {
                            AnimatedNumberText("· \(celsius)°C", value: Double(celsius))
                                .font(.caption2).foregroundStyle(thermalColor)
                        }
                    }
                }
                Spacer()
                Button(action: openDashboard) { Label("Open", systemImage: "macwindow") }
                    .buttonStyle(.soft(Theme.accent)).help("Open the full Geraldine app")
            }
        }
    }
}

/// Scopes `monitor`, `devices`, and `updates` observation to the optional supporting stack.
private struct MenuBarSupportingSection: View {
    @EnvironmentObject private var monitor: SystemMonitor
    @EnvironmentObject private var devices: DeviceMonitor
    @EnvironmentObject private var updates: AppUpdateController
    let isVisible: Bool
    let openCleanup: () -> Void
    let onVisibilityChange: (Bool) -> Void
    @State private var freeingMemory = false

    @ViewBuilder var body: some View {
        let attention = MenuBarAttention.current(for: monitor)
        // Preserve the card while scanning, but hide an empty completed scan.
        let showDevices = devices.scanning || !devices.devices.isEmpty
        let hasUpdate = updates.actionableRelease != nil
        if attention != nil || showDevices || hasUpdate {
            PopoverRevealGroup(index: 2, isVisible: isVisible) {
                Content(attention: attention, showDevices: showDevices, hasUpdate: hasUpdate,
                        freeingMemory: freeingMemory, openCleanup: openCleanup, freeMemory: freeMemory)
                    .equatable()
            }
            .onAppear { onVisibilityChange(true) }
            .onDisappear { onVisibilityChange(false) }
        }
    }

    private func freeMemory() {
        guard !freeingMemory else { return }
        freeingMemory = true
        Task {
            _ = await MemoryActions.freeUpRAM()
            monitor.refresh()
            freeingMemory = false
        }
    }

    private struct Content: View, Equatable {
        let attention: MenuBarAttention?
        let showDevices, hasUpdate, freeingMemory: Bool
        let openCleanup, freeMemory: () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.attention == rhs.attention && lhs.showDevices == rhs.showDevices
                && lhs.hasUpdate == rhs.hasUpdate && lhs.freeingMemory == rhs.freeingMemory
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                AppUpdateNotice()
                if let rec = attention {
                    let busy = rec == .highMemory && freeingMemory
                    let meta = rec.meta
                    Button(action: rec == .lowDisk ? openCleanup : freeMemory) {
                        HStack(spacing: 10) {
                            if busy { ProgressView().controlSize(.mini) }
                            else { Image(systemName: meta.icon).foregroundStyle(Theme.warn) }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(meta.title).font(.caption.weight(.semibold)).foregroundStyle(.primary)
                                Text(busy ? "Freeing Up Memory…" : meta.subtitle)
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .geraldineAnimation(.standard, value: freeingMemory)
                    }
                    .buttonStyle(.actionableCard(padding: 10, tier: .tinted(Theme.warn),
                                                 cornerRadius: Theme.Radius.control))
                    .disabled(busy)
                }
                if showDevices { DevicesCard() }
            }
        }
    }
}

private struct PopoverRevealGroup<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let index: Int
    let isVisible: Bool
    @ViewBuilder let content: Content
    @State private var revealed = false

    init(index: Int, isVisible: Bool, @ViewBuilder content: () -> Content) {
        self.index = index
        self.isVisible = isVisible
        self.content = content()
    }

    var body: some View {
        content
            .opacity(isVisible && revealed ? 1 : 0)
            .offset(y: reduceMotion || revealed ? 0 : 7)
            .blur(radius: reduceMotion || revealed ? 0 : 3)
            .accessibilityHidden(!isVisible || !revealed)
            .task(id: isVisible) {
                guard isVisible else {
                    revealed = false
                    return
                }
                guard !reduceMotion, let anim = GeraldineMotion.animation(.standard, reduceMotion: false) else {
                    revealed = true
                    return
                }
                do {
                    try await Task.sleep(for: .milliseconds(index * 55))
                    try Task.checkCancellation()
                } catch { return }
                withAnimation(anim) { revealed = true }
            }
            .onChange(of: reduceMotion) { _, reduced in if reduced { revealed = true } }
    }
}

private struct MenuHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
