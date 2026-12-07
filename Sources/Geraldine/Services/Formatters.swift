import Foundation

enum NetworkRateUnit: String, CaseIterable {
    case bytesPerSecond
    case bitsPerSecond

    var compactLabel: String { self == .bytesPerSecond ? "B/s" : "bps" }
    var accessibilityLabel: String { self == .bytesPerSecond ? "bytes per second" : "bits per second" }
    var toggled: Self { self == .bytesPerSecond ? .bitsPerSecond : .bytesPerSecond }

    func displayValue(for bytesPerSecond: Double) -> Double {
        self == .bytesPerSecond ? bytesPerSecond : bytesPerSecond * 8
    }
}

enum Fmt {
    static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f
    }()

    static func size(_ value: Double) -> String {
        let safe = value.isFinite ? max(0, min(value, 1e18)) : 0
        return bytes.string(fromByteCount: Int64(safe))
    }

    static func size(_ value: Int64) -> String { bytes.string(fromByteCount: max(0, value)) }
    static func size(_ value: UInt64) -> String { bytes.string(fromByteCount: Int64(clamping: value)) }

    static func rate(_ bytesPerSec: Double, unit: NetworkRateUnit = .bytesPerSecond) -> String {
        let parts = rateParts(bytesPerSec, unit: unit)
        return "\(rateNumber(parts.value, unitIndex: parts.unitIndex, decimalThreshold: 100)) \(parts.unit)"
    }

    static func compactRate(_ bytesPerSec: Double, unit: NetworkRateUnit = .bytesPerSecond) -> String {
        let parts = rateParts(bytesPerSec, unit: unit)
        return "\(rateNumber(parts.value, unitIndex: parts.unitIndex, decimalThreshold: 9.95, cap: 999))\(parts.unit)"
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int(((fraction.isFinite ? fraction : 0) * 100).rounded()))%"
    }

    /// Fixed-width scaled magnitude: always 2 decimals + unit, e.g. "5.20M".
    static func fixedScaled(_ value: Double) -> String {
        let units = ["B", "K", "M", "G", "T"]
        var m = value.isFinite ? max(0, value) : 0
        var i = 0
        while m >= 1000, i < units.count - 1 { m /= 1000; i += 1 }
        return String(format: "%.2f", m) + units[i]
    }

    /// Very compact magnitude for the menu bar, e.g. "1.2M", "640K", "3.4G".
    static func short(_ value: Double) -> String {
        let v = value.isFinite ? max(0, value) : 0
        switch v {
        case 1_000_000_000...: return String(format: "%.1fG", v / 1_000_000_000)
        case 1_000_000...:     return String(format: "%.1fM", v / 1_000_000)
        case 1_000...:         return String(format: "%.0fK", v / 1_000)
        default:               return String(format: "%.0f", v)
        }
    }

    private static let byteUnits = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
    private static let bitUnits = ["bps", "Kbps", "Mbps", "Gbps", "Tbps"]

    private static func rateParts(_ bytesPerSecond: Double, unit: NetworkRateUnit) -> (value: Double, unit: String, unitIndex: Int) {
        let units = unit == .bytesPerSecond ? byteUnits : bitUnits
        let converted = unit.displayValue(for: bytesPerSecond)
        var scaled = converted.isFinite ? max(0, min(converted, 1e18)) : 0
        var index = 0
        while scaled >= 999.5, index < units.count - 1 {
            scaled /= 1000
            index += 1
        }
        return (scaled, units[index], index)
    }

    private static func rateNumber(_ raw: Double, unitIndex: Int, decimalThreshold: Double, cap: Double? = nil) -> String {
        let value = cap.map { min(raw, $0) } ?? raw
        guard unitIndex > 0, value < decimalThreshold else { return "\(Int(value.rounded()))" }
        return String(format: "%.1f", value)
    }
}

