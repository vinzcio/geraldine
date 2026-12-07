import SwiftUI
import Foundation

// MARK: - World clock

/// A clock for one time zone, shown in the calendar popover.
struct WorldClock: Codable, Identifiable, Equatable {
    var id: UUID
    var timeZoneID: String
    var label: String

    init(id: UUID = UUID(), timeZoneID: String, label: String = "") {
        self.id = id
        self.timeZoneID = timeZoneID
        self.label = label
    }

    var timeZone: TimeZone? { TimeZone(identifier: timeZoneID) }

    /// The user's label if set, otherwise the city pulled from the identifier.
    var name: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.cityName(for: timeZoneID) : trimmed
    }

    /// "America/New_York" → "New York", "Europe/London" → "London".
    static func cityName(for id: String) -> String {
        (id.split(separator: "/").last.map(String.init) ?? id).replacingOccurrences(of: "_", with: " ")
    }

    /// "America/New_York" → "America".
    static func regionName(for id: String) -> String {
        let parts = id.split(separator: "/")
        return parts.count > 1 ? parts[0].replacingOccurrences(of: "_", with: " ") : ""
    }

    /// A GMT offset (in seconds) as a signed clock offset: "+9h", "+5:45", "−5h".
    static func gmtOffsetLabel(seconds: Int) -> String {
        let totalMinutes = abs(seconds) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        let sign = seconds >= 0 ? "+" : "−"
        return minutes == 0 ? "\(sign)\(hours)h" : "\(sign)\(hours):\(String(format: "%02d", minutes))"
    }
}

// MARK: - Format choices

enum ClockStyle: String, Codable, CaseIterable, Identifiable {
    case system, twelveHour, twentyFourHour

    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: "System"
        case .twelveHour: "12-Hour"
        case .twentyFourHour: "24-Hour"
        }
    }
}

enum DateStyle: String, Codable, CaseIterable, Identifiable {
    case full, long, medium, custom

    var id: String { rawValue }
    var label: String {
        switch self {
        case .full: "Full"
        case .long: "Long"
        case .medium: "Medium"
        case .custom: "Custom"
        }
    }

    /// Localized template for the built-in styles; nil for `.custom`.
    var template: String? {
        switch self {
        case .full: "EEEEMMMMdyyyy"
        case .long: "MMMMdyyyy"
        case .medium: "EEEMMMd"
        case .custom: nil
        }
    }
}

enum FirstWeekday: Int, Codable, CaseIterable, Identifiable {
    case system = 0, sunday = 1, monday = 2, saturday = 7

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .system: "System"
        case .sunday: "Sunday"
        case .monday: "Monday"
        case .saturday: "Saturday"
        }
    }

    /// The 1…7 Calendar weekday for this choice (Sunday = 1).
    func resolved(using calendar: Calendar) -> Int {
        self == .system ? calendar.firstWeekday : rawValue
    }
}

// MARK: - Store

/// Settings driving the calendar block in the menu-bar popover, edited live from the Calendar page.
@MainActor
final class CalendarSettingsStore: ObservableObject {
    private enum Key {
        static let showCalendar = "calendar.showCalendar"
        static let firstWeekday = "calendar.firstWeekday"
        static let showWeekNumbers = "calendar.showWeekNumbers"
        static let highlightWeekends = "calendar.highlightWeekends"
        static let clockStyle = "calendar.clockStyle"
        static let showSeconds = "calendar.showSeconds"
        static let dateStyle = "calendar.dateStyle"
        static let customDateFormat = "calendar.customDateFormat"
        static let showWorldClocks = "calendar.showWorldClocks"
        static let showDayNightIcons = "calendar.showDayNightIcons"
        static let showTimeTravel = "calendar.showTimeTravel"
        static let clocks = "calendar.worldClocks.v1"
    }

    private static let decoder = JSONDecoder()
    private static let encoder = JSONEncoder()

    @Published var showCalendar: Bool { didSet { defaults.set(showCalendar, forKey: Key.showCalendar) } }
    @Published var firstWeekday: FirstWeekday { didSet { defaults.set(firstWeekday.rawValue, forKey: Key.firstWeekday) } }
    @Published var showWeekNumbers: Bool { didSet { defaults.set(showWeekNumbers, forKey: Key.showWeekNumbers) } }
    @Published var highlightWeekends: Bool { didSet { defaults.set(highlightWeekends, forKey: Key.highlightWeekends) } }
    @Published var clockStyle: ClockStyle {
        didSet { defaults.set(clockStyle.rawValue, forKey: Key.clockStyle); cachedTimeFormatters.removeAll() }
    }
    @Published var showSeconds: Bool {
        didSet { defaults.set(showSeconds, forKey: Key.showSeconds); cachedTimeFormatters.removeAll() }
    }
    @Published var dateStyle: DateStyle {
        didSet { defaults.set(dateStyle.rawValue, forKey: Key.dateStyle); cachedDateFormatter = nil }
    }
    @Published var customDateFormat: String {
        didSet { defaults.set(customDateFormat, forKey: Key.customDateFormat); cachedDateFormatter = nil }
    }
    @Published var showWorldClocks: Bool { didSet { defaults.set(showWorldClocks, forKey: Key.showWorldClocks) } }
    @Published var showDayNightIcons: Bool { didSet { defaults.set(showDayNightIcons, forKey: Key.showDayNightIcons) } }
    @Published var showTimeTravel: Bool { didSet { defaults.set(showTimeTravel, forKey: Key.showTimeTravel) } }
    @Published var clocks: [WorldClock] { didSet { persistClocks() } }

    private let defaults: UserDefaults

