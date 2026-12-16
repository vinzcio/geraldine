import SwiftUI

struct RootView: View {
    @EnvironmentObject var state: AppState
    @AppStorage("didOnboard") private var didOnboard = false

    var body: some View {
        Group {
            // Unmount the shell while closed so 1 Hz publishes stop evaluating an invisible window.
            if state.mainWindowPresented { shell } else { Color.clear }
        }
        .geraldineSurfaceActive(state.mainWindowVisible)
        .background(WindowAccessor { state.bind(window: $0) })
        .sheet(isPresented: $state.showsCommandSearch) {
            CommandSearchView { $0.perform(in: state) }
        }
        .sheet(isPresented: Binding(get: { !didOnboard }, set: { if !$0 { didOnboard = true } })) {
            WelcomeView { didOnboard = true }.environmentObject(state.layout)
        }
    }

    private var shell: some View {
        HStack(spacing: 0) {
            // Swallow nil writes: clicking empty sidebar space must not drop the active highlight.
            Sidebar(selection: Binding(
                get: { state.selection },
                set: { if let newValue = $0 { state.selection = newValue } }
            ))
            .frame(width: Theme.Layout.sidebarIdealWidth)
            .frame(maxHeight: .infinity)

            Divider()

            let module = state.selection ?? .dashboard
            ZStack {
                WindowBackground(module: module)
                DetailHost(module: module, direction: state.navigationDirection).clipped()
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: .top)
        }
    }
}

struct Sidebar: View {
    @Binding var selection: Module?
    @EnvironmentObject var state: AppState
    @EnvironmentObject private var updates: AppUpdateController

    /// Keep navigation state in Geraldine's selection plate so AppKit never paints a blue overlay.
    private var listSelection: Binding<Module?> {
        Binding(get: { nil }, set: { if let newValue = $0 { selection = newValue } })
    }

    var body: some View {
        List(selection: listSelection) {
            BrandHeader()
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 10, leading: 8, bottom: 14, trailing: 8))

            Button { state.showsCommandSearch = true } label: {
                HStack {
                    Label("Search", systemImage: "magnifyingglass")
                    Spacer()
                    Text("⌘K").foregroundStyle(.secondary)
                }.font(.callout)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 6)
            .listRowSeparator(.hidden)

            ForEach(Module.Group.allCases) { group in
                Section {
                    ForEach(Module.modules(in: group)) { module in
                        row(for: module)
                            .tag(module)
                            .listRowBackground(Color.clear)
                    }
                } header: {
                    Text(group.rawValue)
                        .font(.rounded(10, .semibold))
                        .tracking(1.2)
                        .textCase(.uppercase)
                        .foregroundStyle(.tertiary)
                }
            }

            if updates.actionableRelease != nil {
                AppUpdateNotice()
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 12, leading: 6, bottom: 0, trailing: 6))
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
            if !Self.hideFooter {
                SidebarFooter()
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 12, leading: 6, bottom: 6, trailing: 6))
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(VibrantSidebarBackground().ignoresSafeArea())
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private func row(for module: Module) -> some View {
        let selected = selection == module
        switch module {
        case .battery: BatterySidebarRow(isSelected: selected)
        case .keepAwake: KeepAwakeSidebarRow(isSelected: selected)
        default: SidebarRow(module: module, isSelected: selected)
        }
    }

    private static let hideFooter: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--no-sidebar-footer")
        #else
        false
        #endif
    }()
}

private struct BrandHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            GeraldineMark(size: 32)
            VStack(alignment: .leading, spacing: 0) {
                Text("Geraldine").font(.geraldineSection)
                Text("Mac care, quietly alive").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

/// Only the Battery row observes live monitor state ("Power" on desktop Macs).
private struct BatterySidebarRow: View {
    @EnvironmentObject private var monitor: SystemMonitor
    var isSelected: Bool

    var body: some View {
        SidebarRow(module: .battery, isSelected: isSelected, hasBattery: monitor.hasBattery)
    }
}

/// Only the Keep Awake row observes `KeepAwakeController`, keeping the other 18 rows quiet.
private struct KeepAwakeSidebarRow: View {
    @EnvironmentObject private var keepAwake: KeepAwakeController
    var isSelected: Bool

    var body: some View {
        SidebarRow(module: .keepAwake, isSelected: isSelected, isKeepAwakeActive: keepAwake.isActive)
    }
}

private struct SidebarRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    var module: Module
    var isSelected: Bool
    var hasBattery = true
    var isKeepAwakeActive = false

    private var title: String { module == .battery && !hasBattery ? "Power" : module.title }
    private var systemImage: String { module == .battery && !hasBattery ? "powerplug" : module.systemImage }
    private var tint: Color { isKeepAwakeActive ? Theme.bad : module.tint }

    /// Resting rows stay monochrome so only the active route (and active Keep Awake) carries color.
    private var iconColor: Color {
        if isKeepAwakeActive { return Theme.bad }
        if isSelected { return tint }
        return isHovered ? .primary : .secondary
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconColor)
                .frame(width: 22, height: 22)
            Text(title)
                .font(.rounded(13, isSelected ? .semibold : .medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Spacing.xs)
        .padding(.vertical, 5)
        .background { shape.fill(isHovered && !isSelected ? tint.opacity(0.065) : .clear) }
        .selectionPlate(isSelected: isSelected, tint: tint, showsAccentRail: false)
        .contentShape(shape)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
        .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: isHovered)
    }
}