/// Zero-allocation ASCII timestamp parser backed by Howard Hinnant's `daysFromCivil`.
enum ASCIIDateParser {
    static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        default: return 0
        }
    }

    /// Days since 1970-01-01 (Gregorian proleptic calendar).
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = Int64(month) + (month > 2 ? -3 : 9)
        let doy = (153 * mp + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func digits(_ bytes: UnsafeBufferPointer<UInt8>, at start: Int, count: Int) -> Int? {
        guard start >= 0, start + count <= bytes.count else { return nil }
        var value = 0
        for i in start..<(start + count) {
            let b = bytes[i]
            guard b >= 48 && b <= 57 else { return nil }
            value = value * 10 + Int(b - 48)
        }
        return value
    }

    private static func epochSeconds(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int,
                                     offsetSeconds: Int) -> TimeInterval? {
        guard year >= 1, (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return nil }
        let secs = daysFromCivil(year: year, month: month, day: day) * 86_400
            + Int64(hour * 3600 + minute * 60 + second - offsetSeconds)
        return TimeInterval(secs)
    }

    /// Parses leading `yyyy-MM-dd HH:mm:ss +HHMM` from a `pmset -g log` line.
    static func pmsetTimestamp(_ bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        guard bytes.count >= 25,
              bytes[4] == 45, bytes[7] == 45, bytes[10] == 32,
              bytes[13] == 58, bytes[16] == 58, bytes[19] == 32 else { return nil }
        let sign = bytes[20]
        guard sign == 43 || sign == 45,
              let year = digits(bytes, at: 0, count: 4),
              let month = digits(bytes, at: 5, count: 2),
              let day = digits(bytes, at: 8, count: 2),
              let hour = digits(bytes, at: 11, count: 2),
              let minute = digits(bytes, at: 14, count: 2),
              let second = digits(bytes, at: 17, count: 2),
              let tzHour = digits(bytes, at: 21, count: 2), tzHour < 24,
              let tzMin = digits(bytes, at: 23, count: 2), tzMin < 60 else { return nil }
        let offset = (tzHour * 3600 + tzMin * 60) * (sign == 45 ? -1 : 1)
        return epochSeconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second,
                            offsetSeconds: offset).map(Date.init(timeIntervalSince1970:))
    }

    /// Parses `yyyy-MM-dd[Tt]HH:mm:ss(.frac)?(Z|z|[+-]HH:?MM)`.
    static func iso8601(_ string: String) -> Date? {
        var copy = string
        return copy.withUTF8 { bytes in
            guard bytes.count >= 20,
                  bytes[4] == 45, bytes[7] == 45, (bytes[10] | 0x20) == 116,
                  bytes[13] == 58, bytes[16] == 58,
                  let year = digits(bytes, at: 0, count: 4),
                  let month = digits(bytes, at: 5, count: 2),
                  let day = digits(bytes, at: 8, count: 2),
                  let hour = digits(bytes, at: 11, count: 2),
                  let minute = digits(bytes, at: 14, count: 2),
                  let second = digits(bytes, at: 17, count: 2) else { return nil }
            var pos = 19
            var fraction = 0.0
            if pos < bytes.count, bytes[pos] == 46 {
                pos += 1
                let fracStart = pos
                var scale = 0.1
                while pos < bytes.count, bytes[pos] >= 48 && bytes[pos] <= 57 {
                    if pos - fracStart < 15 {
                        fraction += Double(bytes[pos] - 48) * scale
                        scale *= 0.1
                    }
                    pos += 1
                }
                guard pos > fracStart else { return nil }
            }
            guard pos < bytes.count else { return nil }
            let tz = bytes[pos]
            let offset: Int
            if (tz | 0x20) == 122 {
                guard pos + 1 == bytes.count else { return nil }
                offset = 0
            } else if tz == 43 || tz == 45 {
                pos += 1
                guard let tzHour = digits(bytes, at: pos, count: 2), tzHour < 24 else { return nil }
                pos += 2
                if pos < bytes.count, bytes[pos] == 58 { pos += 1 }
                guard pos + 2 == bytes.count,
                      let tzMin = digits(bytes, at: pos, count: 2), tzMin < 60 else { return nil }
                offset = (tzHour * 3600 + tzMin * 60) * (tz == 45 ? -1 : 1)
            } else {
                return nil
            }
            guard let whole = epochSeconds(year: year, month: month, day: day, hour: hour, minute: minute,
                                           second: second, offsetSeconds: offset) else { return nil }
            return Date(timeIntervalSince1970: whole + fraction)
        }
    }
}
