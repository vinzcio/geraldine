import CryptoKit
import Darwin
import Foundation
import os
import XCTest
@testable import Geraldine

/// Regression and performance verification for Neon Wave 3 Track A (`Services & CThermal`).
/// Every fixture is synthetic and isolated to a temporary folder.
final class Neon1ServicesPerfTests: XCTestCase {
    private var root: URL!
    private var lockedDirectories: [URL] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Neon1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for dir in lockedDirectories {
            _ = chmod(dir.path, 0o755)
        }
        lockedDirectories.removeAll()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - DiskScan (getattrlistbulk)

    func testDiskScanHandlesSymlinksZeroByteFilesFinderBundleFlagAndSkipCap() throws {
        let fm = FileManager.default
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let dataFile = sub.appendingPathComponent("data.bin")
        try Data(repeating: 0xAB, count: 16_384).write(to: dataFile)
        try Data().write(to: sub.appendingPathComponent("empty.bin"))

        // Symlinks to files and directories must never be followed or double-counted.
        try fm.createSymbolicLink(at: sub.appendingPathComponent("link-file"), withDestinationURL: dataFile)
        let external = root.appendingPathComponent("external", isDirectory: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try Data(repeating: 0xCD, count: 32_768).write(to: external.appendingPathComponent("big.bin"))
        try fm.createSymbolicLink(at: sub.appendingPathComponent("link-dir"), withDestinationURL: external)

        // Package without a dot in its name, marked only via FinderInfo kHasBundle (0x2000).
        let bundleNoDot = sub.appendingPathComponent("OpaqueBundle", isDirectory: true)
        try fm.createDirectory(at: bundleNoDot, withIntermediateDirectories: true)
        try Data(repeating: 0xEF, count: 40_960).write(to: bundleNoDot.appendingPathComponent("inner.bin"))
        var finderInfo = [UInt8](repeating: 0, count: 32)
        finderInfo[8] = 0x20
        finderInfo[9] = 0x00
        let xattrResult = setxattr(bundleNoDot.path, XATTR_FINDERINFO_NAME, &finderInfo, finderInfo.count, 0, 0)
        XCTAssertEqual(xattrResult, 0, "setxattr FinderInfo should succeed on macOS temp volume")

        func reference(_ target: URL, packages: Bool) -> (bytes: UInt64, items: Int) {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
            let en = fm.enumerator(at: target, includingPropertiesForKeys: Array(keys),
                                   options: packages ? [] : [.skipsPackageDescendants])!
            var bytes: UInt64 = 0, items = 0
            for case let url as URL in en {
                items += 1
                let v = try? url.resourceValues(forKeys: keys)
                if v?.isRegularFile == true {
                    bytes += UInt64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? v?.fileSize ?? 0)
                }
            }
            return (bytes, items)
        }

        for packages in [false, true] {
            var diag = ScanDiagnostics()
            let got = DiskScan.size(of: root, includingPackageContents: packages, diagnostics: &diag)
            let expected = reference(root, packages: packages)
            XCTAssertEqual(got, expected.bytes, "bytes mismatch for packages=\(packages)")
            XCTAssertEqual(diag.scannedItems, expected.items, "item count mismatch for packages=\(packages)")
            XCTAssertEqual(diag.skippedTotal, 0)
        }

        // Verify skipped sample list stays capped at maxSkippedSamples while skippedTotal stays exact.
        if geteuid() != 0 {
            let restricted = root.appendingPathComponent("restricted", isDirectory: true)
            try fm.createDirectory(at: restricted, withIntermediateDirectories: true)
            for i in 0..<30 {
                let dir = restricted.appendingPathComponent("locked-\(i)", isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(count: 64).write(to: dir.appendingPathComponent("secret"))
                XCTAssertEqual(chmod(dir.path, 0o000), 0)
                lockedDirectories.append(dir)
            }
            var diag = ScanDiagnostics()
            _ = DiskScan.size(of: root, includingPackageContents: true, diagnostics: &diag)
            XCTAssertEqual(diag.skippedTotal, 30)
            XCTAssertEqual(diag.skipped.count, ScanDiagnostics.maxSkippedSamples)
        }
    }

    func testDiskScanSystemFrameworksMatchesFileManagerAndBenchmarks() {
        let tree = URL(fileURLWithPath: "/System/Library/Frameworks")
        guard FileManager.default.fileExists(atPath: tree.path) else { return }
        let clock = ContinuousClock()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]

        for packages in [true, false] {
            _ = DiskScan.size(of: tree, includingPackageContents: packages) // Warm metadata cache.
            var fmBytes: UInt64 = 0
            var fmItems = 0
            let fmElapsed = clock.measure {
                let en = FileManager.default.enumerator(
                    at: tree,
                    includingPropertiesForKeys: Array(keys),
                    options: packages ? [] : [.skipsPackageDescendants]
                )!
                for case let url as URL in en {
                    fmItems += 1
                    let v = try? url.resourceValues(forKeys: keys)
                    if v?.isRegularFile == true {
                        fmBytes += UInt64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? v?.fileSize ?? 0)
                    }
                }
            }
            var diag = ScanDiagnostics()
            var bulkBytes: UInt64 = 0
            let bulkElapsed = clock.measure {
                bulkBytes = DiskScan.size(of: tree, includingPackageContents: packages, diagnostics: &diag)
            }
            XCTAssertEqual(bulkBytes, fmBytes, "byte total mismatch for packages=\(packages)")
            XCTAssertEqual(diag.scannedItems, fmItems, "scanned count mismatch for packages=\(packages)")
            print("Neon1 timing DiskScan /System/Library/Frameworks packages=\(packages) fm=\(fmElapsed) bulk=\(bulkElapsed) bytes=\(bulkBytes) items=\(diag.scannedItems)")
        }
    }

    // MARK: - ASCIIDateParser & BatteryInfo

    func testASCIIDateParserMatchesFoundationAndRejectsInvalidDates() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

        let validPmset = [
            "2024-02-29 23:59:59 +0000",
            "2026-12-01 10:00:00 +0800",
            "2026-07-04 00:00:00 -0530",
            "2000-02-29 12:34:56 +1400",
            "1970-01-01 00:00:00 +0000"
        ]
        for raw in validPmset {
            var copy = raw
            let parsed = copy.withUTF8 { ASCIIDateParser.pmsetTimestamp($0) }
            XCTAssertEqual(parsed, formatter.date(from: raw), raw)
        }

        let invalidPmset = [
            "2026-02-29 10:00:00 +0800",
            "2100-02-29 10:00:00 +0000",
            "2026-04-31 10:00:00 +0000",
            "2026-13-01 10:00:00 +0000",
            "2026-01-00 10:00:00 +0000",
            "2026-01-01 24:00:00 +0000",
            "2026-01-01 00:60:00 +0000",
            "2026-01-01 00:00:60 +0000",
            "2026-01-01 00:00:00 +2400",
            "2026-01-01 00:00:00 +0060",
            "0000-01-01 00:00:00 +0000"
        ]
        for raw in invalidPmset {
            var copy = raw
            XCTAssertNil(copy.withUTF8 { ASCIIDateParser.pmsetTimestamp($0) }, raw)
        }

        let validISO = [
            "2026-10-28T01:00:00Z",
            "2026-10-28t01:00:00z",
            "2024-02-29T23:59:59.5Z",
            "2026-12-01T10:20:30.123456+08:00",
            "2026-12-01T10:20:30.987-05:30",
            "2026-12-01T10:20:30+0000"
        ]
        let isoFrac = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let isoWhole = Date.ISO8601FormatStyle()
        for raw in validISO {
            let expected = (try? isoFrac.parse(raw)) ?? (try? isoWhole.parse(raw))
            let actual = ASCIIDateParser.iso8601(raw)
            XCTAssertNotNil(actual, raw)
            if let expected, let actual {
                XCTAssertEqual(actual.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1e-6, raw)
            }
        }
        for bad in ["2026-02-29T00:00:00Z", "2026-12-01T10:20:30", "2026-12-01T10:20:30.Z", "not-a-date"] {
            XCTAssertNil(ASCIIDateParser.iso8601(bad), bad)
        }
    }

    func testBatteryChargeHistoryParserEdgeCasesAndBenchmark() {
        XCTAssertEqual(BatteryInfo.chargeMatch(in: "Using AC (Charge: 0%)")?.pct, 0)
        XCTAssertEqual(BatteryInfo.chargeMatch(in: "Using AC (Charge: 0%)")?.source, "AC")
        XCTAssertEqual(BatteryInfo.chargeMatch(in: "Using BATT(Charge:100)")?.pct, 100)
        XCTAssertEqual(BatteryInfo.chargeMatch(in: "Using ac (charge : 42 % )")?.pct, 42)
        XCTAssertEqual(BatteryInfo.chargeMatch(in: "Using other (foo) Using AC (Charge: 55%)")?.pct, 55)
        XCTAssertEqual(BatteryInfo.chargeMatch(in: "xUsing AC (Charge: 50%)")?.pct, 50)
        XCTAssertNil(BatteryInfo.chargeMatch(in: "Using xAC (Charge: 50%)"))
        XCTAssertNil(BatteryInfo.chargeMatch(in: "Using AC(Charge: 101) Using AC(Charge: 50)"))
        XCTAssertNil(BatteryInfo.chargeMatch(in: "Using AC(Charge: 1000)"))
        XCTAssertNil(BatteryInfo.chargeMatch(in: "Using ACtion (Charge: 50%)"))
        XCTAssertNil(BatteryInfo.chargeMatch(in: "Using AC(Charge:)"))
        XCTAssertNil(BatteryInfo.chargeMatch(in: "(Charge: 50%)"))

        // Synthetic 50,000-line pmset log (~4.5 MB, 10% charge lines).
        var lines: [String] = []
        lines.reserveCapacity(50_000)
        for i in 0..<50_000 {
            let day = 1 + (i / 3_600) % 28
            let hour = (i / 60) % 24
            let minute = i % 60
            let second = (i * 7) % 60
            let stamp = String(format: "2026-11-%02d %02d:%02d:%02d +0800", day, hour, minute, second)
            if i % 10 == 0 {
                let source = (i / 10) % 2 == 0 ? "AC" : "BATT"
                lines.append("\(stamp) Wake   Wake from Deep Idle: Using \(source) (Charge:\(i % 101)%) 123 secs")
            } else {
                lines.append("\(stamp) Assertions  PID 123(powerd) Released PreventUserIdleSystemSleep \"idle\"")
            }
        }
        let log = lines.joined(separator: "\n")
        let clock = ContinuousClock()
        var samples: [ChargeSample] = []
        let elapsed = clock.measure {
            samples = BatteryInfo.parseChargeHistory(log)
        }
        XCTAssertFalse(samples.isEmpty)
        print("Neon1 timing BatteryInfo.parseChargeHistory 50k lines (\(log.utf8.count) bytes) -> \(samples.count) samples in \(elapsed)")
    }

    // MARK: - AIUsageHistory warm read & deduplicate

    func testWarmHistoryReadAndSummaryBenchmark10kRecords() throws {
        let projects = root.appendingPathComponent(".claude/projects/perf", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        func row(_ index: Int) -> String {
            #"{"type":"assistant","timestamp":"2026-12-01T00:\#(String(format: "%02d", (index / 60) % 60)):\#(String(format: "%02d", index % 60)).123Z","requestId":"r\#(index)","message":{"id":"m\#(index)","model":"claude-test","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":2,"cache_creation_input_tokens":1}}}"#
        }
        for file in 0..<40 {
            let text = (0..<250).map { row(file * 1_000 + $0) }.joined(separator: "\n") + "\n"
            try Data(text.utf8).write(to: projects.appendingPathComponent("session-\(file).jsonl"))
        }
        let reader = AIHistoryReader(home: root, environment: [:])
        let identity = AIUsageIdentity(.claude)
        let clock = ContinuousClock()

        var cold: AIHistoryRead!
        let coldElapsed = try clock.measure { cold = try reader.read(identity) }
        var warmRuns: [Duration] = []
        var warm: AIHistoryRead!
        for _ in 0..<7 {
            warmRuns.append(try clock.measure { warm = try reader.read(identity) })
        }
        warmRuns.sort()
        let medianWarm = warmRuns[warmRuns.count / 2]
        XCTAssertEqual(cold.records.count, 10_000)
        XCTAssertEqual(warm.records.count, 10_000)
        XCTAssertLessThan(medianWarm, .milliseconds(10))

        let prices = AIHistoryPrices(data: Data(#"{"claude-test":{"input_cost_per_token":0.000003,"output_cost_per_token":0.000015,"cache_read_input_token_cost":0.0000003,"cache_creation_input_token_cost":0.00000375}}"#.utf8))
        var summary: AIHistorySummary!
        let summaryElapsed = clock.measure { summary = AIHistorySummary(read: warm, prices: prices) }
        XCTAssertEqual(summary.firstDate, warm.records.map(\.date).min())
        XCTAssertEqual(summary.lastDate, warm.records.map(\.date).max())
        XCTAssertEqual(summary.unpricedRecords, 0)
        print("Neon1 timing AIHistoryReader 10k cold=\(coldElapsed) warm_min=\(warmRuns.first!) warm_median=\(medianWarm) summary=\(summaryElapsed)")
    }

    func testDeduplicateNonMergeDoesNotPoisonDroppedRecordKeys() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let r1 = AIHistoryRecord(model: "m", date: now, tokens: AIHistoryTokens(input: 1), keys: ["a", "b"])
        let r2 = AIHistoryRecord(model: "m", date: now, tokens: AIHistoryTokens(input: 2), keys: ["b", "c"])
        let r3 = AIHistoryRecord(model: "m", date: now, tokens: AIHistoryTokens(input: 3), keys: ["c"])
        let r4 = AIHistoryRecord(model: "m", date: now, tokens: AIHistoryTokens(input: 4), keys: [])
        let out = AIHistoryReader.deduplicate([r1, r2, r3, r4], merge: false)
        XCTAssertEqual(out.map(\.tokens.input), [1, 3, 4])
    }

    // MARK: - CoalescedTTLCache, Keyboard fast path, Thermal, SHA256

    func testCoalescedTTLCacheCoalescesOverlappingCallersAndHonorsPredicate() {
        let cache = CoalescedTTLCache<Int>(ttl: .seconds(5))
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let results = OSAllocatedUnfairLock(initialState: [Int]())

        for i in 0..<4 {
            group.enter()
            DispatchQueue.global().async {
                let value = cache.get {
                    let count = loads.withLock { c -> Int in c += 1; return c }
                    if count == 1 {
                        entered.signal()
                        release.wait()
                    }
                    return 42 + i - i
                }
                if let value { results.withLock { $0.append(value) } }
                group.leave()
            }
        }
        entered.wait()
        usleep(30_000)
        release.signal()
        group.wait()

        XCTAssertEqual(loads.withLock { $0 }, 1)
        XCTAssertEqual(results.withLock { $0 }, [42, 42, 42, 42])

        // Predicate miss triggers fresh load.
        let bigger = cache.get(satisfies: { $0 >= 100 }) {
            loads.withLock { $0 += 1 }
            return 100
        }
        XCTAssertEqual(bigger, 100)
        XCTAssertEqual(loads.withLock { $0 }, 2)

        // Nil load does not cache failure.
        cache.reset()
        XCTAssertNil(cache.get { nil })
        XCTAssertEqual(cache.get { 7 }, 7)
    }

    func testKeyboardFastPathRejectsOrdinaryKeystrokes() {
        XCTAssertFalse(KeyboardPowerToolsKeyCode.mayHandle(keyCode: 0, modifiers: [])) // 'a'
        XCTAssertFalse(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.q, modifiers: []))
        XCTAssertFalse(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.q, modifiers: [.command, .shift]))
        XCTAssertFalse(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.n, modifiers: .command))
        XCTAssertFalse(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.returnKey, modifiers: .command))
        XCTAssertFalse(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.delete, modifiers: .option))

        XCTAssertTrue(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.q, modifiers: .command))
        XCTAssertTrue(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.w, modifiers: .command))
        XCTAssertTrue(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.x, modifiers: .command))
        XCTAssertTrue(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.v, modifiers: .command))
        XCTAssertTrue(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.n, modifiers: .option))
        XCTAssertTrue(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.returnKey, modifiers: []))
        XCTAssertTrue(KeyboardPowerToolsKeyCode.mayHandle(keyCode: KeyboardPowerToolsKeyCode.delete, modifiers: []))
    }

    func testSHA256HexMatchesCryptoKitAcrossMultipleChunks() throws {
        let payload = Data((0..<(1_200_000)).map { UInt8($0 & 0xFF) })
        let file = root.appendingPathComponent("multi.bin")
        try payload.write(to: file)
        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(FinderPowerToolsService.sha256Hex(of: file), expected)

        let empty = root.appendingPathComponent("empty.bin")
        try Data().write(to: empty)
        XCTAssertEqual(FinderPowerToolsService.sha256Hex(of: empty),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testThermalSinglePassSummarizeMatchesExpectedFields() {
        let reading = Thermal.summarize([
            .init(name: "pACC MTR Temp Sensor0", temp: 44),
            .init(name: "eACC MTR Temp Sensor0", temp: 40),
            .init(name: "NAND CH0 temp", temp: 35),
            .init(name: "Battery gas gauge", temp: 31),
            .init(name: "SMC Tp00", temp: 46),
            .init(name: "SMC Tp01", temp: 50)
        ])
        XCTAssertEqual(reading.cpu, 48, accuracy: 0.001)
        XCTAssertEqual(reading.cpuSource, "SMC Apple Silicon avg")
        XCTAssertEqual(reading.cpuAverage, 42, accuracy: 0.001)
        XCTAssertEqual(reading.cpuPeak, 44, accuracy: 0.001)
        XCTAssertEqual(reading.hidCPUCandidateCount, 2)
        XCTAssertEqual(reading.peak, 50, accuracy: 0.001)
        XCTAssertEqual(reading.battery, 31)
        XCTAssertEqual(reading.storage, 35)
    }
}
