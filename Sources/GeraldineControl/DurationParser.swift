import Foundation

public enum AwakeDuration: Equatable, Sendable {
    case indefinite
    case seconds(TimeInterval)
}

public enum DurationParserError: Error, LocalizedError, Equatable {
    case empty
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "A duration is required."
        case .invalid(let value):
            return "\"\(value)\" is not a duration. Use forms like 90m, 2h, 1h30m, 45s, or indefinitely."
        }
    }
}

public enum DurationParser {
    private static let indefinite: Set = ["indefinitely", "indefinite", "forever", "infinite", "∞", "none"]
    /// Seconds per unit spelling; a bare number means minutes.
    private static let units: [String: TimeInterval] = [
        "": 60, "m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60,
        "h": 3_600, "hr": 3_600, "hrs": 3_600, "hour": 3_600, "hours": 3_600,
        "s": 1, "sec": 1, "secs": 1, "second": 1, "seconds": 1,
        "d": 86_400, "day": 86_400, "days": 86_400
    ]

    /// Accepts `indefinitely`, `forever`, `infinite`, `∞`, bare minutes
    /// (`90`), and compound units (`1h30m`, `2 hours`, `1.5h`, `45s`).
    public static func parse(_ raw: String) throws -> AwakeDuration {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: " ", with: "")
        guard !text.isEmpty else { throw DurationParserError.empty }
        if indefinite.contains(text) { return .indefinite }

        var index = text.startIndex
        var total: TimeInterval = 0
        while index < text.endIndex {
            // One number (digits with at most one dot), then an optional unit.
            let numberStart = index
            var sawDot = false
            while index < text.endIndex, text[index].isNumber || (text[index] == "." && !sawDot) {
                if text[index] == "." { sawDot = true }
                index = text.index(after: index)
            }
            let number = text[numberStart..<index]
            guard number.contains(where: \.isNumber), let value = Double(number), value.isFinite, value >= 0 else {
                throw DurationParserError.invalid(raw)
            }
            let unitStart = index
            while index < text.endIndex, text[index].isLetter {
                index = text.index(after: index)
            }
            guard let multiplier = units[String(text[unitStart..<index])] else { throw DurationParserError.invalid(raw) }
            total += value * multiplier
        }
        guard total.isFinite, total > 0, Int(exactly: total.rounded(.up)) != nil else {
            throw DurationParserError.invalid(raw)
        }
        return .seconds(total)
    }

    public static func format(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, let rounded = Int(exactly: seconds.rounded(.up)) else { return "Unknown" }
        let total = max(0, rounded)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        let remainder = total % 60
        if days > 0 { return minutes > 0 ? "\(days)d \(hours)h \(minutes)m" : "\(days)d \(hours)h" }
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        if minutes > 0 { return remainder > 0 ? "\(minutes)m \(remainder)s" : "\(minutes)m" }
        return "\(remainder)s"
    }
}
