import Foundation

/// Reads the app's preference domain without the app running. This is the
/// read-only fallback for `settings list` and `settings get`; it never writes
/// and never fabricates a virtual value such as `launchAtLogin`.
public struct SettingsReader {
    public let defaults: UserDefaults
    public let appRunning: Bool

    public init(suiteName: String = SettingsCatalog.suiteName, appRunning: Bool = false) {
        self.init(defaults: UserDefaults(suiteName: suiteName) ?? .standard, appRunning: appRunning)
    }

    public init(defaults: UserDefaults, appRunning: Bool = false) {
        self.defaults = defaults
        self.appRunning = appRunning
    }

    public func snapshot() -> [String: JSONValue] {
        SettingsCatalog.definitions.reduce(into: [:]) { values, definition in
            values[definition.key] = value(for: definition)
        }
    }

    public func value(for definition: SettingDefinition) -> JSONValue? {
        guard !definition.requiresRunningApp else { return nil }
        guard let raw = defaults.object(forKey: definition.key) else { return definition.defaultValue }
        switch definition.kind {
        case .bool:
            return (raw as? Bool).map(JSONValue.bool) ?? definition.defaultValue
        case .int:
            return (raw as? Int).map(JSONValue.int) ?? definition.defaultValue
        case .string:
            return (raw as? String).map(JSONValue.string)
                ?? (raw as? Int).map { SettingsCatalog.exposedValue(.int($0), for: definition) } ?? definition.defaultValue
        case .enumeration:
            let stored = (raw as? String).map(JSONValue.string) ?? (raw as? Int).map(JSONValue.int)
            return stored.map { SettingsCatalog.exposedValue($0, for: definition) } ?? definition.defaultValue
        case .json:
            if let data = raw as? Data, let object = try? JSONSerialization.jsonObject(with: data),
               JSONSerialization.isValidJSONObject(object) {
                return JSONValue.from(object)
            }
            if let value = raw as? JSONValue { return value }
            if let array = raw as? [Any] { return .array(array.map(JSONValue.from)) }
            return definition.defaultValue
        }
    }
}
