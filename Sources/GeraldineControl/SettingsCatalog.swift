import Foundation

public enum SettingKind: String, Codable, Sendable {
    case bool, int, enumeration, string, json
}

public struct SettingDefinition: Codable, Equatable, Sendable {
    public var key: String
    public var summary: String
    public var kind: SettingKind
    public var options: [String]
    /// Optional mapping from agent-facing option names to persisted storage values.
    public var optionStorage: [String: JSONValue]?
    public var defaultValue: JSONValue
    public var requiresRunningApp: Bool
    public var readOnly: Bool
    public var sideEffects: [String]

    public init(
        key: String, summary: String, kind: SettingKind, options: [String] = [],
        optionStorage: [String: JSONValue]? = nil, defaultValue: JSONValue,
        requiresRunningApp: Bool = false, readOnly: Bool = false, sideEffects: [String] = []
    ) {
        self.key = key; self.summary = summary; self.kind = kind; self.options = options
        self.optionStorage = optionStorage; self.defaultValue = defaultValue
        self.requiresRunningApp = requiresRunningApp; self.readOnly = readOnly; self.sideEffects = sideEffects
    }

    public var json: JSONValue {
        .object([
            "key": .string(key), "summary": .string(summary), "kind": .string(kind.rawValue),
            "options": .array(options.map(JSONValue.string)), "default": defaultValue,
            "requiresRunningApp": .bool(requiresRunningApp), "readOnly": .bool(readOnly),
            "sideEffects": .array(sideEffects.map(JSONValue.string))
        ])
    }
}

public enum SettingError: Error, LocalizedError, Equatable {
    case unknownKey(String), readOnly(String), invalidValue(key: String, message: String), needsRunningApp(String)

    public var errorDescription: String? {
        switch self {
        case .unknownKey(let key): "Unknown setting \"\(key)\"."
        case .readOnly(let key): "\"\(key)\" is read-only."
        case .invalidValue(let key, let message): "Invalid value for \(key): \(message)"
        case .needsRunningApp(let key): "\"\(key)\" is only available while Geraldine is running."
        }
    }
}

public enum SettingsCatalog {
    public static let suiteName = "com.vincent.geraldine"

    private static let keepAwakeEffects = ["Updates the live Keep Awake session or the next one."]
    private static let powerToolEffects = ["Reloads the active Power Tools event hooks immediately."]
    private static let calendarEffects = ["Refreshes the calendar and world clocks immediately."]

    private static func def(
        _ key: String, _ summary: String, _ kind: SettingKind, _ defaultValue: JSONValue,
        options: [String] = [], storage: [String: JSONValue]? = nil,
        app: Bool = false, readOnly: Bool = false, effects: [String] = []
    ) -> SettingDefinition {
        SettingDefinition(key: key, summary: summary, kind: kind, options: options, optionStorage: storage,
                          defaultValue: defaultValue, requiresRunningApp: app, readOnly: readOnly, sideEffects: effects)
    }

    private static func flag(_ key: String, _ summary: String, _ value: Bool, _ effects: [String], app: Bool = false) -> SettingDefinition {
        def(key, summary, .bool, .bool(value), app: app, effects: effects)
    }

    private static func choice(
        _ key: String, _ summary: String, _ options: [String], _ value: String, _ effects: [String],
        storage: [String: JSONValue]? = nil, app: Bool = false
    ) -> SettingDefinition {
        def(key, summary, .enumeration, .string(value), options: options, storage: storage, app: app, effects: effects)
    }