private struct SidebarFooter: View {
    @EnvironmentObject var monitor: SystemMonitor

    var body: some View {
        SidebarDiskCard(diskUsed: monitor.diskUsed, diskTotal: monitor.diskTotal, diskFraction: monitor.diskFraction)
            .equatable()
    }
}

private struct SidebarDiskCard: View, Equatable {
    let diskUsed: Double
    let diskTotal: Double
    let diskFraction: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var acknowledgement = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.diskUsed == rhs.diskUsed && lhs.diskTotal == rhs.diskTotal && lhs.diskFraction == rhs.diskFraction
    }

    var body: some View {
        let free = max(0, diskTotal - diskUsed)
        let freeText = Fmt.size(free)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: "internaldrive").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                AnimatedNumberText("\(freeText) Free", value: free)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(MetricPresentationPolicy.usageReadoutColor(diskFraction))
                StatBar(fraction: diskFraction, tint: Theme.Chart.status(for: diskFraction), height: 5)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(Theme.surfaceBase)
                .overlay { shape.fill(Theme.status(for: diskFraction).opacity(acknowledgement ? 0.14 : 0)) }
                .overlay { shape.strokeBorder(Theme.separator, lineWidth: 1) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(freeText) free of \(Fmt.size(diskTotal))")
        .onChange(of: diskFraction) { oldValue, newValue in
            guard oldValue < 0.85, newValue >= 0.85 else { return }
            acknowledgement = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.1))
                GeraldineMotion.perform(.emphasis, reduceMotion: reduceMotion) { acknowledgement = false }
            }
        }
    }
}

/// Routes the selected module to its screen.
struct DetailHost: View {
    var module: Module
    var direction: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayedModule: Module
    @State private var transitionDirection = 1

    init(module: Module, direction: Int) {
        self.module = module
        self.direction = direction
        _displayedModule = State(initialValue: module)
    }

    var body: some View {
        ZStack {
            moduleContent(for: displayedModule)
                .id(displayedModule)
                .transition(GeraldineMotion.moduleTransition(direction: transitionDirection, reduceMotion: reduceMotion))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: module) { _, nextModule in beginTransition(to: nextModule, direction: direction) }
    }

    @ViewBuilder private func moduleContent(for module: Module) -> some View {
        Group {
            switch module {
            case .dashboard:   DashboardView()
            case .smartCare:   SmartCareView()
            case .activity:    ActivityView()
            case .codingUsage: CodingUsageView()
            case .storage:     StorageView()
            case .battery:     BatteryView()
            case .keepAwake:   KeepAwakeView()
            case .appearance:  AppearanceView()
            case .calendar:    CalendarSettingsView()
            case .powerTools:  PowerToolsView()
            case .cleanup:     CleanupView()
            case .uninstaller: UninstallerView()
            case .largeFiles:  LargeFilesView()
            case .loginItems:  LoginItemsView()
            case .privacy:     PrivacyView()
            case .maintenance: MaintenanceView()
            case .updater:     UpdaterView()
            case .permissions: PermissionsView()
            case .settings:    AppSettingsView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func beginTransition(to nextModule: Module, direction: Int) {
        guard nextModule != displayedModule else { return }
        transitionDirection = direction < 0 ? -1 : 1
        GeraldineMotion.perform(.standard, reduceMotion: reduceMotion) { displayedModule = nextModule }
    }
}

/// Subtle two-tone brand wash behind every detail screen.
struct WindowBackground: View {
    let module: Module

    @EnvironmentObject private var keepAwake: KeepAwakeController

    private var keepAwakeWarning: Bool { module == .keepAwake && keepAwake.isActive }

    var body: some View {
        ZStack {
            Theme.canvas
            RadialGradient(colors: [(keepAwakeWarning ? Theme.bad : module.tint).opacity(0.17), .clear],
                           center: UnitPoint(x: 0.82, y: 0.10), startRadius: 0, endRadius: 520)
            LinearGradient(colors: [Theme.accent.opacity(0.10), .clear], startPoint: .topLeading, endPoint: .center)
            LinearGradient(colors: [Theme.accent2.opacity(0.07), .clear], startPoint: .topTrailing, endPoint: .center)
        }
        .geraldineAnimation(.emphasis, value: module)
        .geraldineAnimation(.emphasis, value: keepAwakeWarning)
        .ignoresSafeArea()
    }
}
