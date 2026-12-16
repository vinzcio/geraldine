import Foundation
import GeraldineControl

enum ControlSettingsError: Error, LocalizedError {
    case readOnly(String), unknownKey(String), invalidValue(key: String, message: String), failed(String)

    var errorDescription: String? {
        switch self {
        case .readOnly(let key): "\"\(key)\" is read-only."
        case .unknownKey(let key): "Unknown setting \"\(key)\"."
        case .invalidValue(let key, let message): "Invalid value for \(key): \(message)"
        case .failed(let message): message
        }
    }
}

enum ControlWidgetError: Error, LocalizedError {
    case unknownWidget(String), unknownSize(String), unknownTarget(String), notResizable(String)

    var errorDescription: String? {
        switch self {
        case .unknownWidget(let id): "Unknown widget \"\(id)\"."
        case .unknownSize(let size): "Unknown widget size \"\(size)\"."
        case .unknownTarget(let id): "The layout has no widget \"\(id)\"."
        case .notResizable(let id): "Widget \"\(id)\" cannot be resized."
        }
    }
}

/// Live settings and widget layout adapter. Every write flows through the same
/// controllers and `didSet` hooks the UI uses.
@MainActor
final class ControlSettings {
    private var state: AppState { .shared }
    private let defaults: UserDefaults
    private let keepAwakeProvider: @MainActor () -> KeepAwakeController
    private let appearanceProvider: @MainActor () -> SystemAppearanceController
    private var keepAwake: KeepAwakeController { keepAwakeProvider() }
    private var calendar: CalendarSettingsStore { state.calendar }
    private var tools: PowerToolsController { state.powerTools }

    init(
        defaults: UserDefaults = .standard,
        keepAwake: @escaping @MainActor () -> KeepAwakeController = { AppState.shared.keepAwake },
        appearance: @escaping @MainActor () -> SystemAppearanceController = { AppState.shared.appearance }
    ) {
        self.defaults = defaults
        self.keepAwakeProvider = keepAwake
        self.appearanceProvider = appearance
    }

    // MARK: - Accessors

    private struct Accessor {
        var read: @MainActor (ControlSettings, SettingDefinition) -> JSONValue
        var write: @MainActor (ControlSettings, JSONValue, SettingDefinition) throws -> Void
    }

    private typealias Owner<Object> = @MainActor (ControlSettings) -> Object

    private static func invalid(_ definition: SettingDefinition, _ message: String) -> ControlSettingsError {
        .invalidValue(key: definition.key, message: message)
    }

    private static func flag<Object>(_ owner: @escaping Owner<Object>, _ path: ReferenceWritableKeyPath<Object, Bool>) -> Accessor {
        Accessor(read: { s, _ in .bool(owner(s)[keyPath: path]) },
                 write: { s, v, d in
                     guard let flag = v.boolValue else { throw invalid(d, "expected true or false") }
                     owner(s)[keyPath: path] = flag
                 })
    }

    private static func intAccessor<Object>(_ owner: @escaping Owner<Object>, _ path: ReferenceWritableKeyPath<Object, Int>) -> Accessor {
        Accessor(read: { s, _ in .int(owner(s)[keyPath: path]) },
                 write: { s, v, d in
                     guard let number = v.intValue else { throw invalid(d, "expected an integer") }
                     owner(s)[keyPath: path] = number
                 })
    }

    private static func stringAccessor<Object>(
        _ owner: @escaping Owner<Object>, _ path: ReferenceWritableKeyPath<Object, String>, expected: String
    ) -> Accessor {
        Accessor(read: { s, _ in .string(owner(s)[keyPath: path]) },
                 write: { s, v, d in
                     guard let text = v.stringValue else { throw invalid(d, "expected \(expected)") }
                     owner(s)[keyPath: path] = text
                 })
    }

    private static func choice<Object, Value: RawRepresentable>(
        _ owner: @escaping Owner<Object>, _ path: ReferenceWritableKeyPath<Object, Value>, expected: String
    ) -> Accessor where Value.RawValue == String {
        Accessor(read: { s, _ in .string(owner(s)[keyPath: path].rawValue) },
                 write: { s, v, d in
                     guard let parsed = v.stringValue.flatMap(Value.init(rawValue:)) else { throw invalid(d, "expected \(expected)") }
                     owner(s)[keyPath: path] = parsed
                 })
    }

