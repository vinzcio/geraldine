import SwiftUI

/// Declaration order is the sidebar order (groups filter it top to bottom) and
/// drives `navigationIndex`, so the detail slide direction matches what the user sees.
enum Module: String, CaseIterable, Identifiable {
    case dashboard, smartCare, activity, codingUsage, storage, battery, keepAwake, appearance, calendar
    case cleanup, largeFiles, uninstaller
    case powerTools, privacy, loginItems, maintenance, updater, permissions, settings

    var id: String { rawValue }
    var title: String { metadata.title }
    var systemImage: String { metadata.icon }
    var tint: Color { metadata.tint }
    var subtitle: String { metadata.subtitle }
    var group: Group { metadata.group }
    var navigationIndex: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    private var metadata: (title: String, icon: String, tint: Color, subtitle: String, group: Group) {
        switch self {
        case .dashboard:   ("Dashboard", "gauge.with.dots.needle.50percent", Theme.accent, "Live system vitals at a glance", .overview)
        case .smartCare:   ("Smart Care", "checkmark.seal.fill", Theme.accent, "One-tap health check and guided next steps", .overview)
        case .activity:    ("Activity", "waveform.path.ecg", Theme.accent2, "CPU, memory & top processes", .overview)
        case .codingUsage: ("Coding Usage", "terminal", Theme.indigo, "Accounts, remaining allowances, and reset times", .overview)
        case .storage:     ("Storage", "chart.pie.fill", Theme.mint, "What's using your disk", .overview)
        case .battery:     ("Battery", "battery.100", Theme.green, "Charge history, consumers & health", .overview)
        case .keepAwake:   ("Keep Awake", "eye.fill", Theme.orange, "Prevent idle sleep and display dimming", .overview)
        case .appearance:  ("Appearance", "circle.lefthalf.filled", Theme.accent, "Light mode, dark mode, or auto for your whole Mac", .overview)
        case .calendar:    ("Calendar & Clocks", "calendar", Theme.indigo, "Month calendar, world clocks & date format", .overview)
        case .cleanup:     ("Cleanup", "sparkles", Theme.accent2, "Clear caches, logs, and junk", .clean)
        case .largeFiles:  ("Large & Old Files", "doc.text.magnifyingglass", Theme.orange, "Find big and forgotten files", .clean)
        case .uninstaller: ("Uninstaller", "trash", Theme.rose, "Remove apps and their leftovers", .clean)
        case .powerTools:  ("Power Tools", "bolt.horizontal.circle.fill", Theme.indigo, "Dock, window, keyboard, and Finder controls", .tune)
        case .privacy:     ("Privacy", "hand.raised.fill", Theme.aqua, "Clear browsing data and traces", .tune)
        case .loginItems:  ("Login Items", "power", Theme.indigo, "Manage other apps and helpers that start up", .tune)
        case .maintenance: ("Maintenance", "wrench.and.screwdriver.fill", Theme.green, "Run macOS upkeep tasks", .tune)
        case .updater:     ("Updater", "arrow.triangle.2.circlepath", Theme.accent2, "Find apps that are out of date", .tune)
        case .permissions: ("Permissions", "lock.shield.fill", Theme.accent2, "Access Geraldine needs to do its job", .tune)
        case .settings:    ("Settings", "gearshape.fill", .secondary, "Appearance, behavior, access, and startup", .tune)
        }
    }

    enum Group: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case clean = "Clean"
        case tune = "Optimize"
        var id: String { rawValue }
    }

    static func modules(in group: Group) -> [Module] {
        allCases.filter { $0.group == group }
    }
}
