import AppKit
import Foundation
import GeraldineControl
import ServiceManagement
import XCTest
@testable import Geraldine

// MARK: - Helper event runner

final class EarlyLoginAgentTests: XCTestCase {
    private let bundledHelper = URL(fileURLWithPath: "/Applications/Geraldine.app/Contents/Helpers/geraldine")
    private let bundledApp = URL(fileURLWithPath: "/Applications/Geraldine.app", isDirectory: true)
    private let defaultMeta = EarlyLoginAgent.BundleMetadata(
        bundleIdentifier: "com.vincent.geraldine",
        executableName: "Geraldine"
    )

    func testMatchesInvocationAcceptsOnlyExactInternalArgument() {
        XCTAssertTrue(EarlyLoginAgent.matchesInvocation(["geraldine", EarlyLoginAgent.internalArgument]))
        XCTAssertTrue(EarlyLoginAgent.matchesInvocation(["Contents/Helpers/geraldine", EarlyLoginAgent.internalArgument]))
        XCTAssertFalse(EarlyLoginAgent.matchesInvocation(["geraldine"]))
        XCTAssertFalse(EarlyLoginAgent.matchesInvocation(["geraldine", "status"]))
        XCTAssertFalse(EarlyLoginAgent.matchesInvocation(["geraldine", EarlyLoginAgent.internalArgument, "--help"]))
        XCTAssertFalse(EarlyLoginAgent.matchesInvocation(["geraldine", "--json", EarlyLoginAgent.internalArgument]))
    }

    func testInternalArgumentIsHiddenFromHelpAndCommandCatalog() {
        XCTAssertNil(CommandCatalog.command(named: EarlyLoginAgent.internalArgument))
        XCTAssertFalse(CommandCatalog.commands.contains { $0.name == EarlyLoginAgent.internalArgument })

        final class Capture: @unchecked Sendable {
            var out = ""
            var err = ""
            var io: CommandLineIO { CommandLineIO(out: { self.out += $0 }, err: { self.err += $0 }, isTTY: false) }
        }
        let dependencies = CommandLineDependencies(
            send: { _, _, _ in XCTFail("Unexpected socket call"); throw ControlClientError.unavailable(ENOENT) },
            isAppRunning: { false },
            launchApp: { _ in XCTFail("Unexpected launch") },
            openURL: { _, _ in XCTFail("Unexpected URL") },
            executableURL: { nil },
            sleep: { _ in XCTFail("Unexpected sleep") }
        )

        let help = Capture()
        XCTAssertEqual(GeraldineCommandLine.run(arguments: ["geraldine", "--help"], environment: [:], io: help.io, dependencies: dependencies), 0)
        XCTAssertFalse(help.out.contains(EarlyLoginAgent.internalArgument))

        let topic = Capture()
        XCTAssertEqual(GeraldineCommandLine.run(arguments: ["geraldine", "help", EarlyLoginAgent.internalArgument], environment: [:], io: topic.io, dependencies: dependencies), 2)

        let unknown = Capture()
        XCTAssertEqual(GeraldineCommandLine.run(arguments: ["geraldine", "--json", EarlyLoginAgent.internalArgument], environment: [:], io: unknown.io, dependencies: dependencies), 2)
    }

    func testLabelAndPlistNameDeriveFromBundleIdentifier() {
        XCTAssertEqual(EarlyLoginAgent.agentLabel(forBundleIdentifier: "com.vincent.geraldine"), "com.vincent.geraldine.early-login")
        XCTAssertEqual(EarlyLoginAgent.agentPlistName(forBundleIdentifier: "com.vincent.geraldine"), "com.vincent.geraldine.early-login.plist")
        XCTAssertEqual(EarlyLoginAgent.agentLabel(forBundleIdentifier: "com.vincent.geraldine.updatetest"), "com.vincent.geraldine.updatetest.early-login")
    }

