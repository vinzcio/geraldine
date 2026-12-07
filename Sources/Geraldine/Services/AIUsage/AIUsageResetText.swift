import Foundation

/// Reset copy shared by tiles, Settings, tooltips, and VoiceOver.
enum AIUsageResetText {
    enum CaptionStyle {
        case standalone, clause, inline, countdown
        case summary(subject: String)

        fileprivate func text(_ short: String) -> String {
            switch self {
            case .standalone:           return "Resets " + short
            case .summary(let subject): return "\(subject) resets \(short)"
            case .clause:               return "resets " + short
            case .inline:               return "· resets " + short
            case .countdown:            return short
            }
        }
    }

    enum DetailStyle { case relativeAndAbsolute, absolute }

    /// "in 38m", "in 4h 12m", "in 4d 10h", or "Oct 13" beyond a week; nil once passed.
    static func short(_ date: Date, dateOnly: Bool = false, now: Date = Date(),
                      calendar: Calendar = .autoupdatingCurrent) -> String? {
        guard AIUsageResetParser.isRepresentable(date), AIUsageResetParser.isRepresentable(now) else { return nil }
        if dateOnly {
            guard calendar.startOfDay(for: date) >= calendar.startOfDay(for: now) else { return nil }
            if calendar.isDate(date, inSameDayAs: now) { return "today" }
            if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
               calendar.isDate(date, inSameDayAs: tomorrow) { return "tomorrow" }
            return day(date, now: now, calendar: calendar)
        }
        let interval = date.timeIntervalSince(now)
        guard interval > 0 else { return nil }
        let roundedMinutes = (interval / 60).rounded(.up)
        if roundedMinutes >= 7 * 1440 { return day(date, now: now, calendar: calendar) }
        guard let minutes = Int(exactly: roundedMinutes) else { return nil }
        let days = minutes / 1440, hours = (minutes % 1440) / 60, mins = minutes % 60
        if days > 0 { return hours > 0 ? "in \(days)d \(hours)h" : "in \(days)d" }
        if hours > 0 { return mins > 0 ? "in \(hours)h \(mins)m" : "in \(hours)h" }
        return "in \(mins)m"
    }

    static func absolute(_ date: Date, dateOnly: Bool = false, now: Date = Date(),
                         calendar: Calendar = .autoupdatingCurrent) -> String {
        guard AIUsageResetParser.isRepresentable(date), AIUsageResetParser.isRepresentable(now) else { return "" }
        return dateOnly
            ? day(date, now: now, calendar: calendar)
            : date.formatted(dayStyle(date, now: now, calendar: calendar).hour().minute())
    }

    static func caption(_ window: AIUsageWindow, style: CaptionStyle = .standalone,
                        now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> String? {
        window.resetsAt
            .flatMap { short($0, dateOnly: window.resetIsDateOnly, now: now, calendar: calendar) }
            .map(style.text)
    }

    static func detail(_ window: AIUsageWindow, style: DetailStyle = .relativeAndAbsolute,
                       now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> String? {
        guard let date = window.resetsAt,
              let short = short(date, dateOnly: window.resetIsDateOnly, now: now, calendar: calendar) else { return nil }
        let abs = absolute(date, dateOnly: window.resetIsDateOnly, now: now, calendar: calendar)
        if style == .relativeAndAbsolute, short.hasPrefix("in ") { return "resets \(short) (\(abs))" }
        return "resets \(abs)"
    }

    private static func day(_ date: Date, now: Date, calendar: Calendar) -> String {
        date.formatted(dayStyle(date, now: now, calendar: calendar))
    }

    private static func dayStyle(_ date: Date, now: Date, calendar: Calendar) -> Date.FormatStyle {
        var style = Date.FormatStyle(date: .omitted, time: .omitted,
                                     locale: calendar.locale ?? .autoupdatingCurrent,
                                     calendar: calendar, timeZone: calendar.timeZone)
            .month(.abbreviated).day()
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        return style
    }
}
