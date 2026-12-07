import Foundation

public enum SettingKind: String, Codable, Sendable {
    case bool
    case int
    case enumeration
    case string
    case json
}

public struct SettingDefinition: Codable, Equatable, Sendable {
    public var key: String
    public var summary: String
    public var kind: SettingKind
    public var options: [String]
    /// Optional mapping from an agent-facing option name to the value the app
    /// actually persists. Calendar weekdays use this to keep their legacy Int.
    public var optionStorage: [String: JSONValue]?
    public var defaultValue: JSONValue
    public var requiresRunningApp: Bool
    public var readOnly: Bool
    public var sideEffects: [String]

    public init(
        key: String,
        summary: String,
        kind: SettingKind,
        options: [String] = [],
        optionStorage: [String: JSONValue]? = nil,
        defaultValue: JSONValue,
        requiresRunningApp: Bool = false,
        readOnly: Bool = false,
        sideEffects: [String] = []
    ) {
        self.key = key
        self.summary = summary
        self.kind = kind
        self.options = options
        self.optionStorage = optionStorage
        self.defaultValue = defaultValue
        self.requiresRunningApp = requiresRunningApp
        self.readOnly = readOnly
        self.sideEffects = sideEffects
    }

    /// The agent-facing description shared by `settings list` and its catalog.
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
    case unknownKey(String)
    case readOnly(String)
    case invalidValue(key: String, message: String)
    case needsRunningApp(String)

    public var errorDescription: String? {
        switch self {
        case .unknownKey(let key): return "Unknown setting \"\(key)\"."
        case .readOnly(let key): return "\"\(key)\" is read-only."
        case .invalidValue(let key, let message): return "Invalid value for \(key): \(message)"
        case .needsRunningApp(let key): return "\"\(key)\" is only available while Geraldine is running."
        }
    }
}

public enum SettingsCatalog {
    public static let suiteName = "com.vincent.geraldine"

    private static let keepAwakeEffects = ["Updates the live Keep Awake session or the next one."]
    private static let powerToolEffects = ["Reloads the active Power Tools event hooks immediately."]
    private static let calendarEffects = ["Refreshes the calendar and world clocks immediately."]

    private static func flag(_ key: String, _ summary: String, _ value: Bool, _ effects: [String]) -> SettingDefinition {
        SettingDefinition(key: key, summary: summary, kind: .bool, defaultValue: .bool(value), sideEffects: effects)
    }

    private static func choice(
        _ key: String, _ summary: String, _ options: [String], _ value: String, _ effects: [String],
        storage: [String: JSONValue]? = nil, app: Bool = false
    ) -> SettingDefinition {
        SettingDefinition(key: key, summary: summary, kind: .enumeration, options: options, optionStorage: storage,
                          defaultValue: .string(value), requiresRunningApp: app, sideEffects: effects)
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
        SettingDefinition(key: "keepAwake.idleActivityDelayMinutes", summary: "Minutes of user idle time before Stay Active pulses.",
                          kind: .int, options: ["1", "2", "5"], defaultValue: .int(2),
                          sideEffects: ["Restarts the Stay Active timer with the new delay."]),

        // App behavior
        choice("appShape", "Where Geraldine appears: menu bar, Dock, or both.", ["menuBarAndWindow", "menuBarOnly", "windowOnly"],
               "menuBarAndWindow", ["Changes the activation policy and may show or hide the main window."]),
        choice("networkRateUnit", "Unit used for live network rates.", ["bytesPerSecond", "bitsPerSecond"], "bytesPerSecond",
               ["Updates the dashboard, popover, and menu bar immediately."]),
        SettingDefinition(key: "launchAtLogin", summary: "Whether Geraldine registers itself to open at login.", kind: .bool,
                          defaultValue: .bool(false), requiresRunningApp: true,
                          sideEffects: ["Registers or unregisters the main app with ServiceManagement."]),
        choice("menuBar.metric", "Metric shown live in the menu-bar status item.",
               ["temperature", "cpu", "gpu", "memory", "storage", "battery", "network"], "temperature",
               ["Shows the widget and moves it to the front of the layout."], app: true),
        SettingDefinition(key: "geraldine.widgetLayout.v3", summary: "Full widget layout as a JSON array of {kind,size,isShown}.",
                          kind: .json, defaultValue: .null, requiresRunningApp: true,
                          sideEffects: ["Replaces the popover layout and may change the menu-bar metric."]),
        SettingDefinition(key: "geraldine.aiUsage.connected", summary: "Identities currently feeding coding-usage tiles. Derived from the layout.",
                          kind: .json, defaultValue: .array([]), requiresRunningApp: true, readOnly: true),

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
        SettingDefinition(key: "calendar.customDateFormat", summary: "DateFormatter pattern used when dateStyle is custom.",
                          kind: .string, defaultValue: .string("EEEE, MMM d"), sideEffects: calendarEffects),
        flag("calendar.showWorldClocks", "Show configured world clocks below the calendar.", true, calendarEffects),
        flag("calendar.showDayNightIcons", "Show day and night icons beside world clocks.", true, calendarEffects),
        flag("calendar.showTimeTravel", "Show the time-travel controls in the calendar.", true, calendarEffects),
        SettingDefinition(key: "calendar.worldClocks.v1", summary: "World clocks as a JSON array of {timeZoneID,label}.",
                          kind: .json, defaultValue: .array([]), sideEffects: calendarEffects)
    ]

    private static let byKey = Dictionary(uniqueKeysWithValues: definitions.map { ($0.key, $0) })

    public static func definition(for key: String) -> SettingDefinition? {
        byKey[key]
    }

    /// Text from the command line becomes a typed candidate, then takes the one
    /// validation path that socket values take too.
    public static func parse(_ raw: String, for definition: SettingDefinition) throws -> JSONValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch definition.kind {
        case .bool:
            switch trimmed.lowercased() {
            case "true", "yes", "on", "1": return .bool(true)
            case "false", "no", "off", "0": return .bool(false)
            default: throw SettingError.invalidValue(key: definition.key, message: "expected true or false")
            }
        case .int:
            return try validate(Int(trimmed).map(JSONValue.int) ?? .string(trimmed), for: definition)
        case .enumeration, .string:
            return try validate(.string(trimmed), for: definition)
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
        case .json:
            return value
        }
    }

    /// The value written to `UserDefaults` for a validated agent-facing value.
    public static func storedValue(_ value: JSONValue, for definition: SettingDefinition) -> JSONValue {
        value.stringValue.flatMap { definition.optionStorage?[$0] } ?? value
    }

    /// Turn a persisted value back into the agent-facing form.
    public static func exposedValue(_ stored: JSONValue, for definition: SettingDefinition) -> JSONValue {
        definition.optionStorage?.first { $0.value == stored }.map { .string($0.key) } ?? stored
    }
}
