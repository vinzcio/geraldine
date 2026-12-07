import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var state: AppState
    @State private var showFreeRAM = false

    private static let osVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
    }()

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        case 17..<22: "Good evening"
        default: "Hello"
        }
    }

    /// Debug-only section toggles for CPU bisection (`--no-tiles` etc.).
    private func debugHidden(_ flag: String) -> Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(flag)
        #else
        false
        #endif
    }

    var body: some View {
        ModulePage(
            module: .dashboard,
            title: greeting,
            subtitle: "Here's how your \(state.hardware.displayName) is doing right now.",
            headerStyle: .data,
            widthRole: .fluid,
            showsHeaderGlyph: false,
            trailing: { if !debugHidden("--no-badge") { machineBadge } }
        ) {
            if !debugHidden("--no-hero") {
                DashboardHealthHero { state.selection = $0 }
                    .geraldineEntrance(delay: 0)
            }
            PermissionsBanner()
            if !debugHidden("--no-tiles") {
                DashboardStatTiles(
                    onActivity: { state.navigateToActivity($0) },
                    onModule: { state.selection = $0 }
                )
                .geraldineEntrance(delay: 0.07)
            }
            if !debugHidden("--no-network") {
                DashboardNetworkCard(network: state.network)
            }
            if !debugHidden("--no-actions") {
                quickActions.geraldineEntrance(delay: 0.14)
            }
        }
        .sheet(isPresented: $showFreeRAM) {
            FreeRAMView().environmentObject(state.monitor)
        }
        .onAppear { state.refreshFullDiskAccess() }
    }

    private var machineBadge: some View {
        VStack(alignment: .trailing, spacing: Theme.Spacing.xxs) {
            HStack(spacing: 6) {
                Image(systemName: "desktopcomputer").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Text("\(state.hardware.displayName) · macOS \(Self.osVersion)")
                    .font(.rounded(12, .medium)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .adaptiveMaterialBackground(.ultraThin, in: Capsule())
            .overlay { Capsule().strokeBorder(Theme.separator, lineWidth: 1) }

            DashboardUptimeCaption()
        }
        .accessibilityElement(children: .combine)
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Quick Actions")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
                actionChip(icon: "memorychip", tint: Theme.accent, title: "Free Up RAM",
                           action: { showFreeRAM = true }) { DashboardLiveCaption(kind: .memoryUsed) }
                actionChip(icon: Module.cleanup.systemImage, tint: Module.cleanup.tint, title: "Run Cleanup",
                           action: { state.selection = .cleanup }) { Text("Caches, logs & junk") }
                actionChip(icon: Module.largeFiles.systemImage, tint: Module.largeFiles.tint, title: "Find Large Files",
                           action: { state.selection = .largeFiles }) { DashboardLiveCaption(kind: .diskFree) }
                actionChip(icon: Module.uninstaller.systemImage, tint: Module.uninstaller.tint, title: "Uninstall An App",
                           action: { state.selection = .uninstaller }) { Text("Leftovers included") }
            }
        }
    }

    private func actionChip<Caption: View>(
        icon: String, tint: Color, title: String, action: @escaping () -> Void,
        @ViewBuilder caption: () -> Caption
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ModuleGlyph(systemImage: icon, tint: tint, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.rounded(13.5, .medium)).foregroundStyle(.primary)
                    caption().font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.actionableCard(padding: 12, tier: .quiet))
    }
}

// MARK: - Narrowed 1 Hz monitor leaves

private struct DashboardUptimeCaption: View {
    @EnvironmentObject private var monitor: SystemMonitor

    var body: some View {
        Text("Up \(SystemMonitor.uptimeString(monitor.uptime))")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.trailing, 4)
    }
}

private struct DashboardLiveCaption: View {
    enum Kind { case memoryUsed, diskFree }

    @EnvironmentObject private var monitor: SystemMonitor
    let kind: Kind

    var body: some View {
        switch kind {
        case .memoryUsed:
            AnimatedNumberText("\(Fmt.size(monitor.memoryUsed)) in use", value: monitor.memoryUsed)
        case .diskFree:
            let free = max(0, monitor.diskTotal - monitor.diskUsed)
            AnimatedNumberText("\(Fmt.size(free)) free now", value: free)
        }
    }
}

private struct DashboardHealthHero: View {
    @EnvironmentObject private var monitor: SystemMonitor
    let onSelect: (Module) -> Void

    private struct Judgement {
        let title: String, detail: String, tint: Color, module: Module?
        let gaugeFraction: Double?, gaugeTint: Color
    }