    public static let definitions: [SettingDefinition] = [
        // Keep Awake
        choice("keepAwake.defaultDuration", "Default Keep Awake duration. Active sessions keep their current duration.",
               ["tenMinutes", "thirtyMinutes", "oneHour", "twoHours", "fourHours", "eightHours", "twelveHours", "indefinitely"],
               "oneHour", keepAwakeEffects),
        flag("keepAwake.allowDisplaySleep", "Allow the display to sleep while Keep Awake prevents system idle sleep.", false,
             ["Re-creates the Keep Awake power assertions."]),
        flag("keepAwake.deactivateOnBattery", "Turn Keep Awake off when the Mac switches to battery power.", false,
             ["May end an active Keep Awake session immediately."]),
        flag("keepAwake.pauseWhenScreenLocked", "Release power assertions while the login session is locked.", false,
             ["May pause or resume the active Keep Awake session."]),
        flag("keepAwake.simulateIdleActivity", "Stay Active: pulse synthetic input while Keep Awake is running.", false,
             ["Starts or stops the Stay Active simulator."]),
        def("keepAwake.idleActivityDelayMinutes", "Minutes of user idle time before Stay Active pulses.", .int, .int(2),
            options: ["1", "2", "5"], effects: ["Restarts the Stay Active timer with the new delay."]),

        // App behavior
        def("systemAppearance", "The Mac's own appearance: light, dark, or auto. Null if this macOS does not allow it.",
            .enumeration, .null, options: ["light", "dark", "auto"], app: true,
            effects: ["Changes the appearance of every app on the Mac immediately."]),
        choice("appShape", "Where Geraldine appears: menu bar, Dock, or both.", ["menuBarAndWindow", "menuBarOnly", "windowOnly"],
               "menuBarAndWindow", ["Changes the activation policy and may show or hide the main window."]),
        choice("networkRateUnit", "Unit used for live network rates.", ["bytesPerSecond", "bitsPerSecond"], "bytesPerSecond",
               ["Updates the dashboard, popover, and menu bar immediately."]),
        flag("launchAtLogin", "Whether Geraldine registers itself to open at login.", false,
             ["Registers or unregisters the main app with ServiceManagement."], app: true),
        choice("menuBar.metric", "Metric shown live in the menu-bar status item.",
               ["temperature", "cpu", "gpu", "memory", "storage", "battery", "network"], "temperature",
               ["Shows the widget and moves it to the front of the layout."], app: true),
        def("geraldine.widgetLayout.v3", "Full widget layout as a JSON array of {kind,size,isShown}.", .json, .null,
            app: true, effects: ["Replaces the popover layout and may change the menu-bar metric."]),
        def("geraldine.aiUsage.connected", "Identities currently feeding coding-usage tiles. Derived from the layout.",
            .json, .array([]), app: true, readOnly: true),

        // Power Tools
        flag("powerTools.dock.actionsEnabled", "Enable custom Dock click actions.", false, powerToolEffects),
        flag("powerTools.dock.windowPreviewsEnabled", "Show window previews when hovering Dock apps.", false, powerToolEffects),
        choice("powerTools.dock.activeClickBehavior", "Action for clicking the active app's Dock icon.",
               ["system", "hideApp", "minimizeWindows", "cycleWindows"], "system", powerToolEffects),
        choice("powerTools.dock.middleClickBehavior", "Action for middle-clicking a Dock icon.",
               ["system", "hideApp", "minimizeWindows", "newWindow", "quitApp"], "system", powerToolEffects),
        flag("powerTools.dock.shiftClickNewWindow", "Open a new window when shift-clicking a Dock icon.", false, powerToolEffects),
        flag("powerTools.window.unminimizeOnActivation", "Unminimize an app's windows when it becomes active.", false, powerToolEffects),
        flag("powerTools.window.greenButtonFillsWindow", "Make the green button fill the screen instead of entering full screen.", false, powerToolEffects),
        flag("powerTools.window.yellowButtonHidesApp", "Make the yellow button hide the whole app.", false, powerToolEffects),
        flag("powerTools.window.missionControlTwoFingerClose", "Close Mission Control with a two-finger gesture.", true, powerToolEffects),
        flag("powerTools.keyboard.commandQDoubleTap", "Require a double press of Command-Q to quit apps.", false, powerToolEffects),
        flag("powerTools.keyboard.commandWDoubleTap", "Require a double press of Command-W to close windows.", false, powerToolEffects),
        flag("powerTools.finder.returnOpens", "Open the selected Finder item with Return.", false, powerToolEffects),
        flag("powerTools.finder.cutPaste", "Enable cut and paste for Finder files.", false, powerToolEffects),
        flag("powerTools.finder.optionNNewFile", "Create a new file in Finder with Option-N.", false, powerToolEffects),
        flag("powerTools.finder.backspaceMovesToTrash", "Move the selected Finder item to the Trash with Backspace.", false, powerToolEffects),

        // Calendar and clocks
        flag("calendar.showCalendar", "Show the month grid in the popover.", true, calendarEffects),
        choice("calendar.firstWeekday", "First day of the calendar week.", ["system", "sunday", "monday", "saturday"], "system",
               calendarEffects, storage: ["system": .int(0), "sunday": .int(1), "monday": .int(2), "saturday": .int(7)]),
        flag("calendar.showWeekNumbers", "Show ISO week numbers in the month grid.", false, calendarEffects),
        flag("calendar.highlightWeekends", "Tint Saturday and Sunday.", true, calendarEffects),
        choice("calendar.clockStyle", "Clock format for the popover and world clocks.", ["system", "twelveHour", "twentyFourHour"],
               "system", calendarEffects),
        flag("calendar.showSeconds", "Show seconds in the live clock.", false, calendarEffects),
        choice("calendar.dateStyle", "Date format above the month grid.", ["full", "long", "medium", "custom"], "full", calendarEffects),
        def("calendar.customDateFormat", "DateFormatter pattern used when dateStyle is custom.",
            .string, .string("EEEE, MMM d"), effects: calendarEffects),
        flag("calendar.showWorldClocks", "Show configured world clocks below the calendar.", true, calendarEffects),
        flag("calendar.showDayNightIcons", "Show day and night icons beside world clocks.", true, calendarEffects),
        flag("calendar.showTimeTravel", "Show the time-travel controls in the calendar.", true, calendarEffects),
        def("calendar.worldClocks.v1", "World clocks as a JSON array of {timeZoneID,label}.",
            .json, .array([]), effects: calendarEffects)
    ]

