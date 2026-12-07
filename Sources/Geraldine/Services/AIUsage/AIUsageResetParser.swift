import CoreFoundation
import Foundation

/// Parses reset text printed by agent CLIs (`Sep 16 at 9pm (Asia/Manila)`,
/// `9pm (Asia/Manila)`, `September 24, 01:27`, `Oct 6`, `in 106h4m42s`, or ISO 8601).
enum AIUsageResetParser {
    struct Reset: Equatable {
        var date: Date
        var dateOnly: Bool
    }

    private static let trimSet = CharacterSet(charactersIn: " \t·•:│|").union(.whitespacesAndNewlines)
    private static let months = [
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december"
    ]
    private static let unitPattern = #"(\d+(?:\.\d+)?)\s*(days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)(?![a-z])"#
    private static let bulletRegex = try! NSRegularExpression(pattern: #"^[-–—]\s+"#)
    private static let resetsPrefixRegex = try! NSRegularExpression(pattern: #"^resets?\b[:\s]*"#, options: [.caseInsensitive])
    private static let durationUnitRegex = try! NSRegularExpression(pattern: unitPattern)
    private static let durationFullRegex = try! NSRegularExpression(pattern: #"^(?:\s*"# + unitPattern + #"[\s,]*(?:and\s+)?)+$"#)
    private static let trailingZoneRegex = try! NSRegularExpression(pattern: #"\(([^)]+)\)\s*$"#)
    private static let calendarDateRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:(?:mon(?:day)?|tue(?:sday)?|wed(?:nesday)?|thu(?:rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?),?\s+)?([a-z]{3,9})\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:,?\s+(\d{4,}))?)?\s*(?:,|at)?\s*(?:(\d{1,2})(?::(\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)?)?$"#,
        options: [.caseInsensitive]
    )
    private static let timestampRegex = try! NSRegularExpression(
        pattern: #"^(\d{4,})-(\d{2})-(\d{2})[Tt](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?([Zz]|[+-]\d{2}:?\d{2})\z"#
    )
    private static let phraseRegex = try! NSRegularExpression(
        pattern: #"\bresets?\b:?\s*([^\n│|]+)"#,
        options: [.caseInsensitive]
    )

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static func firstMatch(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func stripPrefix(_ regex: NSRegularExpression, from text: inout String) {
        if let match = firstMatch(regex, in: text), let range = Range(match.range, in: text) {
            text.removeSubrange(range)
        }
    }

    static func parse(_ raw: String, now: Date, timeZone: TimeZone = .autoupdatingCurrent) -> Reset? {
        guard isRepresentable(now) else { return nil }
        let text = normalizedText(raw)
        guard !text.isEmpty else { return nil }
        if let date = AIUsageJSON.date(text), text.contains("-") || text.contains("T") {
            return Reset(date: date, dateOnly: false)
        }
        if let seconds = duration(text) {
            return adding(seconds, to: now).map { Reset(date: $0, dateOnly: false) }
        }
        return calendarDate(text, now: now, fallbackZone: timeZone)
    }

    private static func normalizedText(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: trimSet)
        stripPrefix(bulletRegex, from: &text)
        stripPrefix(resetsPrefixRegex, from: &text)
        return text.trimmingCharacters(in: trimSet)
    }

    /// `in 106h4m42s`, `4d 10h`, `2 hours 5 minutes`. The whole string must be duration units.
    static func duration(_ text: String) -> TimeInterval? {
        var rest = text.lowercased().trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("in ") { rest.removeFirst(3) }
        guard !rest.isEmpty, firstMatch(durationFullRegex, in: rest) != nil else { return nil }
        var total: TimeInterval = 0
        for match in durationUnitRegex.matches(in: rest, range: NSRange(rest.startIndex..., in: rest)) {
            guard let valueRange = Range(match.range(at: 1), in: rest),
                  let unitRange = Range(match.range(at: 2), in: rest),
                  let value = Double(rest[valueRange]), value.isFinite else { return nil }
            switch rest[unitRange].first {
            case "d": total += value * 86_400
            case "h": total += value * 3_600
            case "m": total += value * 60
            default:  total += value
            }
        }
        return total.isFinite && total > 0 ? total : nil
    }

    private static func calendarDate(_ text: String, now: Date, fallbackZone: TimeZone) -> Reset? {
        guard isRepresentable(now) else { return nil }
        var body = text
        var zone = fallbackZone
        if let match = firstMatch(trailingZoneRegex, in: body),
           let full = Range(match.range, in: body),
           let inner = Range(match.range(at: 1), in: body) {
            let name = body[inner].trimmingCharacters(in: .whitespaces)
            guard let named = TimeZone(identifier: name) ?? TimeZone(abbreviation: name) else { return nil }
            zone = named
            body.removeSubrange(full)
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = firstMatch(calendarDateRegex, in: body) else { return nil }
        func group(_ index: Int) -> String? { Range(match.range(at: index), in: body).map { String(body[$0]) } }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let monthText = group(1)
        let month = monthText.flatMap(monthNumber)
        if monthText != nil, month == nil { return nil }
        let day = group(2).flatMap(Int.init)
        let yearText = group(3)
        let year = yearText.flatMap(Int.init)
        if yearText != nil, year.map({ $0 > 0 && $0 != NSDateComponentUndefined }) != true { return nil }
        var hour = group(4).flatMap(Int.init)
        let minute = group(5).flatMap(Int.init) ?? 0
        if let meridiem = group(6)?.lowercased().replacingOccurrences(of: ".", with: ""), let raw = hour {
            guard (1...12).contains(raw) else { return nil }
            hour = (raw % 12) + (meridiem == "pm" ? 12 : 0)
        }
        guard month != nil || hour != nil,
              hour.map({ (0...23).contains($0) }) ?? true, (0...59).contains(minute) else { return nil }

        var components = DateComponents(hour: hour ?? 0, minute: hour == nil ? 0 : minute)
        if let month, let day {
            let thisYear = year ?? calendar.component(.year, from: now)
            components.year = thisYear; components.month = month; components.day = day
            guard var date = exactDate(components, calendar: calendar) else { return nil }
            // Roll forward only across a year boundary ("Jan 3" read on Dec 30).
            if year == nil, date.timeIntervalSince(now) < -183 * 86_400 {
                let (nextYear, overflow) = thisYear.addingReportingOverflow(1)
                guard !overflow else { return nil }
                components.year = nextYear
                guard let next = exactDate(components, calendar: calendar) else { return nil }
                date = next
            }
            return Reset(date: date, dateOnly: hour == nil)
        }
        let today = calendar.dateComponents([.year, .month, .day], from: now)
        components.year = today.year; components.month = today.month; components.day = today.day
        guard var date = exactDate(components, calendar: calendar) else { return nil }
        if date <= now {
            // Advance calendar day, then revalidate wall time so DST gaps are rejected.
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
                  isRepresentable(tomorrow) else { return nil }
            let next = calendar.dateComponents([.year, .month, .day], from: tomorrow)
            components.year = next.year; components.month = next.month; components.day = next.day
            guard let nextDate = exactDate(components, calendar: calendar) else { return nil }
            date = nextDate
        }
        return Reset(date: date, dateOnly: false)
    }

    private static func monthNumber(_ name: String) -> Int? {
        let key = name.lowercased()
        return months.firstIndex { key == $0 || key == $0.prefix(3) || ($0 == "september" && key == "sept") }
            .map { $0 + 1 }
    }

    /// Validates against Foundation's calendar representation to catch ICU clamping.
    static func isRepresentable(_ date: Date) -> Bool {
        let seconds = date.timeIntervalSinceReferenceDate
        guard seconds.isFinite, Int(exactly: seconds.rounded(.towardZero)) != nil else { return false }
        let components = utcCalendar.dateComponents([.era, .year, .month, .day, .hour, .minute, .second], from: date)
        guard let roundTrip = utcCalendar.date(from: components) else { return false }
        let remainder = date.timeIntervalSince(roundTrip)
        return remainder >= 0 && remainder < 1
    }

    private static func exactDate(_ components: DateComponents, calendar: Calendar) -> Date? {
        guard let date = calendar.date(from: components), isRepresentable(date) else { return nil }
        let units: [Calendar.Component] = [.year, .month, .day, .hour, .minute, .second]
        let actual = calendar.dateComponents(Set(units), from: date)
        return units.allSatisfy { unit in
            components.value(for: unit).map { $0 == actual.value(for: unit) } ?? true
        } ? date : nil
    }

    private static func resetNumber(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        guard let number = AIUsageJSON.number(value), number.isFinite else { return nil }
        return number
    }

    private static func adding(_ seconds: TimeInterval, to now: Date) -> Date? {
        guard seconds.isFinite, seconds > 0, isRepresentable(now) else { return nil }
        let date = now.addingTimeInterval(seconds)
        return (date > now && isRepresentable(date)) ? date : nil
    }

    /// Epoch seconds/milliseconds or a complete ISO timestamp with an explicit offset.
    static func timestamp(_ value: Any?) -> Date? {
        if let number = resetNumber(value) {
            let seconds = number > 10_000_000_000 ? number / 1000 : number
            let date = Date(timeIntervalSince1970: seconds)
            return isRepresentable(date) ? date : nil
        }
        guard let text = AIUsageJSON.string(value) else { return nil }
        if let fast = ASCIIDateParser.iso8601(text) {
            return isRepresentable(fast) ? fast : nil
        }
        guard let match = firstMatch(timestampRegex, in: text) else { return nil }
        func group(_ index: Int) -> String? { Range(match.range(at: index), in: text).map { String(text[$0]) } }
        guard let year = group(1).flatMap(Int.init), year > 0, year != NSDateComponentUndefined,
              let month = group(2).flatMap(Int.init), (1...12).contains(month),
              let day = group(3).flatMap(Int.init), (1...31).contains(day),
              let hour = group(4).flatMap(Int.init), (0...23).contains(hour),
              let minute = group(5).flatMap(Int.init), (0...59).contains(minute),
              let second = group(6).flatMap(Int.init), (0...59).contains(second),
              let zone = group(8) else { return nil }
        var offset = 0
        if zone.lowercased() != "z" {
            let digits = zone.dropFirst().replacingOccurrences(of: ":", with: "")
            guard let hours = Int(digits.prefix(2)), hours < 24,
                  let minutes = Int(digits.suffix(2)), minutes < 60 else { return nil }
            offset = (hours * 3600 + minutes * 60) * (zone.first == "-" ? -1 : 1)
        }
        guard let timeZone = TimeZone(secondsFromGMT: offset) else { return nil }
        var calendar = utcCalendar
        calendar.timeZone = timeZone
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let whole = exactDate(components, calendar: calendar) else { return nil }
        let date = whole.addingTimeInterval(group(7).flatMap { Double("0." + $0) } ?? 0)
        return isRepresentable(date) ? date : nil
    }

    static func countdown(_ value: Any?, now: Date) -> Date? {
        if let seconds = resetNumber(value) { return adding(seconds, to: now) }
        guard var text = AIUsageJSON.string(value) else { return nil }
        stripPrefix(resetsPrefixRegex, from: &text)
        return duration(text).flatMap { adding($0, to: now) }
    }

    /// First `Resets …` phrase on one line of terminal text.
    static func phrase(in text: String) -> String? {
        guard let match = firstMatch(phraseRegex, in: text),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let phrase = text[range].trimmingCharacters(in: .whitespaces)
        return phrase.isEmpty ? nil : phrase
    }

    static func parsePhrase(in text: String, now: Date) -> Reset? {
        phrase(in: text).flatMap { parse($0, now: now) }
    }

    static func reset(in object: [String: Any], now: Date) -> Reset? {
        for key in object.keys.sorted() {
            let value = object[key]
            switch key.lowercased() {
            case "reset_after_seconds", "reset_in_seconds", "reset_seconds", "reset_in",
                 "resetafterseconds", "resetinseconds", "resetin":
                if let date = countdown(value, now: now) { return Reset(date: date, dateOnly: false) }
            case "reset_at", "resets_at", "reset_time", "resettime", "resetsat", "resetdate", "reset_date":
                if let date = timestamp(value) { return Reset(date: date, dateOnly: false) }
                if let text = AIUsageJSON.string(value),
                   let reset = calendarDate(normalizedText(text), now: now, fallbackZone: .autoupdatingCurrent) {
                    return reset
                }
            case "reset", "resets":
                if let text = AIUsageJSON.string(value), let reset = parse(text, now: now) { return reset }
            default: break
            }
        }
        return nil
    }
}