    /// Flags a metric whenever its stat ring below turns red (`usageState == .bad`).
    private var judgement: Judgement {
        let signals: [(fraction: Double, title: String, detail: String, module: Module)] = [
            (monitor.diskFraction, "Storage needs some breathing room",
             "Your disk is over 85% full. Review Cleanup or Large & Old Files before macOS starts feeling cramped.", .cleanup),
            (monitor.memoryFraction, "Memory use is elevated",
             "Active memory use is high. Free inactive memory now or inspect the apps doing the most work.", .activity),
            (monitor.cpuUsage, "Your Mac is working hard",
             "CPU use is elevated right now. Activity can show which processes are responsible.", .activity)
        ]
        if let flagged = signals.first(where: { MetricPresentationPolicy.usageState($0.fraction) == .bad }) {
            return Judgement(title: flagged.title, detail: flagged.detail,
                             tint: MetricPresentationPolicy.usageSemanticColor(flagged.fraction),
                             module: flagged.module, gaugeFraction: flagged.fraction,
                             gaugeTint: MetricPresentationPolicy.usageReadoutColor(flagged.fraction))
        }
        return Judgement(title: "Everything looks comfortably in range",
                         detail: "Geraldine is watching the useful signals. Nothing needs your attention right now.",
                         tint: Theme.accent, module: nil, gaugeFraction: nil, gaugeTint: Theme.accent)
    }

    var body: some View {
        let j = judgement
        if let module = j.module {
            Button { onSelect(module) } label: { content(j) }
                .buttonStyle(.actionableCard(padding: Theme.Spacing.lg, tier: .hero(j.tint), cornerRadius: Theme.Radius.hero))
        } else {
            content(j).card(padding: Theme.Spacing.lg, tier: .hero(j.tint), cornerRadius: Theme.Radius.hero)
        }
    }

    private func content(_ j: Judgement) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            if let fraction = j.gaugeFraction {
                GaugeRing(value: fraction, lineWidth: 8, tint: j.gaugeTint) {
                    AnimatedNumberText(Fmt.percent(fraction), value: fraction * 100)
                        .font(.rounded(19, .semibold)).foregroundStyle(j.gaugeTint)
                }
                .frame(width: 84, height: 84)
            } else {
                ZStack {
                    Circle().stroke(
                        AngularGradient(colors: [Theme.accent2, Theme.accent, Theme.accent2],
                                        center: .center, startAngle: .degrees(-90), endAngle: .degrees(270)),
                        style: StrokeStyle(lineWidth: 8, lineCap: .round)
                    )
                    GeraldineMark(size: 44, showsPlate: false)
                }
                .frame(width: 84, height: 84)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(j.title).font(.geraldineTitle).foregroundStyle(.primary)
                Text(j.detail).font(.geraldineBody).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.md)
            if j.module != nil {
                Image(systemName: "arrow.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(j.tint)
                    .frame(width: 32, height: 32)
                    .background(Theme.decorativeFill(j.tint), in: Circle())
            }
        }
    }
}

private struct DashboardStatTiles: View {
    @EnvironmentObject private var monitor: SystemMonitor
    let onActivity: (ActivitySection) -> Void
    let onModule: (Module) -> Void

    private static let columns = [GridItem(.adaptive(minimum: 180), spacing: 16)]

    var body: some View {
        let freeDisk = max(0, monitor.diskTotal - monitor.diskUsed)
        LazyVGrid(columns: Self.columns, spacing: Theme.Spacing.md) {
            Button { onActivity(.cpu) } label: {
                StatTile(icon: "cpu", title: "CPU", value: Fmt.percent(monitor.cpuUsage),
                         valueAnimationValue: monitor.cpuUsage * 100, caption: "In Use",
                         fraction: monitor.cpuUsage, tint: Theme.Chart.status(for: monitor.cpuUsage),
                         valueTint: MetricPresentationPolicy.usageReadoutColor(monitor.cpuUsage))
            }.buttonStyle(.plain).help("Inspect CPU activity")

            Button { onActivity(.memory) } label: {
                StatTile(icon: "memorychip", title: "Memory", value: Fmt.percent(monitor.memoryFraction),
                         valueAnimationValue: monitor.memoryFraction * 100,
                         caption: Fmt.size(monitor.memoryUsed), captionAnimationValue: monitor.memoryUsed,
                         fraction: monitor.memoryFraction, tint: Theme.Chart.status(for: monitor.memoryFraction),
                         valueTint: MetricPresentationPolicy.usageReadoutColor(monitor.memoryFraction))
            }.buttonStyle(.plain).help("Inspect memory activity")

            Button { onModule(.storage) } label: {
                StatTile(icon: "internaldrive", title: "Storage", value: Fmt.percent(monitor.diskFraction),
                         valueAnimationValue: monitor.diskFraction * 100,
                         caption: "\(Fmt.size(freeDisk)) Free", captionAnimationValue: freeDisk,
                         fraction: monitor.diskFraction, tint: Theme.Chart.status(for: monitor.diskFraction),
                         valueTint: MetricPresentationPolicy.usageReadoutColor(monitor.diskFraction))
            }.buttonStyle(.plain).help("Inspect storage")

            Button { onModule(.battery) } label: { batteryTile }
                .buttonStyle(.plain).help("Inspect power and battery")
        }
    }

