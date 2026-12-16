import GeraldineControl
import os
import XCTest
@testable import Geraldine

/// Stands in for macOS as measured on 27.2: a base theme, a one-off pick layered over Auto,
/// and an Auto that looks at day and night only when it is sent again. No test can reach the
/// Mac's real setting.
@MainActor
final class FakeMacAppearance {
    private(set) var isAutomatic = false
    private(set) var autoRequests = 0
    private(set) var writes = 0
    private var base = false
    private var oneOff: Bool?
    var isDark: Bool { oneOff ?? base }

    /// Asked off the main thread, like the real one.
    private let night = OSAllocatedUnfairLock(initialState: false)
    var isNight: Bool {
        get { night.withLock { $0 } }
        set { night.withLock { $0 = newValue } }
    }

    func pick(dark: Bool) {
        writes += 1
        if isAutomatic { oneOff = dark == base ? nil : dark } else { base = dark }
    }

    private func setAutomatic(_ automatic: Bool) {
        writes += 1
        isAutomatic = automatic
        if automatic {
            autoRequests += 1
            guard isNight != base else { return }
            base = isNight
        } else {
            base = isDark
        }
        oneOff = nil
    }

    func controller(isNight: (@Sendable () -> Bool)? = nil) -> SystemAppearanceController {
        SystemAppearanceController(backend: SystemAppearanceBackend(
            isDark: { self.isDark }, isAutomatic: { self.isAutomatic },
            setDark: { self.pick(dark: $0) }, setAutomatic: { self.setAutomatic($0) },
            isNight: isNight ?? { [night] in night.withLock { $0 } }
        ))
    }
}

@MainActor
final class SystemAppearanceTests: XCTestCase {
    func testEachChoiceSetsTheMac() {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        XCTAssertEqual(appearance.mode, .light)
        for (mode, dark) in [(SystemAppearanceMode.dark, true), (.auto, false), (.dark, true), (.light, false)] {
            appearance.select(mode)
            XCTAssertEqual(appearance.mode, mode)
            XCTAssertEqual(mac.isDark, dark)
            XCTAssertEqual(mac.isAutomatic, mode == .auto)
        }
    }

    func testAutoSwitchesOnTimeAndIsSentOncePerChange() async {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        appearance.select(.auto)
        await appearance.keepAutoOnTime()
        let sent = mac.autoRequests

        mac.isNight = true
        XCTAssertFalse(mac.isDark, "macOS alone is still waiting for an idle minute")
        for _ in 0..<5 { await appearance.keepAutoOnTime() }
        XCTAssertTrue(mac.isDark)
        XCTAssertEqual(mac.autoRequests, sent + 1, "Once at sunset, not once a minute")

        mac.isNight = false
        for _ in 0..<5 { await appearance.keepAutoOnTime() }
        XCTAssertFalse(mac.isDark)
        XCTAssertEqual(mac.autoRequests, sent + 2)
    }

    func testAOneOffPickLastsUntilTheNextChangeOrAnotherAuto() async {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        mac.isNight = true
        appearance.select(.auto)
        await appearance.keepAutoOnTime()
        mac.pick(dark: false) // Control Center at night; Auto stays on.
        await appearance.keepAutoOnTime()
        XCTAssertFalse(mac.isDark, "A minute check must not undo the pick")
        XCTAssertEqual(appearance.mode, .auto)
        appearance.select(.auto)
        XCTAssertTrue(mac.isDark, "Choosing Auto lands on tonight's theme")
    }

    func testLightAndDarkStayPutThroughTheNight() async {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        appearance.select(.light)
        await appearance.keepAutoOnTime()
        mac.isNight = true
        await appearance.keepAutoOnTime()
        XCTAssertFalse(mac.isDark)
        XCTAssertEqual(mac.autoRequests, 0)
    }

    func testPickingTheCurrentLightOrDarkWritesNothing() {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        appearance.select(.light)
        XCTAssertEqual(mac.writes, 0)
        appearance.select(.dark)
        appearance.select(.dark)
        XCTAssertEqual(mac.writes, 1)
    }