    private static let accessors: [String: Accessor] = {
        let awake: Owner<KeepAwakeController> = { $0.keepAwake }
        let app: Owner<AppState> = { $0.state }
        let tools: Owner<PowerToolsController> = { $0.tools }
        let calendar: Owner<CalendarSettingsStore> = { $0.calendar }
        return [
            "keepAwake.defaultDuration": choice(awake, \.defaultDuration, expected: "a Keep Awake duration"),
            "keepAwake.allowDisplaySleep": flag(awake, \.allowDisplaySleep),
            "keepAwake.deactivateOnBattery": flag(awake, \.deactivateOnBattery),
            "keepAwake.pauseWhenScreenLocked": flag(awake, \.pauseWhenScreenLocked),
            "keepAwake.simulateIdleActivity": flag(awake, \.simulateIdleActivity),
            "keepAwake.idleActivityDelayMinutes": intAccessor(awake, \.idleActivityDelayMinutes),
            "systemAppearance": Accessor(
                read: { s, _ in
                    let appearance = s.appearanceProvider()
                    appearance.refresh()
                    return appearance.mode.map { .string($0.rawValue) } ?? .null
                },
                write: { s, v, d in
                    guard let mode = v.stringValue.flatMap(SystemAppearanceMode.init(rawValue:)) else {
                        throw invalid(d, "expected light, dark, or auto")
                    }
                    let appearance = s.appearanceProvider()
                    guard appearance.mode != nil else {
                        throw ControlSettingsError.failed("This macOS does not let Geraldine change the appearance.")
                    }
                    appearance.select(mode)
                }),
            "appShape": choice(app, \.appShape, expected: "an app shape"),
            "networkRateUnit": Accessor(
                read: { s, _ in .string(s.networkRateUnit.rawValue) },
                write: { s, v, d in
                    guard let raw = v.stringValue, NetworkRateUnit(rawValue: raw) != nil else {
                        throw invalid(d, "expected bytesPerSecond or bitsPerSecond")
                    }
                    s.defaults.set(raw, forKey: "networkRateUnit")
                }),
            // ControlHost refreshes LaunchAtLogin off-actor before `settings get|set` reads this key.
            "launchAtLogin": Accessor(
                read: { _, _ in .bool(LaunchAtLogin.cachedIsEnabled) },
                write: { _, v, d in
                    guard let enabled = v.boolValue else { throw invalid(d, "expected true or false") }
                    guard LaunchAtLogin.set(enabled) else {
                        throw ControlSettingsError.failed("macOS rejected the login-item change. Allow Geraldine in System Settings > General > Login Items.")
                    }
                }),
            "menuBar.metric": Accessor(
                read: { s, _ in .string(s.menuBarMetric.rawValue) },
                write: { s, v, d in
                    guard let metric = v.stringValue.flatMap(MetricKind.init(rawValue:)) else { throw invalid(d, "expected a metric") }
                    s.state.layout.setShown(.metric(metric), true)
                    s.state.layout.moveToFront(.metric(metric))
                }),
            "geraldine.widgetLayout.v3": Accessor(read: { s, _ in s.layoutValue() }, write: { s, v, _ in try s.applyLayout(v) }),
            "geraldine.aiUsage.connected": Accessor(read: { s, _ in s.connectedUsageValue() }, write: { _, _, d in throw ControlSettingsError.readOnly(d.key) }),
            "powerTools.dock.actionsEnabled": flag(tools, \.dockActionsEnabled),
            "powerTools.dock.windowPreviewsEnabled": flag(tools, \.dockWindowPreviewsEnabled),
            "powerTools.dock.activeClickBehavior": choice(tools, \.activeDockClickBehavior, expected: "a Dock active-click behavior"),
            "powerTools.dock.middleClickBehavior": choice(tools, \.middleClickBehavior, expected: "a Dock middle-click behavior"),
            "powerTools.dock.shiftClickNewWindow": flag(tools, \.shiftClickNewWindow),
            "powerTools.window.unminimizeOnActivation": flag(tools, \.unminimizeOnActivation),
            "powerTools.window.greenButtonFillsWindow": flag(tools, \.greenButtonFillsWindow),
            "powerTools.window.yellowButtonHidesApp": flag(tools, \.yellowButtonHidesApp),
            "powerTools.window.missionControlTwoFingerClose": flag(tools, \.missionControlTwoFingerClose),
            "powerTools.keyboard.commandQDoubleTap": flag(tools, \.commandQDoubleTap),
            "powerTools.keyboard.commandWDoubleTap": flag(tools, \.commandWDoubleTap),
            "powerTools.finder.returnOpens": flag(tools, \.finderReturnOpens),
            "powerTools.finder.cutPaste": flag(tools, \.finderCutPaste),
            "powerTools.finder.optionNNewFile": flag(tools, \.finderOptionNNewFile),
            "powerTools.finder.backspaceMovesToTrash": flag(tools, \.finderBackspaceMovesToTrash),
            "calendar.showCalendar": flag(calendar, \.showCalendar),
            "calendar.firstWeekday": Accessor(
                read: { s, d in SettingsCatalog.exposedValue(.int(s.calendar.firstWeekday.rawValue), for: d) },
                write: { s, v, d in
                    guard let weekday = SettingsCatalog.storedValue(v, for: d).intValue.flatMap(FirstWeekday.init(rawValue:)) else {
                        throw invalid(d, "expected a weekday")
                    }
                    s.calendar.firstWeekday = weekday
                }),
            "calendar.showWeekNumbers": flag(calendar, \.showWeekNumbers),
            "calendar.highlightWeekends": flag(calendar, \.highlightWeekends),
            "calendar.clockStyle": choice(calendar, \.clockStyle, expected: "a clock style"),
            "calendar.showSeconds": flag(calendar, \.showSeconds),
            "calendar.dateStyle": choice(calendar, \.dateStyle, expected: "a date style"),
            "calendar.customDateFormat": stringAccessor(calendar, \.customDateFormat, expected: "a date format"),
            "calendar.showWorldClocks": flag(calendar, \.showWorldClocks),
            "calendar.showDayNightIcons": flag(calendar, \.showDayNightIcons),
            "calendar.showTimeTravel": flag(calendar, \.showTimeTravel),
            "calendar.worldClocks.v1": Accessor(
                read: { s, _ in .array(s.calendar.clocks.map { .object(["timeZoneID": .string($0.timeZoneID), "label": .string($0.label)]) }) },
                write: { s, v, _ in s.calendar.clocks = try s.clocks(from: v) })
        ]
    }()

