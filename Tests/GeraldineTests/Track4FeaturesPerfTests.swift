import Foundation
import XCTest
@testable import Geraldine

final class Track4FeaturesPerfTests: XCTestCase {
    func testScanWorkKeepsInputOrderAndReportsAwaitedIndicesInOrder() async {
        let awaited = IndexRecorder()
        let outputs = await ScanWork.map(Array(0..<23), limit: 3, awaiting: { await awaited.record($0) }) { value in
            // Later inputs finish first, so completion order is the reverse of input order.
            usleep(useconds_t((23 - value) * 200))
            return value * 10
        }
        XCTAssertEqual(outputs, (0..<23).map { $0 * 10 })
        let indices = await awaited.indices
        XCTAssertEqual(indices, Array(0..<23))
    }

    func testScanWorkKeepsOptionalOutputsPositional() async {
        let outputs = await ScanWork.map([1, 2, 3, 4]) { $0.isMultiple(of: 2) ? $0 : nil }
        XCTAssertEqual(outputs, [nil, 2, nil, 4])
    }

    func testScanWorkChildrenObserveParentCancellation() async {
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await ScanWork.map(Array(0..<8), limit: 2) { _ in Task.isCancelled }
        }
        task.cancel()
        let observed = await task.value
        XCTAssertEqual(observed, Array(repeating: true, count: 8))
    }

    func testAbsorbMatchesOneSequentialPassIncludingTheSkipSampleCap() {
        let urls = (0..<40).map { URL(fileURLWithPath: "/tmp/track4/\($0)") }
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)

        var sequential = ScanDiagnostics()
        var parts = [ScanDiagnostics(), ScanDiagnostics(), ScanDiagnostics()]
        for (index, url) in urls.enumerated() {
            sequential.noteScanned()
            sequential.noteSkipped(url, error)
            let part = index < 12 ? 0 : (index < 31 ? 1 : 2)
            parts[part].noteScanned()
            parts[part].noteSkipped(url, error)
        }

        var merged = ScanDiagnostics()
        parts.forEach { merged.absorb($0) }
        XCTAssertEqual(merged.scannedItems, sequential.scannedItems)
        XCTAssertEqual(merged.skippedTotal, sequential.skippedTotal)
        XCTAssertEqual(merged.skipped, sequential.skipped)
        XCTAssertEqual(merged.skipped.count, 25)
    }

    @MainActor
    func testActivityGroupsAreRerankedWhenEachInputChanges() {
        let vm = ActivityViewModel()
        vm.consumers = [ProcUsage(id: 1, name: "Alpha", cpu: 1, mem: 9),
                        ProcUsage(id: 2, name: "Beta", cpu: 9, mem: 1)]
        XCTAssertEqual(vm.groups.map(\.name), ["Beta", "Alpha"])
        vm.sortByMemory = true
        XCTAssertEqual(vm.groups.map(\.name), ["Alpha", "Beta"])
        vm.query = "beta"
        XCTAssertEqual(vm.groups.map(\.name), ["Beta"])
        vm.query = ""
        XCTAssertEqual(vm.visibleGroups.count, 2)
    }

    func testSmartCareEvaluationKeepsEveryFlaggedAndClearFinding() {
        let flagged = SmartCareViewModel.evaluate(diskFraction: 0.99, memFraction: 0.99, diskTotal: 100,
                                                  diskFree: 1, extras: SmartCareScanExtras(junk: 3_000_000_000,
                                                                                           startupItems: 9))
        XCTAssertEqual(flagged.score, 100 - 18 - 8 - 8 - 8)
        XCTAssertEqual(flagged.findings.map(\.title).first, "Low On Disk Space")
        XCTAssertEqual(Set(flagged.findings.compactMap(\.actionTitle)),
                       ["Review Storage", "Review Cleanup", "Open Activity", "Review Startup"])
        XCTAssertEqual(flagged.findings.map(\.module), [.storage, .cleanup, .activity, .loginItems])
        XCTAssertEqual(flagged.findings.map(\.actionIcon), ["chart.pie.fill", "sparkles", "waveform.path.ecg", "power"])
        XCTAssertEqual(flagged.findings.map(\.confidence), [.high, .medium, .high, .medium])

        let clear = SmartCareViewModel.evaluate(diskFraction: 0.2, memFraction: 0.2, diskTotal: 100,
                                                diskFree: 80, extras: SmartCareScanExtras(junk: 0, startupItems: 2))
        XCTAssertEqual(clear.score, 100)
        XCTAssertEqual(clear.findings.map(\.title),
                       ["Plenty Of Disk Space", "Little Junk To Clean", "Memory Looks Healthy", "Startup Is Lean"])
        XCTAssertTrue(clear.findings.allSatisfy { $0.module == nil && $0.actionTitle == nil && $0.severity == .good })

        let unknownDisk = SmartCareViewModel.evaluate(diskFraction: 0, memFraction: 0.2, diskTotal: 0, diskFree: 0,
                                                      extras: SmartCareScanExtras(junk: 0, startupItems: 0))
        XCTAssertEqual(unknownDisk.findings.first?.title, "Disk Capacity Was Not Available")
        XCTAssertEqual(unknownDisk.findings.first?.confidence, .limited)
    }
}

private actor IndexRecorder {
    private(set) var indices: [Int] = []
    func record(_ index: Int) { indices.append(index) }
}
