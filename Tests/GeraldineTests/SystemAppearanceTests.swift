import GeraldineControl
import XCTest
@testable import Geraldine

/// Stands in for macOS as measured on 27.2: a base theme, a one-off pick layered over Auto,
/// and an Auto that looks at day and night only when it is sent again. No test can reach the
/// Mac's real setting.
@MainActor
final class FakeMacAppearance {
    var isNight = false
    private(set) var isAutomatic = false
    private(set) var autoRequests = 0
    private var base = false
    private var oneOff: Bool?
    var isDark: Bool { oneOff ?? base }

    func pick(dark: Bool) {
        if isAutomatic { oneOff = dark == base ? nil : dark } else { base = dark }
    }

    private func setAutomatic(_ automatic: Bool) {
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

    func controller() -> SystemAppearanceController {
        SystemAppearanceController(backend: SystemAppearanceBackend(
            isDark: { self.isDark }, isAutomatic: { self.isAutomatic },
            setDark: { self.pick(dark: $0) }, setAutomatic: { self.setAutomatic($0) },
            isNight: { self.isNight }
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

    func testAutoSwitchesOnTimeAndIsSentOncePerChange() {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        appearance.select(.auto)
        appearance.keepAutoOnTime()
        let sent = mac.autoRequests

        mac.isNight = true
        XCTAssertFalse(mac.isDark, "macOS alone is still waiting for an idle minute")
        for _ in 0..<5 { appearance.keepAutoOnTime() }
        XCTAssertTrue(mac.isDark)
        XCTAssertEqual(mac.autoRequests, sent + 1, "Once at sunset, not once a minute")

        mac.isNight = false
        for _ in 0..<5 { appearance.keepAutoOnTime() }
        XCTAssertFalse(mac.isDark)
        XCTAssertEqual(mac.autoRequests, sent + 2)
    }

    func testAOneOffPickLastsUntilTheNextChangeOrAnotherAuto() {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        mac.isNight = true
        appearance.select(.auto)
        appearance.keepAutoOnTime()
        mac.pick(dark: false) // Control Center at night; Auto stays on.
        appearance.keepAutoOnTime()
        XCTAssertFalse(mac.isDark, "A minute check must not undo the pick")
        XCTAssertEqual(appearance.mode, .auto)
        appearance.select(.auto)
        XCTAssertTrue(mac.isDark, "Choosing Auto lands on tonight's theme")
    }

    func testLightAndDarkStayPutThroughTheNight() {
        let mac = FakeMacAppearance(), appearance = mac.controller()
        appearance.select(.light)
        appearance.keepAutoOnTime()
        mac.isNight = true
        appearance.keepAutoOnTime()
        XCTAssertFalse(mac.isDark)
        XCTAssertEqual(mac.autoRequests, 0)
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