    func testIsLaunchdManagedRejectsManualRunsAndAcceptsMatchingJob() {
        let label = "com.vincent.geraldine.early-login"
        XCTAssertTrue(EarlyLoginAgent.isLaunchdManaged(expectedLabel: label, parentPID: 1, environment: ["XPC_SERVICE_NAME": label]))
        XCTAssertFalse(EarlyLoginAgent.isLaunchdManaged(expectedLabel: label, parentPID: 500, environment: ["XPC_SERVICE_NAME": label]))
        XCTAssertFalse(EarlyLoginAgent.isLaunchdManaged(expectedLabel: label, parentPID: 1, environment: [:]))
        XCTAssertFalse(EarlyLoginAgent.isLaunchdManaged(expectedLabel: label, parentPID: 1, environment: ["XPC_SERVICE_NAME": "0"]))
        XCTAssertFalse(EarlyLoginAgent.isLaunchdManaged(expectedLabel: label, parentPID: 1, environment: ["XPC_SERVICE_NAME": "application.com.apple.Terminal.123"]))
        XCTAssertFalse(EarlyLoginAgent.isLaunchdManaged(expectedLabel: label, parentPID: 1, environment: ["XPC_SERVICE_NAME": "com.example.other"]))
    }

    func testManualRunExitsImmediatelyWithoutConsumingOrOpening() {
        var consumed = 0
        var opened = 0
        let outcome = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
            executableURL: { self.bundledHelper },
            bundleMetadata: { _ in self.defaultMeta },
            isLaunchdManaged: { expected in
                XCTAssertEqual(expected, "com.vincent.geraldine.early-login")
                return false
            },
            consumeEvent: { consumed += 1; return EarlyLoginAgent.eventName },
            loginInitiatedUID: { 501 },
            currentUID: { 501 },
            isAppRunning: { _ in false },
            openAsLoginItem: { _ in opened += 1; return true }
        ))
        XCTAssertEqual(outcome, .notLaunchdManaged)
        XCTAssertEqual(consumed, 0)
        XCTAssertEqual(opened, 0)
    }

    func testLaunchdRunWithoutEventExitsWithoutOpening() {
        var consumed = 0
        var opened = 0
        let outcome = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
            executableURL: { self.bundledHelper },
            bundleMetadata: { _ in self.defaultMeta },
            isLaunchdManaged: { _ in true },
            consumeEvent: { consumed += 1; return nil },
            loginInitiatedUID: { 501 },
            currentUID: { 501 },
            isAppRunning: { _ in false },
            openAsLoginItem: { _ in opened += 1; return true }
        ))
        XCTAssertEqual(outcome, .noEvent)
        XCTAssertEqual(consumed, 1)
        XCTAssertEqual(opened, 0)
    }

    func testOtherUserOrMissingLoginUIDConsumesEventAndDoesNotOpen() {
        for loginUID in [Optional<UInt64>.none, 0, 502] {
            var consumed = 0
            var opened = 0
            let outcome = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
                executableURL: { self.bundledHelper },
                bundleMetadata: { _ in self.defaultMeta },
                isLaunchdManaged: { _ in true },
                consumeEvent: { consumed += 1; return EarlyLoginAgent.eventName },
                loginInitiatedUID: { loginUID },
                currentUID: { 501 },
                isAppRunning: { _ in false },
                openAsLoginItem: { _ in opened += 1; return true }
            ))
            XCTAssertEqual(outcome, .otherUserLogin, "loginUID=\(String(describing: loginUID))")
            XCTAssertEqual(consumed, 1)
            XCTAssertEqual(opened, 0)
        }
    }

    func testAlreadyRunningConsumesEventAndDoesNotOpen() {
        var consumed = 0
        var opened = 0
        var queriedName: String?
        let outcome = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
            executableURL: { self.bundledHelper },
            bundleMetadata: { _ in self.defaultMeta },
            isLaunchdManaged: { _ in true },
            consumeEvent: { consumed += 1; return EarlyLoginAgent.eventName },
            loginInitiatedUID: { 501 },
            currentUID: { 501 },
            isAppRunning: { queriedName = $0; return true },
            openAsLoginItem: { _ in opened += 1; return true }
        ))
        XCTAssertEqual(outcome, .alreadyRunning)
        XCTAssertEqual(queriedName, "Geraldine")
        XCTAssertEqual(consumed, 1)
        XCTAssertEqual(opened, 0)
    }

    func testOwnLoginWhenNotRunningConsumesEventAndOpensContainingBundle() {
        let relocatedHelper = URL(fileURLWithPath: "/Users/example/Apps/Geraldine.app/Contents/Helpers/geraldine")
        let relocatedApp = URL(fileURLWithPath: "/Users/example/Apps/Geraldine.app", isDirectory: true)
        var events: [String] = []
        var openedURL: URL?
        let outcome = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
            executableURL: { relocatedHelper },
            bundleMetadata: { url in
                XCTAssertEqual(url, relocatedApp)
                return self.defaultMeta
            },
            isLaunchdManaged: { expected in
                XCTAssertEqual(expected, "com.vincent.geraldine.early-login")
                return true
            },
            consumeEvent: { events.append("consume"); return EarlyLoginAgent.eventName },
            loginInitiatedUID: { events.append("uid"); return 501 },
            currentUID: { 501 },
            isAppRunning: { _ in events.append("running"); return false },
            openAsLoginItem: { url in events.append("open"); openedURL = url; return true }
        ))
        XCTAssertEqual(outcome, .opened(relocatedApp))
        XCTAssertEqual(openedURL, relocatedApp)
        XCTAssertEqual(events, ["consume", "uid", "running", "open"])
    }

    func testUnbundledHelperAndUnexpectedEventDoNotOpenApp() {
        var opened = 0
        let unbundled = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
            executableURL: { URL(fileURLWithPath: "/usr/local/bin/geraldine") },
            bundleMetadata: { _ in self.defaultMeta },
            isLaunchdManaged: { _ in true },
            consumeEvent: { XCTFail("Unbundled helper should exit before XPC"); return nil },
            loginInitiatedUID: { 501 },
            currentUID: { 501 },
            isAppRunning: { _ in false },
            openAsLoginItem: { _ in opened += 1; return true }
        ))
        XCTAssertEqual(unbundled, .unbundled)

        let unexpected = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
            executableURL: { self.bundledHelper },
            bundleMetadata: { _ in self.defaultMeta },
            isLaunchdManaged: { _ in true },
            consumeEvent: { "somethingElse" },
            loginInitiatedUID: { 501 },
            currentUID: { 501 },
            isAppRunning: { _ in false },
            openAsLoginItem: { _ in opened += 1; return true }
        ))
        XCTAssertEqual(unexpected, .unexpectedEvent("somethingElse"))
        XCTAssertEqual(opened, 0)
    }

    func testBuiltHelperExitsAtOnceWhenInvokedByHandWithInternalArgument() throws {
        guard let binary = ProcessInfo.processInfo.environment["GERALDINE_CLI_BINARY"],
              FileManager.default.isExecutableFile(atPath: binary) else {
            throw XCTSkip("Set GERALDINE_CLI_BINARY to the built geraldine executable.")
        }
        let process = Process()
        let out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [EarlyLoginAgent.internalArgument]
        process.standardOutput = out
        process.standardError = err
        let start = Date()
        try process.run()
        process.waitUntilExit()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertLessThan(elapsed, 2.0)
        XCTAssertTrue(out.fileHandleForReading.readDataToEndOfFile().isEmpty)
        XCTAssertTrue(err.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }
}