    public static let definitionsJSON: JSONValue = .array(definitions.map(\.json))
    private static let byKey = Dictionary(uniqueKeysWithValues: definitions.map { ($0.key, $0) })

    public static func definition(for key: String) -> SettingDefinition? { byKey[key] }

    public static func parse(_ raw: String, for definition: SettingDefinition) throws -> JSONValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch definition.kind {
        case .bool:
            switch trimmed.lowercased() {
            case "true", "yes", "on", "1": return .bool(true)
            case "false", "no", "off", "0": return .bool(false)
            default: throw SettingError.invalidValue(key: definition.key, message: "expected true or false")
            }
        case .int: return try validate(Int(trimmed).map(JSONValue.int) ?? .string(trimmed), for: definition)
        case .enumeration, .string: return try validate(.string(trimmed), for: definition)
        case .json:
            guard let value = try? ControlCoding.decoder.decode(JSONValue.self, from: Data(trimmed.utf8)) else {
                throw SettingError.invalidValue(key: definition.key, message: "expected valid JSON")
            }
            return value
        }
    }

    public static func validate(_ value: JSONValue, for definition: SettingDefinition) throws -> JSONValue {
        func invalid(_ message: String) -> SettingError { .invalidValue(key: definition.key, message: message) }
        let choices = "expected one of \(definition.options.joined(separator: ", "))"
        switch definition.kind {
        case .bool:
            guard value.boolValue != nil else { throw invalid("expected true or false") }
            return value
        case .int:
            guard let number = value.intValue else { throw invalid("expected an integer") }
            guard definition.options.isEmpty || definition.options.contains(String(number)) else { throw invalid(choices) }
            return .int(number)
        case .enumeration:
            guard let option = value.stringValue,
                  let canonical = definition.options.first(where: { $0.caseInsensitiveCompare(option) == .orderedSame }) else {
                throw invalid(choices)
            }
            return .string(canonical)
        case .string:
            guard value.stringValue != nil else { throw invalid("expected a string") }
            return value
        case .json: return value
        }
    }

    public static func storedValue(_ value: JSONValue, for definition: SettingDefinition) -> JSONValue {
        value.stringValue.flatMap { definition.optionStorage?[$0] } ?? value
    }

    public static func exposedValue(_ stored: JSONValue, for definition: SettingDefinition) -> JSONValue {
        definition.optionStorage?.first { $0.value == stored }.map { .string($0.key) } ?? stored
    }
}
