import AppKit
import XCTest
@testable import Geraldine

/// A power cut, restart, or crash must not end a Keep Awake session. Only turning it off,
/// running out of time, or quitting Geraldine may.
@MainActor
final class KeepAwakeRestartTests: XCTestCase {
    private struct Launch {
        let controller: KeepAwakeController
        let assertions: AppReviewPowerAssertions
    }

    private let suite = "KeepAwakeRestartTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private var launches: [Launch] = []

    override func tearDown() async throws {
        launches.forEach { $0.controller.shutdown() }
        defaults.removePersistentDomain(forName: suite)
    }

    /// Every launch in a test shares the same preferences. An earlier one that was never shut
    /// down stands in for a Mac that lost power.
    private func launch(onBattery: Bool = false) -> Launch {
        let assertions = AppReviewPowerAssertions()
        let controller = KeepAwakeController(
            defaults: defaults,
            currentPowerSourceIsBattery: { onBattery },
            idleActivitySimulator: IdleActivitySimulationService(
                accessibilityAvailable: { true }, currentIdleDuration: { 0 },
                pulsePoster: { XCTFail("Unexpected activity pulse"); return false }
            ),
            createAssertion: assertions.create,
            releaseAssertion: assertions.release
        )
        let launch = Launch(controller: controller, assertions: assertions)
        launches.append(launch)
        return launch
    }

    func testTimedSessionComesBackAfterAPowerCutWithItsOwnEnd() throws {
        let before = launch().controller
        before.simulateIdleActivity = true
        before.activate(duration: 2 * 60 * 60)
        before.extend(by: 600)
        let end = try XCTUnwrap(before.activeUntil)

        let after = launch()
        XCTAssertFalse(after.controller.isActive)
        XCTAssertTrue(after.controller.resumeInterruptedSession(sessionIsOnConsole: true))

        XCTAssertTrue(after.controller.isActive)
        XCTAssertFalse(after.controller.isPaused)
        XCTAssertEqual(try XCTUnwrap(after.controller.activeUntil).timeIntervalSince(end), 0, accuracy: 0.001)
        XCTAssertEqual(after.controller.activeDuration ?? 0, 2 * 60 * 60 + 600, accuracy: 0.01)
        XCTAssertEqual(after.assertions.held.count, 2, "System and display sleep are both held again")
        XCTAssertEqual(after.controller.idleActivityPhase, .waiting, "Stay Active waits its normal delay")
    }

    func testIndefiniteSessionComesBackAfterEveryPowerCut() {
        launch().controller.activate(duration: 60)
        launches[0].controller.activate(duration: nil)

        for _ in 1...2 {
            let after = launch()
            XCTAssertTrue(after.controller.resumeInterruptedSession(sessionIsOnConsole: true))
            XCTAssertEqual(after.controller.statusLine, "On · Indefinitely")
            XCTAssertEqual(after.assertions.held.count, 2)
        }
    }

    func testRestartKeepsTheSessionAndStillReleasesTheMac() {
        let before = launch()
        before.controller.activate(duration: nil)
        before.controller.shutdown(keepingSession: true)
        XCTAssertFalse(before.controller.isActive)
        XCTAssertTrue(before.assertions.held.isEmpty)

        XCTAssertTrue(launch().controller.resumeInterruptedSession(sessionIsOnConsole: true))
    }

    func testTurningItOffRunningOutOfTimeAndQuittingAllEndTheSession() {
        let endings: [(name: String, end: (KeepAwakeController) -> Void)] = [
            ("turned off", { $0.deactivate() }),
            ("ran out of time", { $0.expireSession(ifCurrent: $0.expirationSessionToken) }),
            ("quit Geraldine", { $0.shutdown() })
        ]
        for ending in endings {
            let before = launch().controller
            before.activate(duration: 60 * 60)
            ending.end(before)

            let after = launch().controller
            XCTAssertFalse(after.resumeInterruptedSession(sessionIsOnConsole: true), ending.name)
            XCTAssertFalse(after.isActive, ending.name)
        }
    }

    func testSessionThatRanOutWhileTheMacWasOffStaysOff() {
        launch().controller.activate(duration: 60 * 60)

        let after = launch().controller
        XCTAssertFalse(after.resumeInterruptedSession(now: Date().addingTimeInterval(60 * 60), sessionIsOnConsole: true))
        XCTAssertFalse(after.isActive)
        XCTAssertFalse(launch().controller.resumeInterruptedSession(sessionIsOnConsole: true),
                       "The old session is dropped, not retried at every launch")
    }