// MARK: - LaunchAtLogin coordinator

final class LaunchAtLoginCoordinatorTests: XCTestCase {
    private final class FakeService: @unchecked Sendable {
        private let lock = NSLock()
        var currentStatus: SMAppService.Status
        var registerError: Error?
        var unregisterError: Error?
        private(set) var registerCalls = 0
        private(set) var unregisterCalls = 0

        init(status: SMAppService.Status = .notRegistered) { currentStatus = status }

        var backend: LoginServiceBackend {
            LoginServiceBackend(
                status: { self.lock.withLock { self.currentStatus } },
                register: {
                    try self.lock.withLock {
                        self.registerCalls += 1
                        if let error = self.registerError { throw error }
                        self.currentStatus = .enabled
                    }
                },
                unregister: {
                    try self.lock.withLock {
                        self.unregisterCalls += 1
                        if let error = self.unregisterError { throw error }
                        self.currentStatus = .notRegistered
                    }
                }
            )
        }
    }

    private struct FakeError: Error {}

    func testSetEnabledAndDisabledRegisterAndUnregisterBothServicesTogether() {
        let main = FakeService(status: .notRegistered)
        let agent = FakeService(status: .notRegistered)
        let coordinator = LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: agent.backend)

        XCTAssertTrue(coordinator.set(true))
        XCTAssertEqual(main.currentStatus, .enabled)
        XCTAssertEqual(agent.currentStatus, .enabled)
        XCTAssertEqual(main.registerCalls, 1)
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(coordinator.cache.snapshot()?.enabled, true)

