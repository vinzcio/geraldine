import AppKit
import Combine
import SwiftUI

/// The three choices in System Settings ▸ Appearance.
enum SystemAppearanceMode: String, CaseIterable, Identifiable {
    case light, dark, auto

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var icon: String { metadata.icon }
    var tint: Color { metadata.tint }
    var summary: String { metadata.summary }

    private var metadata: (icon: String, tint: Color, summary: String) {
        switch self {
        case .light: ("sun.max.fill", Theme.orange, "Always light")
        case .dark:  ("moon.fill", Theme.indigo, "Always dark")
        case .auto:  ("circle.lefthalf.filled", Theme.accent, "Light by day, dark at night")
        }
    }
}

/// macOS has no public call for changing the system appearance, so this goes to SkyLight,
/// where the setting lives. No permission or prompt is involved.
struct SystemAppearanceBackend {
    var isDark: () -> Bool
    var isAutomatic: () -> Bool
    var setDark: (Bool) -> Void
    var setAutomatic: (Bool) -> Void
    /// What Auto should show right now; missing when this macOS doesn't say. Ask off the main
    /// thread, one at a time: the first answer can take 30 ms, and macOS keeps an unlocked cache.
    var isNight: (@Sendable () -> Bool)?

    /// `nil` when this macOS no longer offers the calls.
    static let live: SystemAppearanceBackend? = {
        typealias Getter = @convention(c) () -> Bool
        typealias Setter = @convention(c) (Bool) -> Void
        typealias DayNight = @convention(c) (Bool, Bool) -> Int32
        let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        func symbol<T>(_ name: String) -> T? { dlsym(skyLight, name).map { unsafeBitCast($0, to: T.self) } }
        guard skyLight != nil,
              let isDark: Getter = symbol("SLSGetAppearanceThemeLegacy"),
              let isAutomatic: Getter = symbol("SLSGetAppearanceThemeSwitchesAutomatically"),
              let setDark: Setter = symbol("SLSSetAppearanceThemeLegacy"),
              let setAutomatic: Setter = symbol("SLSSetAppearanceThemeSwitchesAutomatically") else { return nil }
        let dayNight: DayNight? = symbol("SLSAppearanceThemeForEnvironment")
        return SystemAppearanceBackend(
            isDark: { isDark() }, isAutomatic: { isAutomatic() },
            setDark: { setDark($0) }, setAutomatic: { setAutomatic($0) },
            // The second argument re-reads the time zone, so travel can't leave this stale.
            isNight: dayNight.map { theme in { @Sendable in theme(false, true) == 1 } }
        )
    }()
}

/// Switches the whole Mac between Light, Dark, and Auto. macOS owns the setting; Geraldine
/// keeps no copy, so System Settings and Control Center always agree with it.
///
/// Auto alone isn't enough: macOS switches it only after 60 seconds without any input, which
/// working through sunset, or Stay Active, can hold off for hours. Turning Auto on again skips
/// that wait, so Geraldine does it once each time day and night change. macOS still picks the
/// theme and animates the change.
@MainActor
final class SystemAppearanceController: ObservableObject {
    /// `nil` when this macOS doesn't let Geraldine change the appearance.
    @Published private(set) var mode: SystemAppearanceMode?
    var summary: String { mode?.summary ?? "Not available on this macOS" }

    private let backend: SystemAppearanceBackend?
    private var wasNight: Bool?
    private var schedule: Task<Void, Never>?

    init(backend: SystemAppearanceBackend? = .live) {
        self.backend = backend
        refresh()
    }

    func start() {
        guard backend != nil, schedule == nil else { return }
        let minutes = Timer.publish(every: 60, tolerance: 10, on: .main, in: .common).autoconnect().map { _ in () }
        let wakes = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).map { _ in () }
        let checks = minutes.merge(with: wakes).prepend(()).values
        // One check at a time: a wake and the minute it made late arrive together.
        schedule = Task { [weak self] in
            for await _ in checks {
                guard let self else { return }
                await keepAutoOnTime()
            }
        }
    }

    func stop() {
        schedule?.cancel()
        schedule = nil
    }

    func refresh() {
        let current = backend.map { $0.isAutomatic() ? .auto : $0.isDark() ? SystemAppearanceMode.dark : .light }
        if mode != current { mode = current }
    }

    func select(_ mode: SystemAppearanceMode) {
        refresh()
        // macOS tells every app its theme changed even when it didn't, so picking the current Light or Dark does nothing.
        guard let backend, mode == .auto || mode != self.mode else { return }
        // Leaving Auto first also drops a one-off Light or Dark picked in Control Center,
        // so choosing Auto always lands on the right theme.
        if self.mode == .auto { backend.setAutomatic(false) }
        if mode == .auto { backend.setAutomatic(true) } else { backend.setDark(mode == .dark) }
        refresh()
    }

    func keepAutoOnTime() async {
        refresh()
        guard mode == .auto, let isNight = backend?.isNight else { wasNight = nil; return }
        let night = await Task.detached(priority: .utility, operation: isNight).value
        // Someone may have left Auto, or quit Geraldine, while that ran.
        refresh()
        guard mode == .auto, !Task.isCancelled else { wasNight = nil; return }
        if night != wasNight { backend?.setAutomatic(true) }
        wasNight = night
    }
}
