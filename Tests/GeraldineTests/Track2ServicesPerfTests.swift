import Darwin
import Foundation
import XCTest
@testable import Geraldine

/// Contracts and timings for the native samplers and caches. Timings are
/// printed as `Track2 timing` lines for the record; assertions cover behavior.
/// Every fixture is synthetic and lives in a temporary folder.
final class Track2ServicesPerfTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Track2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Pure helpers

    func testHardwareNamesComeFromProductNameOrIdentifierFamily() {
        XCTAssertEqual(HardwareInfo.marketingName("MacBook Air (M2, 2022)"), "MacBook Air")
        XCTAssertEqual(HardwareInfo.marketingName("Mac mini (2023)"), "Mac mini")
        XCTAssertEqual(HardwareInfo.marketingName("iMac"), "iMac")
        XCTAssertNil(HardwareInfo.marketingName("  "))
        XCTAssertEqual(HardwareInfo.fallbackModelName(for: "MacBookPro16,1"), "MacBook Pro")
        XCTAssertEqual(HardwareInfo.fallbackModelName(for: "Macmini9,1"), "Mac mini")
        XCTAssertEqual(HardwareInfo.fallbackModelName(for: "Mac14,2"), "Mac")
        XCTAssertEqual(HardwareInfo.fallbackModelName(for: nil), "Mac")
        XCTAssertFalse(HardwareInfo.current.displayName.isEmpty)
    }

    func testProcessRowsMergeCPUAndMemoryLeaders() {
        let rows = ProcessSampler.parse("""
              1   0.0  0.1 /sbin/launchd
            200  55.5  1.0 /Applications/Editor.app/Contents/MacOS/Editor Helper
            300   0.1 30.0 /usr/libexec/hog
            400   9.0  0.2 worker
            junk line
            """)
        XCTAssertEqual(rows.map(\.id), [1, 200, 300, 400])
        XCTAssertEqual(rows[1].name, "Editor Helper")
        XCTAssertEqual(rows[1].applicationPath, "/Applications/Editor.app")

        let merged = Set(ProcessSampler.merge(rows: rows, limit: 1).map(\.id))
        XCTAssertEqual(merged, [200, 300], "the CPU leader and the memory leader both survive")
    }

    func testChargeHistoryAndEnergyParsers() {
        let log = """
        2026-12-01 10:00:00 +0800 Wake  Using BATT (Charge:80%)
        2026-12-01 10:30:00 +0800 Sleep Using AC (Charge:82%)
        2026-12-01 10:30:00 +0800 Notice nothing relevant
        """
        let samples = BatteryInfo.parseChargeHistory(log)
        XCTAssertEqual(samples.map(\.level), [0.8, 0.82])
        XCTAssertEqual(samples.map(\.onAC), [false, true])

        let top = """
        PID    POWER
        1      0.0
        PID    POWER
        77     12.5
        88     0.0
        99     3.25
        """
        let ranked = BatteryInfo.parseEnergyConsumers(top, limit: 6)
        XCTAssertEqual(ranked.map(\.pid), [77, 99], "only the second sample block, positive impact only")
        XCTAssertEqual(BatteryInfo.processName(Int(getpid())), ProcessInfo.processInfo.processName)
    }

    func testUSBDevicesFilterToAppleMobileDevicesOncePerSerial() {
        let devices = DeviceMonitor.iOSDevices(in: [
            ("Keyboard", "K1"),
            ("iPhone", "SERIAL1"),
            ("iPhone", "SERIAL1"),
            ("Vincent's iPad", nil)
        ])
        XCTAssertEqual(devices.map(\.id), ["ios:SERIAL1", "ios:Vincent's iPad"])
        XCTAssertTrue(devices.allSatisfy { $0.kind == .iosDevice && $0.detail == "Connected Via USB" })
    }

    func testStreamingSHA256MatchesShasum() throws {
        let file = root.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(FinderPowerToolsService.sha256Hex(of: file),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertNil(FinderPowerToolsService.sha256Hex(of: root.appendingPathComponent("missing")))
    }

    // MARK: - Process waits

    func testExitSignalWakesOnExitAndTimesOutWhileRunning() throws {
        let quick = Process()
        quick.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let quickExit = ProcessExitSignal(quick)
        try quick.run()
        XCTAssertTrue(quickExit.wait(until: Date().addingTimeInterval(5)))
        XCTAssertTrue(quickExit.wait(until: Date()), "stays signaled")

        let slow = Process()
        slow.executableURL = URL(fileURLWithPath: "/bin/sleep")
        slow.arguments = ["30"]
        let slowExit = ProcessExitSignal(slow)
        try slow.run()
        let started = ContinuousClock.now
        XCTAssertFalse(slowExit.wait(until: Date().addingTimeInterval(0.2)))
        AgentCLI.stop(slow, exit: slowExit, grace: 1)
        XCTAssertFalse(slow.isRunning)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testKqueueExitWaitReturnsPromptlyForExitedAndMissingProcesses() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.2"]
        try process.run()
        let started = ContinuousClock.now
        XCTAssertTrue(AgentCLI.waitForExit([process.processIdentifier], until: Date().addingTimeInterval(5)))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        process.waitUntilExit()
        XCTAssertTrue(AgentCLI.waitForExit([process.processIdentifier], until: Date().addingTimeInterval(1)))
    }

    // MARK: - Disk scan

    func testParallelScanMatchesSerialEnumerationAndSkipsPackages() throws {
        let fm = FileManager.default
        for folder in 0..<6 {
            let dir = root.appendingPathComponent("folder-\(folder)/nested", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in 0..<20 {
                try Data(repeating: UInt8(file), count: 1_000 + file).write(to: dir.appendingPathComponent("f\(file).bin"))
            }
        }
        let package = root.appendingPathComponent("Tool.app/Contents", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try Data(count: 50_000).write(to: package.appendingPathComponent("payload"))
        try Data(count: 10).write(to: root.appendingPathComponent("top.txt"))

        func reference(packages: Bool) -> (bytes: UInt64, items: Int) {
            var bytes: UInt64 = 0, items = 0
            let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey]
            let en = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                   options: packages ? [] : [.skipsPackageDescendants])!
            for case let url as URL in en {
                items += 1
                let v = try? url.resourceValues(forKeys: Set(keys))
                if v?.isRegularFile == true { bytes += UInt64(v?.totalFileAllocatedSize ?? 0) }
            }
            return (bytes, items)
        }

        for packages in [false, true] {
            var diagnostics = ScanDiagnostics()
            let clock = ContinuousClock()
            var bytes: UInt64 = 0
            let elapsed = clock.measure {
                bytes = DiskScan.size(of: root, includingPackageContents: packages, diagnostics: &diagnostics)
            }
            let expected = reference(packages: packages)
            XCTAssertEqual(bytes, expected.bytes)
            XCTAssertEqual(diagnostics.scannedItems, expected.items)
            XCTAssertTrue(diagnostics.skipped.isEmpty)
            print("Track2 timing DiskScan.size(packages: \(packages)) \(elapsed)")
        }

        var childDiagnostics = ScanDiagnostics()
        let children = DiskScan.children(of: root, diagnostics: &childDiagnostics)
        XCTAssertEqual(children.count, 8)
        // Each child is measured as its own root, so a package child counts its contents.
        XCTAssertEqual(children.reduce(0) { $0 + $1.size }, reference(packages: true).bytes)
        XCTAssertEqual(childDiagnostics.scannedItems, reference(packages: true).items)
    }

    func testScanStopsWhenItsTaskIsCancelled() async throws {
        for folder in 0..<4 {
            let dir = root.appendingPathComponent("f\(folder)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in 0..<50 { try Data(count: 10).write(to: dir.appendingPathComponent("\(file)")) }
        }
        let folder = root!
        let task = Task.detached { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            var diagnostics = ScanDiagnostics()
            _ = DiskScan.size(of: folder, diagnostics: &diagnostics)
            return diagnostics.scannedItems
        }
        let scanned = await task.value
        XCTAssertEqual(scanned, 0, "a cancelled task scans nothing")
    }

    // MARK: - History cache

    func testWarmHistoryReadReusesUnchangedFilesAndReparsesChangedOnes() throws {
        let projects = root.appendingPathComponent(".claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        func row(_ index: Int) -> String {
            #"{"type":"assistant","timestamp":"2026-12-01T00:00:\#(String(format: "%02d", index % 60))Z","requestId":"r\#(index)","message":{"id":"m\#(index)","model":"claude-test","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":2,"cache_creation_input_tokens":1}}}"#
        }
        for file in 0..<40 {
            let lines = (0..<250).map { row(file * 1_000 + $0) }.joined(separator: "\n") + "\n"
            try Data(lines.utf8).write(to: projects.appendingPathComponent("session-\(file).jsonl"))
        }
        let reader = AIHistoryReader(home: root, environment: [:])
        let identity = AIUsageIdentity(.claude)
        let clock = ContinuousClock()

        var cold: AIHistoryRead!
        let coldTime = try clock.measure { cold = try reader.read(identity) }
        var warm: AIHistoryRead!
        let warmTime = try clock.measure { warm = try reader.read(identity) }
        print("Track2 timing AIHistoryReader cold \(coldTime) warm \(warmTime) records \(cold.records.count)")
        XCTAssertEqual(cold.records.count, 10_000)
        XCTAssertEqual(warm.records.count, cold.records.count)
        XCTAssertEqual(warm.records.map(\.tokens), cold.records.map(\.tokens))
        XCTAssertNil(warm.notice)
        XCTAssertLessThan(warmTime, coldTime)

        let changed = projects.appendingPathComponent("session-0.jsonl")
        let handle = try FileHandle(forWritingTo: changed)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((row(999_999) + "\n").utf8))
        try handle.close()
        XCTAssertEqual(try reader.read(identity).records.count, 10_001, "an appended file is parsed again")

        try FileManager.default.removeItem(at: changed)
        XCTAssertEqual(try reader.read(identity).records.count, 9_750, "a deleted file drops out")
    }

    // MARK: - Live read-only timings

    func testNativeSamplerTimings() async throws {
        let clock = ContinuousClock()
        func time(_ label: String, runs: Int = 5, _ body: () -> Void) {
            var samples: [Duration] = []
            for _ in 0..<runs { samples.append(clock.measure(body)) }
            samples.sort()
            print("Track2 timing \(label) first \(samples.first!) median \(samples[samples.count / 2]) max \(samples.last!)")
        }

        time("HardwareInfo.detect") { XCTAssertFalse(HardwareInfo.detect().displayName.isEmpty) }
        print("Track2 hardware \(HardwareInfo.detect().displayName) \(HardwareInfo.detect().modelIdentifier ?? "-")")
        time("ProcessSampler.sample") { XCTAssertFalse(ProcessSampler.sample().isEmpty) }
        time("Thermal.read", runs: 10) { _ = Thermal.read() }
        time("BatteryInfo.detail") { _ = BatteryInfo.detail() }
        time("BatteryInfo.chargeHistory", runs: 3) { _ = BatteryInfo.chargeHistory() }
        // A large read-only system folder: the old serial walk against the parallel scan.
        let tree = URL(fileURLWithPath: "/System/Library/Frameworks")
        if FileManager.default.fileExists(atPath: tree.path) {
            _ = DiskScan.size(of: tree, includingPackageContents: true) // Warm the metadata cache for both.
            var serialBytes: UInt64 = 0
            let serial = clock.measure {
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
                let en = FileManager.default.enumerator(at: tree, includingPropertiesForKeys: Array(keys), options: [])!
                for case let url as URL in en {
                    let v = try? url.resourceValues(forKeys: keys)
                    if v?.isRegularFile == true {
                        serialBytes += UInt64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? v?.fileSize ?? 0)
                    }
                }
            }
            var parallelBytes: UInt64 = 0
            let parallel = clock.measure { parallelBytes = DiskScan.size(of: tree, includingPackageContents: true) }
            XCTAssertEqual(parallelBytes, serialBytes)
            print("Track2 timing DiskScan system tree serial \(serial) parallel \(parallel)")
        }
        var devices: [ConnectedDevice] = []
        let started = clock.now
        devices = await DeviceMonitor.scanAllDevices()
        print("Track2 timing DeviceMonitor.scanAllDevices \(clock.now - started) devices \(devices.count)")
    }
}
