import Foundation
import GeraldineControl

enum ControlSettingsError: Error, LocalizedError {
    case readOnly(String)
    case unknownKey(String)
    case invalidValue(key: String, message: String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .readOnly(let key): return "\"\(key)\" is read-only."
        case .unknownKey(let key): return "Unknown setting \"\(key)\"."
        case .invalidValue(let key, let message): return "Invalid value for \(key): \(message)"
        case .failed(let message): return message
        }
    }
}

enum ControlWidgetError: Error, LocalizedError {
    case unknownWidget(String)
    case unknownSize(String)
    case unknownTarget(String)
    case notResizable(String)

    var errorDescription: String? {
        switch self {
        case .unknownWidget(let id): return "Unknown widget \"\(id)\"."
        case .unknownSize(let size): return "Unknown widget size \"\(size)\"."
        case .unknownTarget(let id): return "The layout has no widget \"\(id)\"."
        case .notResizable(let id): return "Widget \"\(id)\" cannot be resized."
        }
    }
}

/// The live settings surface. Every setter goes through the same controller the
/// UI uses, so it applies immediately and persists through the existing didSet
/// hooks. Nothing here writes a preference behind a live object's back.
@MainActor
final class ControlSettings {
    private var state: AppState { .shared }
    private let defaults: UserDefaults
    private let keepAwakeProvider: @MainActor () -> KeepAwakeController
    private var keepAwake: KeepAwakeController { keepAwakeProvider() }
    private var calendar: CalendarSettingsStore { state.calendar }
    private var tools: PowerToolsController { state.powerTools }

    init(
        defaults: UserDefaults = .standard,
        keepAwake: @escaping @MainActor () -> KeepAwakeController = { AppState.shared.keepAwake }
    ) {
        self.defaults = defaults
        self.keepAwakeProvider = keepAwake
    }

    // MARK: - Accessors

    /// How one catalog key reads from and writes to its live controller. Values
    /// reaching `write` already passed `SettingsCatalog.parse`; the guards here
    /// only defend the controller's own types.
    private struct Accessor {
        var read: @MainActor (ControlSettings, SettingDefinition) -> JSONValue
        var write: @MainActor (ControlSettings, JSONValue, SettingDefinition) throws -> Void
    }

    private typealias Owner<Object> = @MainActor (ControlSettings) -> Object

    private static func invalid(_ definition: SettingDefinition, _ message: String) -> ControlSettingsError {
        .invalidValue(key: definition.key, message: message)
    }

    private static func flag<Object>(_ owner: @escaping Owner<Object>, _ path: ReferenceWritableKeyPath<Object, Bool>) -> Accessor {
        Accessor(
            read: { settings, _ in .bool(owner(settings)[keyPath: path]) },
            write: { settings, value, definition in
                guard let flag = value.boolValue else { throw invalid(definition, "expected true or false") }
                owner(settings)[keyPath: path] = flag
            })
    }

