import CThermal
import SwiftUI

enum Thermal {
    struct Sensor: Identifiable, Hashable, Sendable {
        let name: String
        let temp: Double

        var id: String { name }
    }

    struct Reading: Sendable {
        var cpu: Double          // headline CPU temperature
        var cpuAverage: Double   // average of identified HID CPU sensors
        var cpuPeak: Double      // hottest identified HID CPU sensor
        var hidCPUCandidateCount: Int
        var cpuSource: String
        var peak: Double         // hottest sensor
        var battery: Double?
        var storage: Double?
        var sensors: [Sensor]
        var available: Bool { cpu.isFinite && cpu > 0 }

        static let empty = Reading(cpu: 0, cpuAverage: 0, cpuPeak: 0, hidCPUCandidateCount: 0,
                                   cpuSource: "Unavailable", peak: 0, battery: nil, storage: nil, sensors: [])
    }

    private static let smcPrefix = "SMC "
    private static let primarySMCKey = "TC0D"
    private static let smcGroups: [(keys: [String], source: String)] = [
        ([
            "Tp00", "Tp01", "Tp02", "Tp04", "Tp05", "Tp06", "Tp08", "Tp09", "Tp0A",
            "Tp0a", "Tp0b", "Tp0c", "Tp0C", "Tp0D", "Tp0E", "Tp0f", "Tp0g", "Tp0G",
            "Tp0H", "Tp0I", "Tp0j", "Tp0k", "Tp0K", "Tp0L", "Tp0M", "Tp0O", "Tp0P",
            "Tp0Q", "Tp0S", "Tp0T", "Tp0U", "Tp0W", "Tp0X", "Tp0Y", "Tp17", "Tp18",
            "Tp1B", "Tp1C", "Tp1F", "Tp1G", "Tp1h", "Tp1i", "Tp1J", "Tp1K", "Tp1l",
            "Tp1m", "Tp1N", "Tp1O", "Tp1p", "Tp1q", "Tp1t", "Tp1u", "Tp2H", "Tp2I"
        ], "SMC Apple Silicon avg"),
        (["TC0D", "TC0P", "TCAD", "TC0H", "TC0F", "TCAH", "TCBH"], "SMC fallback avg"),
        (["TCDX"], "SMC final fallback avg")
    ]
    private static let maxPlausibleSMC = 127.0
    private static let smcAverageThreshold = 20.0

    static func read() -> Reading {
        let maxCount = 96, stride = 64
        var temps = [Double](repeating: 0, count: maxCount)
        var names = [CChar](repeating: 0, count: maxCount * stride)
        var sensors: [Sensor] = []

        let hidCount = Int(thermal_read(&temps, &names, Int32(stride), Int32(maxCount)))
        appendSensors(count: hidCount, temps: temps, names: names, stride: stride, into: &sensors)
        let smcCount = Int(smc_thermal_read(&temps, &names, Int32(stride), Int32(maxCount)))
        appendSensors(count: smcCount, temps: temps, names: names, stride: stride, into: &sensors)

        guard !sensors.isEmpty else { return .empty }
        return summarize(sensors)
    }

    private static func appendSensors(count: Int, temps: [Double], names: [CChar], stride: Int,
                                      into sensors: inout [Sensor]) {
        guard count > 0 else { return }
        sensors.reserveCapacity(sensors.count + count)
        names.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<count {
                let name = String(cString: base + i * stride)
                sensors.append(Sensor(name: name.isEmpty ? "Sensor \(i)" : name, temp: temps[i]))
            }
        }
    }

    static func summarize(_ sensors: [Sensor]) -> Reading {
        var cpuSum = 0.0, cpuPeak = 0.0, cpuCount = 0
        var peak: Double?
        var battery: Double?
        var storage: Double?
        var smcByKey: [String: Double] = [:]

        for sensor in sensors {
            let temp = sensor.temp
            if let current = peak { if temp > current { peak = temp } } else { peak = temp }
            if sensor.name.hasPrefix(smcPrefix) {
                let key = String(sensor.name.dropFirst(smcPrefix.count))
                if smcByKey[key] == nil { smcByKey[key] = temp }
            }
            // pACC/eACC identify CPU sensors; PMU tdie/GPU/SoC/battery/storage never substitute.
            let lower = sensor.name.lowercased()
            if lower.hasPrefix("pacc mtr temp sensor") || lower.hasPrefix("eacc mtr temp sensor")
                || lower == "cpu" || lower.hasPrefix("cpu ") {
                cpuSum += temp
                cpuPeak = cpuCount == 0 ? temp : max(cpuPeak, temp)
                cpuCount += 1
            }
            if battery == nil, lower.contains("battery") { battery = temp }
            if storage == nil, lower.contains("nand") || lower.contains("ssd") { storage = temp }
        }

        let smc = smcHeadline(from: smcByKey)
        let hidSource = cpuCount == 0 ? "Unavailable" : "HID CPU sensor peak"
        return Reading(
            cpu: smc?.temp ?? cpuPeak,
            cpuAverage: cpuCount == 0 ? 0 : cpuSum / Double(cpuCount),
            cpuPeak: cpuPeak,
            hidCPUCandidateCount: cpuCount,
            cpuSource: smc?.source ?? hidSource,
            peak: peak ?? 0,
            battery: battery,
            storage: storage,
            sensors: sensors.sorted { $0.temp > $1.temp }
        )
    }

    private static func smcHeadline(from values: [String: Double]) -> (temp: Double, source: String)? {
        if let primary = values[primarySMCKey], primary > 0, primary.rounded(.down) <= maxPlausibleSMC {
            return (primary, smcPrefix + primarySMCKey)
        }
        for group in smcGroups {
            var sum = 0.0, count = 0
            for key in group.keys {
                if let t = values[key], t > smcAverageThreshold, t.rounded(.down) <= maxPlausibleSMC {
                    sum += t; count += 1
                }
            }
            if count > 0 { return (sum / Double(count), group.source) }
        }
        return nil
    }

    static let gradient = MetricPresentationPolicy.temperatureGradient
    static let chartDomain = MetricPresentationPolicy.temperatureDomain
    static func color(_ celsius: Double) -> Color { MetricPresentationPolicy.temperatureSemanticColor(celsius) }
    static func chartColor(_ celsius: Double) -> Color { MetricPresentationPolicy.temperatureChartColor(celsius) }
    static func readoutColor(_ celsius: Double) -> Color { MetricPresentationPolicy.temperatureReadoutColor(celsius) }
}