        XCTAssertTrue(coordinator.set(false))
        XCTAssertEqual(main.currentStatus, .notRegistered)
        XCTAssertEqual(agent.currentStatus, .notRegistered)
        XCTAssertEqual(main.unregisterCalls, 1)
        XCTAssertEqual(agent.unregisterCalls, 1)
        XCTAssertEqual(coordinator.cache.snapshot()?.enabled, false)
    }

    func testMainAppRegisterFailureDoesNotRegisterEarlyAgent() {
        let main = FakeService(status: .notRegistered)
        main.registerError = FakeError()
        let agent = FakeService(status: .notRegistered)
        let coordinator = LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: agent.backend)

        XCTAssertFalse(coordinator.set(true))
        XCTAssertEqual(agent.registerCalls, 0)
        XCTAssertEqual(agent.currentStatus, .notRegistered)
    }

    func testSetEnabledSucceedsAndKeepsLoginItemWhenEarlyAgentRequiresApprovalOrFails() {
        let mainA = FakeService(status: .notRegistered)
        let deniedAgent = FakeService(status: .requiresApproval)
        let coordinatorA = LaunchAtLoginCoordinator(mainApp: mainA.backend, earlyAgent: deniedAgent.backend)

        XCTAssertTrue(coordinatorA.set(true))
        XCTAssertEqual(mainA.currentStatus, .enabled)
        XCTAssertEqual(deniedAgent.registerCalls, 0, "Must never override requiresApproval")

        let mainB = FakeService(status: .notRegistered)
        let failingAgent = FakeService(status: .notRegistered)
        failingAgent.registerError = FakeError()
        let coordinatorB = LaunchAtLoginCoordinator(mainApp: mainB.backend, earlyAgent: failingAgent.backend)

        XCTAssertTrue(coordinatorB.set(true))
        XCTAssertEqual(mainB.currentStatus, .enabled)
        XCTAssertEqual(failingAgent.registerCalls, 1)
    }

    func testSetDisabledStillUnregistersEarlyAgentIfLoginItemWasRemovedInSystemSettings() {
        let main = FakeService(status: .notRegistered)
        let agent = FakeService(status: .enabled)
        let coordinator = LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: agent.backend)

        XCTAssertTrue(coordinator.set(false))
        XCTAssertEqual(main.unregisterCalls, 0)
        XCTAssertEqual(agent.unregisterCalls, 1)
        XCTAssertEqual(agent.currentStatus, .notRegistered)
    }

    func testExistingInstallMigrationRegistersEarlyAgentOnceAndNeverOverridesRequiresApproval() {
        let main = FakeService(status: .enabled)
        let agent = FakeService(status: .notRegistered)
        let coordinator = LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: agent.backend)

        coordinator.reconcileEarlyLoginAgent()
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(agent.currentStatus, .enabled)

        // Second launch must not re-register an already enabled agent.
        coordinator.reconcileEarlyLoginAgent()
        XCTAssertEqual(agent.registerCalls, 1)

        // If the user switches the agent off in System Settings, never override it.
        agent.currentStatus = .requiresApproval
        coordinator.reconcileEarlyLoginAgent()
        XCTAssertEqual(agent.registerCalls, 1)
        XCTAssertEqual(agent.unregisterCalls, 0)
        XCTAssertEqual(agent.currentStatus, .requiresApproval)
    }

    func testReconcileUnregistersEarlyAgentWhenLoginItemWasRemovedInSystemSettings() {
        let main = FakeService(status: .notRegistered)
        let agent = FakeService(status: .enabled)
        let coordinator = LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: agent.backend)

        coordinator.reconcileEarlyLoginAgent()
        XCTAssertEqual(agent.unregisterCalls, 1)
        XCTAssertEqual(agent.currentStatus, .notRegistered)
        XCTAssertEqual(agent.registerCalls, 0)
    }

    func testSetDisabledUnregistersRequiresApprovalAgentAndHandlesMissingAgent() {
        let main = FakeService(status: .enabled)
        let deniedAgent = FakeService(status: .requiresApproval)
        let coordinator = LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: deniedAgent.backend)

        XCTAssertTrue(coordinator.set(false))
        XCTAssertEqual(main.unregisterCalls, 1)
        XCTAssertEqual(deniedAgent.unregisterCalls, 1)
        XCTAssertEqual(deniedAgent.currentStatus, .notRegistered)

        let mainOnly = FakeService(status: .enabled)
        let fallbackCoordinator = LaunchAtLoginCoordinator(mainApp: mainOnly.backend, earlyAgent: nil)
        fallbackCoordinator.reconcileEarlyLoginAgent()
        XCTAssertTrue(fallbackCoordinator.set(false))
        XCTAssertEqual(mainOnly.unregisterCalls, 1)
    }

    func testEarlyLoginAgentPlistNameDerivesFromBundleIDAndRequiresFileOnDisk() throws {
        let base = ProcessInfo.processInfo.environment["GERALDINE_CONTROL_TEST_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("bundle-fixture-\(UUID().uuidString)", isDirectory: true)
        let app = root.appendingPathComponent("Geraldine.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let agents = contents.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.geraldine-lane",
            "CFBundleName": "Geraldine",
            "CFBundlePackageType": "APPL"
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))

        XCTAssertNil(LaunchAtLogin.earlyLoginAgentPlistName(in: bundle))

        let plistURL = agents.appendingPathComponent("com.example.geraldine-lane.early-login.plist")
        try Data("<plist version=\"1.0\"><dict/></plist>".utf8).write(to: plistURL)
        XCTAssertEqual(LaunchAtLogin.earlyLoginAgentPlistName(in: bundle), "com.example.geraldine-lane.early-login.plist")
    }
}