    func testBatteryPolicyEndsTheSessionInsteadOfPostponingIt() {
        launch().controller.activate(duration: nil)
        defaults.set(true, forKey: "keepAwake.deactivateOnBattery")

        let onBattery = launch(onBattery: true)
        XCTAssertFalse(onBattery.controller.resumeInterruptedSession(sessionIsOnConsole: true))
        XCTAssertEqual(onBattery.controller.lastError, KeepAwakeController.batteryPolicyRefusalMessage)
        XCTAssertTrue(onBattery.assertions.held.isEmpty)

        XCTAssertFalse(launch().controller.resumeInterruptedSession(sessionIsOnConsole: true))
    }

    func testPauseWhenLockedAppliesOnlyWhileAwayFromTheConsole() {
        let before = launch().controller
        before.pauseWhenScreenLocked = true
        before.activate(duration: nil)

        let away = launch()
        XCTAssertTrue(away.controller.resumeInterruptedSession(sessionIsOnConsole: false))
        XCTAssertTrue(away.controller.isPaused)
        XCTAssertTrue(away.assertions.held.isEmpty, "A paused session holds no assertions")

        let back = launch()
        XCTAssertTrue(back.controller.resumeInterruptedSession(sessionIsOnConsole: true))
        XCTAssertFalse(back.controller.isPaused)
        XCTAssertEqual(back.assertions.held.count, 2)
    }

    func testSessionHandedOverByAnUpdateWins() {
        launch().controller.activate(duration: nil)
        let end = Date().addingTimeInterval(1_800)

        let after = launch().controller
        XCTAssertTrue(after.resume(KeepAwakeSessionHandoff(activeSince: Date(), activeUntil: end, wasPaused: false),
                                   sessionIsOnConsole: true))
        XCTAssertFalse(after.resumeInterruptedSession(sessionIsOnConsole: true))
        XCTAssertEqual(after.activeUntil, end)
    }

    func testUnreadableRecordIsIgnored() {
        for record in ["yes", ["since": "yesterday"], ["until": Date()]] as [Any] {
            defaults.set(record, forKey: "keepAwake.session")
            let after = launch().controller
            XCTAssertFalse(after.resumeInterruptedSession(sessionIsOnConsole: true), "\(record)")
            XCTAssertFalse(after.isActive)
        }
    }

    /// The delegate reads the reason from the event being handled, so each quit is sent for real.
    /// The test event ID keeps the test process from quitting.
    func testOnlyALogoutRestartOrShutdownCountsAsOne() throws {
        let eventClass = AEEventClass(kCoreEventClass), eventID = AEEventID(0x74657374)
        let manager = NSAppleEventManager.shared()
        manager.setEventHandler(self, andSelector: #selector(askToQuit(_:reply:)), forEventClass: eventClass, andEventID: eventID)
        defer { manager.removeEventHandler(forEventClass: eventClass, andEventID: eventID) }

        func countsAsOne(reason: Int?) throws -> Bool {
            let quit = NSAppleEventDescriptor(
                eventClass: eventClass, eventID: eventID, targetDescriptor: .currentProcess(),
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
            )
            // The same attribute and type loginwindow sends.
            if let reason {
                quit.setAttribute(NSAppleEventDescriptor(typeCode: OSType(reason)), forKeyword: AEKeyword(kAEQuitReason))
            }
            let asked = timesAskedToQuit
            _ = try quit.sendEvent(options: .noReply, timeout: 5)
            XCTAssertEqual(timesAskedToQuit, asked + 1)
            return appDelegate.isLogoutOrRestart
        }
        for reason in [kAEReallyLogOut, kAERestart, kAEShutDown] {
            XCTAssertTrue(try countsAsOne(reason: Int(reason)))
        }
        XCTAssertFalse(try countsAsOne(reason: nil), "A plain Quit gives no reason")
        XCTAssertFalse(try countsAsOne(reason: Int(kAEQuitAll)))

        XCTAssertTrue(try countsAsOne(reason: Int(kAERestart)))
        _ = appDelegate.applicationShouldTerminate(.shared)
        XCTAssertFalse(appDelegate.isLogoutOrRestart, "⌘Q comes without an event")
    }

    private let appDelegate = AppDelegate()
    private var timesAskedToQuit = 0

    @objc private func askToQuit(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        timesAskedToQuit += 1
        XCTAssertEqual(appDelegate.applicationShouldTerminate(.shared), .terminateNow)
    }
}
