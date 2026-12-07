import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import Geraldine

final class Neon3FeaturesPerfTests: XCTestCase {
    func testGrokGShapeCachesAndScalesPathUsingModernScanDouble() {
        let rect = CGRect(x: 0, y: 0, width: 128, height: 128)
        let first = GrokGShape().path(in: rect)
        let second = GrokGShape().path(in: rect)
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, second)
        XCTAssertTrue(rect.contains(first.boundingRect))
        XCTAssertGreaterThan(first.boundingRect.width, 90)
        XCTAssertGreaterThan(first.boundingRect.height, 90)

        let shifted = GrokGShape().path(in: CGRect(x: 10, y: 20, width: 64, height: 64))
        XCTAssertEqual(shifted.boundingRect.minX, 10 + first.boundingRect.minX * 0.5, accuracy: 0.25)
        XCTAssertEqual(shifted.boundingRect.minY, 20 + first.boundingRect.minY * 0.5, accuracy: 0.25)
        XCTAssertEqual(shifted.boundingRect.width, first.boundingRect.width * 0.5, accuracy: 0.25)
    }

    @MainActor
    func testCalendarSettingsCachesFormattersPerTimeZoneAndPersistsWorldClocks() throws {
        let suite = "com.geraldine.tests.neon3.calendar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = CalendarSettingsStore(defaults: defaults)
        store.clockStyle = .twentyFourHour
        store.showSeconds = true

        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let instant = Date(timeIntervalSince1970: 1_770_000_000) // fixed UTC timestamp

        let utcTime = store.timeString(for: instant, timeZone: utc)
        let tokyoTime = store.timeString(for: instant, timeZone: tokyo)
        let nyTime = store.timeString(for: instant, timeZone: newYork)
        XCTAssertEqual(store.cachedTimeFormatterCount, 3)
        XCTAssertNotEqual(utcTime, tokyoTime)
        XCTAssertNotEqual(utcTime, nyTime)

        // Repeated ticks reuse cached formatters without adding entries.
        XCTAssertEqual(store.timeString(for: instant, timeZone: tokyo), tokyoTime)
        XCTAssertEqual(store.cachedTimeFormatterCount, 3)

        // Changing clockStyle or showSeconds invalidates the cached table.
        store.showSeconds = false
        XCTAssertEqual(store.cachedTimeFormatterCount, 0)
        let shortTokyo = store.timeString(for: instant, timeZone: tokyo)
        XCTAssertEqual(shortTokyo.count, 5) // HH:mm
        XCTAssertEqual(store.cachedTimeFormatterCount, 1)

        store.clockStyle = .twelveHour
        XCTAssertEqual(store.cachedTimeFormatterCount, 0)

        // Date formatting handles custom pattern and blank fallback.
        store.dateStyle = .custom
        store.customDateFormat = "yyyy-MM-dd"
        XCTAssertFalse(store.dateString(for: instant).isEmpty)
        store.customDateFormat = "   "
        XCTAssertFalse(store.dateString(for: instant).isEmpty)

        // WorldClock persistence round-trip & duplicate suppression.
        store.addClock(timeZoneID: "Asia/Tokyo")
        store.addClock(timeZoneID: "Asia/Tokyo")
        store.addClock(timeZoneID: "Asia/Kathmandu")
        XCTAssertEqual(store.clocks.count, 2)
        store.setLabel("HQ", for: store.clocks[0])

        let reloaded = CalendarSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.clocks, store.clocks)
        XCTAssertEqual(reloaded.clocks.first?.name, "HQ")
        XCTAssertEqual(reloaded.clocks.last?.name, "Kathmandu")
        XCTAssertEqual(WorldClock.regionName(for: "America/New_York"), "America")
        XCTAssertEqual(WorldClock.gmtOffsetLabel(seconds: 5 * 3600 + 45 * 60), "+5:45")
        XCTAssertEqual(WorldClock.gmtOffsetLabel(seconds: -5 * 3600), "−5h")
    }

    @MainActor
    func testCachedTimeFormatMatchesShortLocalizedTime() {
        let sample = Date(timeIntervalSince1970: 1_770_045_120)
        let expected = DateFormatter.localizedString(from: sample, dateStyle: .none, timeStyle: .short)
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(CachedTimeFormat.shortTime(sample), expected)
    }

    func testMetricGradientSpecPrecomputesSwiftUIGradient() {
        let base = MetricPresentationPolicy.batteryChargeGradient
        XCTAssertEqual(base.swiftUI.stops.count, base.stops.count)
        for (swiftStop, specStop) in zip(base.swiftUI.stops, base.stops) {
            XCTAssertEqual(swiftStop.location, specStop.location, accuracy: 0.000_1)
        }
        let faded = base.opacity(0.24)
        XCTAssertEqual(faded.swiftUI.stops.count, base.stops.count)
        XCTAssertEqual(faded.swiftUI.stops.map(\.location), base.stops.map(\.location))
    }

    func testGeraldineCommandStaticCatalogAndMatching() {
        let all = GeraldineCommand.all
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        XCTAssertEqual(all.count, Module.allCases.count + ActivitySection.allCases.count + 2)
        XCTAssertEqual(GeraldineCommand.matching("   "), all)
        XCTAssertEqual(GeraldineCommand.matching("Battery").first?.action, .module(.battery))
        XCTAssertEqual(GeraldineCommand.matching("show gpu").first?.action, .activity(.gpu))
        XCTAssertTrue(GeraldineCommand.matching("zzzz-nonexistent-query").isEmpty)
    }

    func testLaunchItemFriendlyNameHandlesGenericTailsSeparatorsAndAcronyms() {
        XCTAssertEqual(LaunchItem.friendlyName(label: "com.dropbox.DropboxMacUpdate", appURL: nil),
                       "Dropbox Mac Update")
        XCTAssertEqual(LaunchItem.friendlyName(label: "com.google.keystone.agent", appURL: nil),
                       "Keystone Agent")
        XCTAssertEqual(LaunchItem.friendlyName(label: "com.example.foo_bar-baz", appURL: nil),
                       "Foo Bar Baz")
        XCTAssertEqual(LaunchItem.friendlyName(label: "com.example.helper.xpcservice", appURL: nil),
                       "Helper XPC Service")
        XCTAssertEqual(LaunchItem.friendlyName(label: "com.example.HTTPServer", appURL: nil),
                       "HTTP Server")
    }

    func testSafePlistReaderAcceptsValidAndRejectsUnsafeInputs() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("GeraldineNeon3SafePlist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Valid dictionary plist
        let validURL = root.appendingPathComponent("valid.plist")
        let validData = try PropertyListSerialization.data(
            fromPropertyList: ["Label": "com.example.valid", "Program": "/usr/bin/true"],
            format: .xml, options: 0
        )
        try validData.write(to: validURL)
        let dict = try SafePlistReader.readDictionary(at: validURL)
        XCTAssertEqual(dict["Label"] as? String, "com.example.valid")

        // Symlink rejected (O_NOFOLLOW)
        let symlinkURL = root.appendingPathComponent("link.plist")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: validURL)
        XCTAssertThrowsError(try SafePlistReader.readDictionary(at: symlinkURL)) { error in
            XCTAssertEqual(error as? LoginItemPlistReadError, .couldNotOpen)
        }

        // Directory rejected (S_IFREG)
        let dirURL = root.appendingPathComponent("dir.plist")
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        XCTAssertThrowsError(try SafePlistReader.readDictionary(at: dirURL)) { error in
            XCTAssertEqual(error as? LoginItemPlistReadError, .notRegularFile)
        }

        // Oversize file rejected
        let bigURL = root.appendingPathComponent("big.plist")
        let fd = Darwin.open(bigURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(Darwin.ftruncate(fd, 257), 0)
        Darwin.close(fd)
        XCTAssertThrowsError(try SafePlistReader.readDictionary(at: bigURL, maxBytes: 256)) { error in
            XCTAssertEqual(error as? LoginItemPlistReadError, .exceedsMaximumSize)
        }

        // Non-dictionary plist rejected
        let arrayURL = root.appendingPathComponent("array.plist")
        let arrayData = try PropertyListSerialization.data(fromPropertyList: ["a", "b"], format: .xml, options: 0)
        try arrayData.write(to: arrayURL)
        XCTAssertThrowsError(try SafePlistReader.readDictionary(at: arrayURL)) { error in
            XCTAssertEqual(error as? LoginItemPlistReadError, .propertyListIsNotDictionary)
        }

        // Malformed plist rejected
        let badURL = root.appendingPathComponent("bad.plist")
        try Data("not valid xml plist".utf8).write(to: badURL)
        XCTAssertThrowsError(try SafePlistReader.readDictionary(at: badURL)) { error in
            XCTAssertEqual(error as? LoginItemPlistReadError, .invalidPropertyList)
        }
    }

    func testModuleAllCasesMetadataSanity() {
        let all = Module.allCases
        XCTAssertEqual(all.count, 18)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        for (index, module) in all.enumerated() {
            XCTAssertEqual(module.navigationIndex, index)
            XCTAssertFalse(module.title.isEmpty, "Missing title for \(module)")
            XCTAssertFalse(module.systemImage.isEmpty, "Missing icon for \(module)")
            XCTAssertFalse(module.subtitle.isEmpty, "Missing subtitle for \(module)")
        }
        let grouped = Module.Group.allCases.flatMap { Module.modules(in: $0) }
        XCTAssertEqual(grouped, all)
    }

    func testChargeHistoryChartQuantizesAnchorAndImplementsEquatable() {
        let t1 = Date(timeIntervalSinceReferenceDate: 120_005)
        let t2 = Date(timeIntervalSinceReferenceDate: 120_059)
        let t3 = Date(timeIntervalSinceReferenceDate: 120_060)
        XCTAssertEqual(ChargeHistoryChart.quantizedAnchor(for: t1), ChargeHistoryChart.quantizedAnchor(for: t2))
        XCTAssertNotEqual(ChargeHistoryChart.quantizedAnchor(for: t1), ChargeHistoryChart.quantizedAnchor(for: t3))

        let base = ChargeHistoryChart(samples: [], range: .day, tint: Theme.Chart.green,
                                      currentLevel: 0.80, currentOnAC: true,
                                      anchorDate: ChargeHistoryChart.quantizedAnchor(for: t1))
        let sameMinute = ChargeHistoryChart(samples: [], range: .day, tint: Theme.Chart.green,
                                            currentLevel: 0.80, currentOnAC: true,
                                            anchorDate: ChargeHistoryChart.quantizedAnchor(for: t2))
        let nextMinute = ChargeHistoryChart(samples: [], range: .day, tint: Theme.Chart.green,
                                            currentLevel: 0.80, currentOnAC: true,
                                            anchorDate: ChargeHistoryChart.quantizedAnchor(for: t3))
        let changedLevel = ChargeHistoryChart(samples: [], range: .day, tint: Theme.Chart.green,
                                              currentLevel: 0.79, currentOnAC: true,
                                              anchorDate: ChargeHistoryChart.quantizedAnchor(for: t1))
        XCTAssertEqual(base, sameMinute)
        XCTAssertNotEqual(base, nextMinute)
        XCTAssertNotEqual(base, changedLevel)
    }
}