// MARK: - AppDelegate login-item launch & reopen policy

@MainActor
final class EarlyLoginAppDelegateTests: XCTestCase {
    private let appDelegate = AppDelegate()
    private var reopenResult: Bool?
    private var reopenCalls = 0

    private func makeAppleEvent(
        eventID: AEEventID,
        propData: NSAppleEventDescriptor?
    ) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: eventID,
            targetDescriptor: .currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        if let propData {
            event.setParam(propData, forKeyword: AEKeyword(keyAEPropData))
        }
        return event
    }

    func testLoginItemAppleEventDetectionMatchesLgitParam() {
        let typeLgit = NSAppleEventDescriptor(typeCode: OSType(keyAELaunchedAsLogInItem))
        let enumLgit = NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem))
        let other = NSAppleEventDescriptor(typeCode: OSType(kAERestart))

        XCTAssertTrue(AppDelegate.isLoginItemAppleEvent(makeAppleEvent(eventID: AEEventID(kAEOpenApplication), propData: typeLgit)))
        XCTAssertTrue(AppDelegate.isLoginItemAppleEvent(makeAppleEvent(eventID: AEEventID(kAEReopenApplication), propData: typeLgit)))
        XCTAssertTrue(AppDelegate.isLoginItemAppleEvent(makeAppleEvent(eventID: AEEventID(kAEOpenApplication), propData: enumLgit)))
        XCTAssertFalse(AppDelegate.isLoginItemAppleEvent(makeAppleEvent(eventID: AEEventID(kAEOpenApplication), propData: nil)))
        XCTAssertFalse(AppDelegate.isLoginItemAppleEvent(makeAppleEvent(eventID: AEEventID(kAEReopenApplication), propData: other)))
        XCTAssertFalse(AppDelegate.isLoginItemAppleEvent(nil))
    }

    func testLoginItemReopenDoesNotRevealWindowOrActivate() throws {
        let eventClass = AEEventClass(kCoreEventClass)
        let testEventID = AEEventID(0x72706C67) // 'rplg'
        let manager = NSAppleEventManager.shared()
        manager.setEventHandler(self, andSelector: #selector(handleTestReopen(_:reply:)), forEventClass: eventClass, andEventID: testEventID)
        defer { manager.removeEventHandler(forEventClass: eventClass, andEventID: testEventID) }

        let reopen = makeAppleEvent(
            eventID: testEventID,
            propData: NSAppleEventDescriptor(typeCode: OSType(keyAELaunchedAsLogInItem))
        )
        _ = try reopen.sendEvent(options: .noReply, timeout: 5)
        XCTAssertEqual(reopenCalls, 1)
        XCTAssertEqual(reopenResult, false)
    }

    @objc private func handleTestReopen(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        reopenCalls += 1
        reopenResult = appDelegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false)
    }

    func testDisabledLoginLaunchAbortsUnregistersAgentAndLeavesSavedKeepAwakeSessionUntouched() throws {
        let suite = "EarlyLoginAppDelegateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let savedSince = Date(timeIntervalSince1970: 1_700_000_000)
        let savedUntil = savedSince.addingTimeInterval(3_600)
        defaults.set(["since": savedSince, "until": savedUntil], forKey: "keepAwake.session")

        let assertions = AppReviewPowerAssertions()
        let keepAwake = KeepAwakeController(
            defaults: defaults,
            currentPowerSourceIsBattery: { false },
            idleActivitySimulator: IdleActivitySimulationService(
                accessibilityAvailable: { false }, currentIdleDuration: { 0 },
                pulsePoster: { XCTFail("Unexpected pulse"); return false }
            ),
            createAssertion: assertions.create,
            releaseAssertion: assertions.release
        )

        let delegate = AppDelegate()
        let lgitEvent = makeAppleEvent(
            eventID: AEEventID(kAEOpenApplication),
            propData: NSAppleEventDescriptor(typeCode: OSType(keyAELaunchedAsLogInItem))
        )
        var unregistered = 0
        XCTAssertTrue(delegate.shouldAbortDisabledLoginLaunch(
            event: lgitEvent,
            isLaunchAtLoginEnabled: { false },
            unregisterEarlyAgent: { unregistered += 1 }
        ))
        XCTAssertEqual(unregistered, 1)
        XCTAssertTrue(delegate.preservesKeepAwakeSessionOnTerminate)

        // Simulating the terminate path preserves the saved session untouched.
        keepAwake.shutdown(keepingSession: delegate.preservesKeepAwakeSessionOnTerminate)
        let after = try XCTUnwrap(defaults.dictionary(forKey: "keepAwake.session") as? [String: Date])
        XCTAssertEqual(after["since"], savedSince)
        XCTAssertEqual(after["until"], savedUntil)
        XCTAssertTrue(assertions.held.isEmpty)
    }

    func testEnabledLoginLaunchAndNormalLaunchDoNotAbort() {
        let lgitEvent = makeAppleEvent(
            eventID: AEEventID(kAEOpenApplication),
            propData: NSAppleEventDescriptor(typeCode: OSType(keyAELaunchedAsLogInItem))
        )
        let delegateA = AppDelegate()
        var unregistered = 0
        XCTAssertFalse(delegateA.shouldAbortDisabledLoginLaunch(
            event: lgitEvent,
            isLaunchAtLoginEnabled: { true },
            unregisterEarlyAgent: { unregistered += 1 }
        ))
        XCTAssertEqual(unregistered, 0)
        XCTAssertFalse(delegateA.preservesKeepAwakeSessionOnTerminate)

        let normalEvent = makeAppleEvent(eventID: AEEventID(kAEOpenApplication), propData: nil)
        let delegateB = AppDelegate()
        XCTAssertFalse(delegateB.shouldAbortDisabledLoginLaunch(
            event: normalEvent,
            isLaunchAtLoginEnabled: { XCTFail("Normal launch should not block on LaunchAtLogin check"); return false },
            unregisterEarlyAgent: { XCTFail("Normal launch should not unregister") }
        ))
        XCTAssertFalse(delegateB.preservesKeepAwakeSessionOnTerminate)
    }

    func testMainWindowRevealPolicyHidesLoginLaunchWindowInEveryAppShape() {
        for shape in AppShape.allCases {
            XCTAssertTrue(
                MainWindowRevealPolicy.shouldHideRestoredWindow(shape: shape, userRequested: false, launchedAsLoginItem: true),
                "\(shape) should not reveal window on login-item launch"
            )
            XCTAssertFalse(
                MainWindowRevealPolicy.shouldHideRestoredWindow(shape: shape, userRequested: true, launchedAsLoginItem: true),
                "\(shape) should reveal window once user asks"
            )
        }
    }
}