    private var networkRateUnit: NetworkRateUnit {
        defaults.string(forKey: "networkRateUnit").flatMap(NetworkRateUnit.init(rawValue:)) ?? .bytesPerSecond
    }

    private var menuBarMetric: MetricKind { state.layout.menuBarKind(hasBattery: state.monitor.hasBattery) }

    // MARK: - Reading and writing

    func snapshot() -> [String: JSONValue] {
        SettingsCatalog.definitions.reduce(into: [:]) { $0[$1.key] = value(for: $1) }
    }

    func value(for definition: SettingDefinition) -> JSONValue {
        Self.accessors[definition.key]?.read(self, definition) ?? definition.defaultValue
    }

    func definitionsValue() -> JSONValue { SettingsCatalog.definitionsJSON }

    func set(key: String, rawValue: String) throws -> (previous: JSONValue, current: JSONValue) {
        guard let definition = SettingsCatalog.definition(for: key) else { throw ControlSettingsError.unknownKey(key) }
        guard !definition.readOnly else { throw ControlSettingsError.readOnly(key) }
        let value: JSONValue
        do { value = try SettingsCatalog.parse(rawValue, for: definition) }
        catch { throw ControlSettingsError.invalidValue(key: key, message: error.localizedDescription) }
        guard let accessor = Self.accessors[key] else { throw ControlSettingsError.unknownKey(key) }
        let previous = accessor.read(self, definition)
        try accessor.write(self, value, definition)
        return (previous, accessor.read(self, definition))
    }

    private func clocks(from value: JSONValue) throws -> [WorldClock] {
        let key = "calendar.worldClocks.v1"
        guard let array = value.arrayValue else { throw ControlSettingsError.invalidValue(key: key, message: "expected a JSON array of {timeZoneID,label}") }
        return try array.map { element in
            guard let object = element.objectValue, let id = object["timeZoneID"]?.stringValue, TimeZone(identifier: id) != nil else {
                throw ControlSettingsError.invalidValue(key: key, message: "each clock needs a valid IANA timeZoneID")
            }
            return WorldClock(timeZoneID: id, label: object["label"]?.stringValue ?? "")
        }
    }