    private static func choice<Object, Value: RawRepresentable>(
        _ owner: @escaping Owner<Object>, _ path: ReferenceWritableKeyPath<Object, Value>, expected: String
    ) -> Accessor where Value.RawValue == String {
        Accessor(
            read: { settings, _ in .string(owner(settings)[keyPath: path].rawValue) },
            write: { settings, value, definition in
                guard let parsed = value.stringValue.flatMap(Value.init(rawValue:)) else { throw invalid(definition, "expected \(expected)") }
                owner(settings)[keyPath: path] = parsed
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
            "keepAwake.idleActivityDelayMinutes": Accessor(
                read: { settings, _ in .int(settings.keepAwake.idleActivityDelayMinutes) },
                write: { settings, value, definition in
                    guard let minutes = value.intValue else { throw invalid(definition, "expected an integer") }
                    settings.keepAwake.idleActivityDelayMinutes = minutes
                }),
            "appShape": choice(app, \.appShape, expected: "an app shape"),
            "networkRateUnit": Accessor(
                read: { settings, _ in .string(settings.networkRateUnit.rawValue) },
                write: { settings, value, definition in
                    guard let raw = value.stringValue, NetworkRateUnit(rawValue: raw) != nil else {
                        throw invalid(definition, "expected bytesPerSecond or bitsPerSecond")
                    }
                    settings.defaults.set(raw, forKey: "networkRateUnit")
                }),
            // ControlHost refreshes the launch-at-login cache off the main
            // actor before `settings get` or `set` reads this key.
            "launchAtLogin": Accessor(
                read: { _, _ in .bool(LaunchAtLogin.cachedIsEnabled) },
                write: { _, value, definition in
                    guard let enabled = value.boolValue else { throw invalid(definition, "expected true or false") }
                    guard LaunchAtLogin.set(enabled) else {
                        throw ControlSettingsError.failed(
                            "macOS rejected the login-item change. Allow Geraldine in System Settings > General > Login Items."
                        )
                    }
                }),
            "menuBar.metric": Accessor(
                read: { settings, _ in .string(settings.menuBarMetric.rawValue) },
                write: { settings, value, definition in
                    guard let metric = value.stringValue.flatMap(MetricKind.init(rawValue:)) else { throw invalid(definition, "expected a metric") }
                    settings.state.layout.setShown(.metric(metric), true)
                    settings.state.layout.moveToFront(.metric(metric))
                }),
            "geraldine.widgetLayout.v3": Accessor(
                read: { settings, _ in settings.layoutValue() },
                write: { settings, value, _ in try settings.applyLayout(value) }),
            "geraldine.aiUsage.connected": Accessor(
                read: { settings, _ in settings.connectedUsageValue() },
                write: { _, _, definition in
                    throw ControlSettingsError.readOnly(definition.key)
                }),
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
            // Stored as the weekday number, exposed by name.
            "calendar.firstWeekday": Accessor(
                read: { settings, definition in
                    SettingsCatalog.exposedValue(.int(settings.calendar.firstWeekday.rawValue), for: definition)
                },
                write: { settings, value, definition in
                    let stored = SettingsCatalog.storedValue(value, for: definition).intValue
                    guard let weekday = stored.flatMap(FirstWeekday.init(rawValue:)) else { throw invalid(definition, "expected a weekday") }
                    settings.calendar.firstWeekday = weekday
                }),
            "calendar.showWeekNumbers": flag(calendar, \.showWeekNumbers),
            "calendar.highlightWeekends": flag(calendar, \.highlightWeekends),
            "calendar.clockStyle": choice(calendar, \.clockStyle, expected: "a clock style"),
            "calendar.showSeconds": flag(calendar, \.showSeconds),
            "calendar.dateStyle": choice(calendar, \.dateStyle, expected: "a date style"),
            "calendar.customDateFormat": Accessor(
                read: { settings, _ in .string(settings.calendar.customDateFormat) },
                write: { settings, value, definition in
                    guard let format = value.stringValue else { throw invalid(definition, "expected a date format") }
                    settings.calendar.customDateFormat = format
                }),
            "calendar.showWorldClocks": flag(calendar, \.showWorldClocks),
            "calendar.showDayNightIcons": flag(calendar, \.showDayNightIcons),
            "calendar.showTimeTravel": flag(calendar, \.showTimeTravel),
            "calendar.worldClocks.v1": Accessor(
                read: { settings, _ in
                    .array(settings.calendar.clocks.map { .object(["timeZoneID": .string($0.timeZoneID), "label": .string($0.label)]) })
                },
                write: { settings, value, _ in settings.calendar.clocks = try settings.clocks(from: value) })
        ]
    }()

    private var networkRateUnit: NetworkRateUnit {
        defaults.string(forKey: "networkRateUnit").flatMap(NetworkRateUnit.init(rawValue:)) ?? .bytesPerSecond
    }

    private var menuBarMetric: MetricKind {
        state.layout.menuBarKind(hasBattery: state.monitor.hasBattery)
    }

    // MARK: - Reading and writing

    func snapshot() -> [String: JSONValue] {
        SettingsCatalog.definitions.reduce(into: [:]) { values, definition in
            values[definition.key] = value(for: definition)
        }
    }

    func value(for definition: SettingDefinition) -> JSONValue {
        Self.accessors[definition.key]?.read(self, definition) ?? definition.defaultValue
    }

    func definitionsValue() -> JSONValue {
        .array(SettingsCatalog.definitions.map(\.json))
    }

    func set(key: String, rawValue: String) throws -> (previous: JSONValue, current: JSONValue) {
        guard let definition = SettingsCatalog.definition(for: key) else { throw ControlSettingsError.unknownKey(key) }
        guard !definition.readOnly else { throw ControlSettingsError.readOnly(key) }
        let value: JSONValue
        do {
            value = try SettingsCatalog.parse(rawValue, for: definition)
        } catch {
            throw ControlSettingsError.invalidValue(key: key, message: error.localizedDescription)
        }
        guard let accessor = Self.accessors[key] else { throw ControlSettingsError.unknownKey(key) }
        let previous = accessor.read(self, definition)
        try accessor.write(self, value, definition)
        return (previous, accessor.read(self, definition))
    }

    private func clocks(from value: JSONValue) throws -> [WorldClock] {
        let key = "calendar.worldClocks.v1"
        guard let array = value.arrayValue else { throw ControlSettingsError.invalidValue(key: key, message: "expected a JSON array of {timeZoneID,label}") }
        return try array.map { element in
            guard let object = element.objectValue,
                  let identifier = object["timeZoneID"]?.stringValue,
                  TimeZone(identifier: identifier) != nil else {
                throw ControlSettingsError.invalidValue(key: key, message: "each clock needs a valid IANA timeZoneID")
            }
            return WorldClock(timeZoneID: identifier, label: object["label"]?.stringValue ?? "")
        }
    }

    private func applyLayout(_ value: JSONValue) throws {
        let key = "geraldine.widgetLayout.v3"
        guard let array = value.arrayValue, !array.isEmpty else {
            throw ControlSettingsError.invalidValue(key: key, message: "expected a non-empty JSON array of {kind,size,isShown}")
        }
        let items = try array.map { element -> WidgetItem in
            guard let object = element.objectValue,
                  let kind = object["kind"]?.stringValue.flatMap(WidgetKind.init(id:)) else {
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

    // MARK: - Layout values

    func layoutValue() -> JSONValue {
        .array(state.layout.items.map { item in
            .object([
                "kind": .string(item.kind.id),
                "title": .string(item.kind.title),
                "size": .string(item.size.rawValue),
                "isShown": .bool(item.isShown),
                "canResize": .bool(item.kind.canResize)
            ])
        })
    }

    private func connectedUsageValue() -> JSONValue {
        let identities = state.layout.items.compactMap { item -> String? in
            guard item.isShown, case .aiUsage(let identity) = item.kind else { return nil }
            return identity.id
        }
        return .array(identities.sorted().map(JSONValue.string))
    }

    // MARK: - Widgets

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

    /// Arguments and options were already checked against the shared grammar,
    /// so only the live layout can still reject them.
    func widgetsAction(
        subcommand: String,
        arguments: [String],
        options: [String: String]
    ) throws -> (result: JSONValue, text: [String]) {
        let layout = state.layout
        func kind(_ identifier: String) throws -> WidgetKind {
            guard let kind = WidgetKind(id: identifier) else { throw ControlWidgetError.unknownWidget(identifier) }
            guard layout.items.contains(where: { $0.kind == kind }) else { throw ControlWidgetError.unknownTarget(identifier) }
            return kind
        }

        let message: String
        switch subcommand {
        case "list":
            return (widgetsListResult(), widgetsListText())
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
        default:
            throw ControlWidgetError.unknownWidget(subcommand)
        }
        return (widgetsListResult(), [message, "Menu bar: \(menuBarMetric.title)."] + widgetsListText())
    }
}