    func testAChoiceMadeDuringACheckWins() async {
        let mac = FakeMacAppearance(), asked = expectation(description: "asked"), answer = DispatchSemaphore(value: 0)
        let appearance = mac.controller(isNight: {
            XCTAssertFalse(Thread.isMainThread, "The lookup can take 30 ms")
            asked.fulfill()
            answer.wait()
            return true
        })
        appearance.select(.auto)
        let sent = mac.autoRequests
        let check = Task { await appearance.keepAutoOnTime() }
        await fulfillment(of: [asked], timeout: 5)
        appearance.select(.light) // The main thread is free while macOS is still answering.
        answer.signal()
        await check.value
        XCTAssertEqual(appearance.mode, .light)
        XCTAssertFalse(mac.isAutomatic)
        XCTAssertEqual(mac.autoRequests, sent, "The late answer must not turn Auto back on")
    }

    func testItChecksAtLaunchAndOnWakeUntilStopped() async throws {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        appearance.select(.auto)
        let sent = mac.autoRequests
        /// Wakes the app until `count` sends arrive, or for `tries` rounds.
        func wake(until count: Int, tries: Int = 300) async throws {
            for _ in 0..<tries where mac.autoRequests < count {
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        appearance.start()
        for _ in 0..<300 where mac.autoRequests == sent { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(mac.autoRequests, sent + 1, "Once at launch")
        mac.isNight = true
        try await wake(until: sent + 2)
        XCTAssertTrue(mac.isDark)
        appearance.stop()
        mac.isNight = false
        try await wake(until: sent + 3, tries: 10)
        XCTAssertEqual(mac.autoRequests, sent + 2, "Nothing after stopping")
    }

    func testOpeningGeraldineOnlyReads() {
        let appearance = SystemAppearanceController(backend: SystemAppearanceBackend(
            isDark: { true }, isAutomatic: { false },
            setDark: { _ in XCTFail("Wrote the theme") }, setAutomatic: { _ in XCTFail("Wrote Auto") },
            isNight: { false }
        ))
        appearance.start()
        appearance.refresh()
        appearance.stop()
        XCTAssertEqual(appearance.mode, .dark)
    }

    func testAMacThatRefusesIsReportedAsUnavailable() {
        let appearance = SystemAppearanceController(backend: nil)
        appearance.start()
        appearance.select(.dark)
        XCTAssertNil(appearance.mode)
        XCTAssertEqual(appearance.summary, "Not available on this macOS")
    }

    func testTerminalReadsAndSetsTheSameAppearance() async throws {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        func settings(_ arguments: String..., on appearance: SystemAppearanceController) async -> ControlResponse {
            await ControlHost(appearance: { appearance }).handle(ControlRequest(command: "settings", arguments: arguments))
        }
        let set = await settings("set", "systemAppearance", "dark", on: appearance)
        XCTAssertEqual(set.result?["previousValue"], .string("light"))
        XCTAssertEqual(set.result?["value"], .string("dark"))
        XCTAssertTrue(mac.isDark)

        mac.pick(dark: false) // System Settings
        let get = await settings("get", "systemAppearance", on: appearance)
        XCTAssertEqual(get.result?["value"], .string("light"))

        let invalid = await settings("set", "systemAppearance", "sepia", on: appearance)
        XCTAssertEqual(invalid.error?.code, .usage)
        XCTAssertFalse(mac.isDark)

        let unavailable = SystemAppearanceController(backend: nil)
        let unknown = await settings("get", "systemAppearance", on: unavailable)
        XCTAssertEqual(unknown.result?["value"], .null)
        let refused = await settings("set", "systemAppearance", "dark", on: unavailable)
        XCTAssertEqual(refused.error?.code, .failed)
    }

    func testSavedLayoutGainsTheTileAboveKeepAwakeAndNothingElseMoves() throws {
        let suite = "SystemAppearanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = [WidgetItem(.cpu, .medium), WidgetItem(.battery, .small), WidgetItem(.keepAwake, .large),
                     WidgetItem(.calendar, .large), WidgetItem(.network, .large)]
        defaults.set(try JSONEncoder().encode(saved), forKey: "geraldine.widgetLayout.v3")

        let layout = WidgetLayoutStore(defaults: defaults)
        XCTAssertEqual(Array(layout.items.prefix(6)),
                       saved.prefix(2) + [WidgetItem(.appearance, .medium)] + saved.dropFirst(2))
        XCTAssertEqual(layout.menuBarKind(hasBattery: true), .cpu)

        layout.setShown(.appearance, false)
        let reloaded = WidgetLayoutStore(defaults: defaults)
        XCTAssertEqual(reloaded.items, layout.items, "A hidden tile stays hidden, in place")
    }

    func testTerminalPagesMatchTheSidebar() {
        XCTAssertEqual(GeraldinePages.all, Module.allCases.map(\.rawValue))
    }
}