    // Keyed by time-zone identifier so world-clock rows stop reconfiguring ICU calendars per tick.
    private var cachedTimeFormatters: [String: DateFormatter] = [:]
    private var cachedTimeLocaleID = ""
    private var cachedDateFormatter: DateFormatter?
    private var cachedDateLocaleID = ""

    var cachedTimeFormatterCount: Int { cachedTimeFormatters.count }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showCalendar = defaults.object(forKey: Key.showCalendar) as? Bool ?? true
        firstWeekday = FirstWeekday(rawValue: defaults.integer(forKey: Key.firstWeekday)) ?? .system
        showWeekNumbers = defaults.bool(forKey: Key.showWeekNumbers)
        highlightWeekends = defaults.object(forKey: Key.highlightWeekends) as? Bool ?? true
        clockStyle = ClockStyle(rawValue: defaults.string(forKey: Key.clockStyle) ?? "") ?? .system
        showSeconds = defaults.bool(forKey: Key.showSeconds)
        dateStyle = DateStyle(rawValue: defaults.string(forKey: Key.dateStyle) ?? "") ?? .full
        customDateFormat = defaults.string(forKey: Key.customDateFormat) ?? "EEEE, MMM d"
        showWorldClocks = defaults.object(forKey: Key.showWorldClocks) as? Bool ?? true
        showDayNightIcons = defaults.object(forKey: Key.showDayNightIcons) as? Bool ?? true
        showTimeTravel = defaults.object(forKey: Key.showTimeTravel) as? Bool ?? true
        clocks = defaults.data(forKey: Key.clocks)
            .flatMap { try? Self.decoder.decode([WorldClock].self, from: $0) } ?? []
    }

    var tickInterval: TimeInterval { showSeconds ? 1 : 60 }
    var hasVisibleClocks: Bool { showWorldClocks && !clocks.isEmpty }
    var appearsInPopover: Bool { showCalendar || hasVisibleClocks }

    // MARK: World-clock editing

    func addClock(timeZoneID: String) {
        guard !clocks.contains(where: { $0.timeZoneID == timeZoneID }) else { return }
        clocks.append(WorldClock(timeZoneID: timeZoneID))
    }

    func removeClocks(at offsets: IndexSet) { clocks.remove(atOffsets: offsets) }

    func setLabel(_ label: String, for clock: WorldClock) {
        guard let index = clocks.firstIndex(where: { $0.id == clock.id }) else { return }
        clocks[index].label = label
    }

    private func persistClocks() {
        guard let data = try? Self.encoder.encode(clocks) else { return }
        defaults.set(data, forKey: Key.clocks)
    }

    // MARK: Formatting

    func timeString(for date: Date, timeZone: TimeZone? = nil) -> String {
        timeFormatter(for: timeZone ?? .current).string(from: date)
    }

    func dateString(for date: Date) -> String {
        dateFormatter().string(from: date)
    }

    private func timeFormatter(for timeZone: TimeZone) -> DateFormatter {
        let localeID = Locale.current.identifier
        if cachedTimeLocaleID != localeID {
            cachedTimeFormatters.removeAll()
            cachedTimeLocaleID = localeID
        }
        if let cached = cachedTimeFormatters[timeZone.identifier] { return cached }

        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = timeZone
        switch clockStyle {
        case .system:
            let template = showSeconds ? "jmmss" : "jmm"
            formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: .current)
        case .twelveHour:
            formatter.dateFormat = showSeconds ? "h:mm:ss a" : "h:mm a"
        case .twentyFourHour:
            formatter.dateFormat = showSeconds ? "HH:mm:ss" : "HH:mm"
        }
        cachedTimeFormatters[timeZone.identifier] = formatter
        return formatter
    }

    private func dateFormatter() -> DateFormatter {
        let localeID = Locale.current.identifier
        if cachedDateLocaleID != localeID {
            cachedDateFormatter = nil
            cachedDateLocaleID = localeID
        }
        if let cachedDateFormatter { return cachedDateFormatter }

        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = .autoupdatingCurrent
        if let template = dateStyle.template {
            formatter.setLocalizedDateFormatFromTemplate(template)
        } else {
            let pattern = customDateFormat.trimmingCharacters(in: .whitespacesAndNewlines)
            formatter.dateFormat = pattern.isEmpty ? "EEEE, MMM d" : pattern
        }
        cachedDateFormatter = formatter
        return formatter
    }
}

// MARK: - Month layout

/// Six calendar weeks covering the month containing `anchor`, aligned to `calendar.firstWeekday`.
struct MonthModel {
    let monthStart: Date
    let weeks: [[Date]]
    let weekNumbers: [Int]

    static func make(anchor: Date, calendar: Calendar) -> MonthModel {
        let comps = calendar.dateComponents([.year, .month], from: anchor)
        let monthStart = calendar.date(from: comps) ?? calendar.startOfDay(for: anchor)
        let leading = (calendar.component(.weekday, from: monthStart) - calendar.firstWeekday + 7) % 7
        let gridStart = calendar.date(byAdding: .day, value: -leading, to: monthStart) ?? monthStart

        var weeks: [[Date]] = []
        var weekNumbers: [Int] = []
        weeks.reserveCapacity(6)
        weekNumbers.reserveCapacity(6)
        for week in 0..<6 {
            let days = (0..<7).map { day in
                calendar.date(byAdding: .day, value: week * 7 + day, to: gridStart) ?? gridStart
            }
            weeks.append(days)
            weekNumbers.append(calendar.component(.weekOfYear, from: days[0]))
        }
        return MonthModel(monthStart: monthStart, weeks: weeks, weekNumbers: weekNumbers)
    }
}