    @ViewBuilder private var batteryTile: some View {
        if let level = monitor.batteryLevel {
            StatTile(icon: monitor.batteryCharging ? "battery.100.bolt" : "battery.100", title: "Battery",
                     value: Fmt.percent(level), valueAnimationValue: level * 100,
                     caption: monitor.batteryCharging ? "Charging"
                        : (monitor.batteryHealth.map { "Health \(Fmt.percent($0))" } ?? "On Battery"),
                     captionAnimationValue: monitor.batteryHealth.map { $0 * 100 },
                     fraction: level, tint: Theme.Chart.batteryLevel(level),
                     valueTint: MetricPresentationPolicy.batteryReadoutColor(level: level))
        } else if monitor.hasBattery {
            StatTile(icon: "questionmark.circle", title: "Battery", value: "—",
                     caption: "Level Unavailable", fraction: 0, tint: .secondary, valueTint: .secondary)
        } else {
            VStack(spacing: 12) {
                HStack {
                    Label("Power", systemImage: "powerplug").font(.rounded(13, .medium)).foregroundStyle(.secondary)
                    Spacer()
                }
                VStack(spacing: Theme.Spacing.xs) {
                    ZStack {
                        Circle().fill(Theme.decorativeFill(Theme.green, strength: .standard))
                        Image(systemName: "powerplug.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(Theme.green)
                    }
                    .frame(width: 56, height: 56)
                    Text("AC Power").font(.rounded(15, .semibold)).foregroundStyle(.primary)
                    Text("Plugged In").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(height: 104)
            }
            .frame(maxWidth: .infinity)
            .card(tier: .quiet)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Power: plugged in to AC")
        }
    }
}

private struct DashboardNetworkCard: View {
    @EnvironmentObject private var monitor: SystemMonitor
    @ObservedObject var network: NetworkMonitor
    @AppStorage("networkRateUnit") private var networkRateUnitRawValue = NetworkRateUnit.bytesPerSecond.rawValue

    private var unit: NetworkRateUnit { NetworkRateUnit(rawValue: networkRateUnitRawValue) ?? .bytesPerSecond }

    var body: some View {
        let stats = NetworkThroughputStats(samples: monitor.networkHistory,
                                           currentDown: monitor.netDown, currentUp: monitor.netUp)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label("Network", systemImage: network.online ? "wifi" : "wifi.slash")
                    .font(.rounded(13, .medium)).foregroundStyle(.secondary)
                Spacer()
                if network.online {
                    HStack(spacing: Theme.Spacing.md) {
                        rateReadout(icon: "arrow.down", value: stats.currentDown, tint: Theme.Chart.blue, label: "Download")
                        rateReadout(icon: "arrow.up", value: stats.currentUp, tint: Theme.Chart.mint, label: "Upload")
                    }
                }
            }

            if network.online {
                NetworkTimelineGraph(samples: monitor.networkHistory, window: SystemMonitor.liveHistoryWindow,
                                     now: Date(), downTint: Theme.Chart.blue, upTint: Theme.Chart.mint,
                                     downReference: stats.averageDown, upReference: stats.averageUp,
                                     showsInspection: true, rateUnit: unit, maximumPointCount: 160)
                    .frame(height: 76)
                    .accessibilityLabel("Network throughput history")

                if stats.hasSamples {
                    HStack(spacing: Theme.Spacing.md) {
                        footnoteCluster("Avg 5m", down: stats.averageDown, up: stats.averageUp)
                        footnoteCluster("Peak 5m", down: stats.peakDown, up: stats.peakUp)
                        Spacer()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        "Average download \(Fmt.rate(stats.averageDown, unit: unit)), " +
                        "average upload \(Fmt.rate(stats.averageUp, unit: unit)), " +
                        "peak download \(Fmt.rate(stats.peakDown, unit: unit)), " +
                        "peak upload \(Fmt.rate(stats.peakUp, unit: unit))"
                    )
                }
            } else {
                Label("Network Offline", systemImage: "wifi.slash")
                    .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 76)
            }
        }
        .card(tier: .quiet, cornerRadius: Theme.Radius.raised)
    }

    private func rateReadout(icon: String, value: Double, tint: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.rounded(11, .bold)).foregroundStyle(tint)
            AnimatedNumberText(Fmt.compactRate(value, unit: unit), value: unit.displayValue(for: value))
                .font(.rounded(16, .semibold)).foregroundStyle(tint)
        }
        // Fixed-width slot prevents per-second rate width jitter from re-laying out the page.
        .frame(minWidth: 100, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(Fmt.rate(value, unit: unit))")
    }

    private func footnoteCluster(_ label: String, down: Double, up: Double) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.rounded(9.5, .semibold)).tracking(0.7).textCase(.uppercase).foregroundStyle(.tertiary)
            Text("↓ \(Fmt.compactRate(down, unit: unit))  ↑ \(Fmt.compactRate(up, unit: unit))")
                .font(.rounded(11, .medium).monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}