// MARK: - Deferred startup work before Keep Awake

@MainActor
final class StartupOrderTests: XCTestCase {
    private struct EmptyHistoryStore: MonitorHistoryStoring {
        func load() -> MonitorHistorySnapshot? { nil }
        func save(_ snapshot: MonitorHistorySnapshot) throws { XCTFail("Unexpected history write") }
    }

    func testSystemMonitorDefersInitialRefreshUntilExplicitlyCalled() throws {
        let suite = "StartupOrderTests.SystemMonitor.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let monitor = SystemMonitor(
            defaults: defaults,
            historyStore: EmptyHistoryStore(),
            performInitialRefresh: false,
            readDisplaysAsleep: { false },
            screenSleepNotificationCenter: NotificationCenter()
        )
        XCTAssertNil(monitor.lastRefreshAt)
        monitor.refresh()
        XCTAssertNotNil(monitor.lastRefreshAt)
    }

    func testNetworkMonitorDoesNotProbeWiFiOrLocationInInit() {
        let network = NetworkMonitor()
        XCTAssertEqual(network.nameAccess, .undetermined)
        XCTAssertNil(network.ssid)
        XCTAssertNil(network.rssi)
        XCTAssertNil(network.linkRateMbps)
        XCTAssertFalse(network.locationAuthorized)
    }

    func testPowerToolsControllerDefersPermissionProbesUntilStart() throws {
        let suite = "StartupOrderTests.PowerTools.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = PowerToolsController(defaults: defaults)
        XCTAssertFalse(controller.accessibilityTrusted)
        XCTAssertFalse(controller.screenRecordingTrusted)
    }
}