    private func applyLayout(_ value: JSONValue) throws {
        let key = "geraldine.widgetLayout.v3"
        guard let array = value.arrayValue, !array.isEmpty else {
            throw ControlSettingsError.invalidValue(key: key, message: "expected a non-empty JSON array of {kind,size,isShown}")
        }
        let items = try array.map { element -> WidgetItem in
            guard let object = element.objectValue, let kind = object["kind"]?.stringValue.flatMap(WidgetKind.init(id:)) else {
                throw ControlSettingsError.invalidValue(key: key, message: "each item needs a known kind")
            }
            var size: WidgetSize = kind.canResize ? .small : .large
            if let rawSize = object["size"]?.stringValue {
                guard let parsed = WidgetSize(rawValue: rawSize) else { throw ControlSettingsError.invalidValue(key: key, message: "unknown size \"\(rawSize)\"") }
                size = parsed
            }
            return WidgetItem(kind, size, isShown: object["isShown"]?.boolValue ?? true)
        }
        state.layout.replaceItems(items)
    }

    // MARK: - Layout and widgets

    func layoutValue() -> JSONValue {
        .array(state.layout.items.map { item in
            .object(["kind": .string(item.kind.id), "title": .string(item.kind.title),
                     "size": .string(item.size.rawValue), "isShown": .bool(item.isShown),
                     "canResize": .bool(item.kind.canResize)])
        })
    }

    private func connectedUsageValue() -> JSONValue {
        let identities = state.layout.items.compactMap { item -> String? in
            guard item.isShown, case .aiUsage(let identity) = item.kind else { return nil }
            return identity.id
        }
        return .array(identities.sorted().map(JSONValue.string))
    }

    func widgetsListText() -> [String] {
        let barKind = menuBarMetric
        var lines = ["Widgets in popover order:"]
        for item in state.layout.items {
            let menuBar = item.kind.metric == barKind ? " (menu bar)" : ""
            lines.append("  \(item.isShown ? "[x]" : "[ ]") \(item.kind.id)  \(item.kind.title) — \(item.size.rawValue)\(menuBar)")
        }
        lines.append("The first shown metric drives the menu-bar item.")
        return lines
    }

    func widgetsListResult() -> JSONValue {
        .object(["items": layoutValue(), "menuBarMetric": .string(menuBarMetric.rawValue)])
    }

    func widgetsAction(subcommand: String, arguments: [String], options: [String: String]) throws -> (result: JSONValue, text: [String]) {
        let layout = state.layout
        func kind(_ identifier: String) throws -> WidgetKind {
            guard let kind = WidgetKind(id: identifier) else { throw ControlWidgetError.unknownWidget(identifier) }
            guard layout.items.contains(where: { $0.kind == kind }) else { throw ControlWidgetError.unknownTarget(identifier) }
            return kind
        }
        let message: String
        switch subcommand {
        case "list": return (widgetsListResult(), widgetsListText())
        case "show", "hide":
            let target = try kind(arguments[1])
            layout.setShown(target, subcommand == "show")
            message = "\(subcommand == "show" ? "Showed" : "Hid") \(target.title)."
        case "size":
            let target = try kind(arguments[1])
            guard target.canResize else { throw ControlWidgetError.notResizable(target.id) }
            guard let size = WidgetSize(rawValue: arguments[2]) else { throw ControlWidgetError.unknownSize(arguments[2]) }
            layout.setSize(target, size)
            message = "Set \(target.title) to \(size.rawValue)."
        case "move":
            let target = try kind(arguments[1])
            if options["position"] == "before" {
                guard let identifier = options["before"] else { throw ControlWidgetError.unknownTarget("(missing)") }
                let anchor = try kind(identifier)
                guard anchor != target else { throw ControlWidgetError.unknownTarget(identifier) }
                layout.move(target, before: anchor)
                message = "Moved \(target.title) before \(anchor.title)."
            } else {
                layout.moveToFront(target)
                message = "Moved \(target.title) to the front."
            }
        case "reset":
            layout.reset()
            message = "Reset the popover layout to Geraldine's defaults."
        default: throw ControlWidgetError.unknownWidget(subcommand)
        }
        return (widgetsListResult(), [message, "Menu bar: \(menuBarMetric.title)."] + widgetsListText())
    }
}
