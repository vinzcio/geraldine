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

        init(status: SMAppService.Status) { currentStatus = status }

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

    /// Both services as macOS reports them before Geraldine ever registered anything.
    private func makeNew() -> (main: FakeService, agent: FakeService, coordinator: LaunchAtLoginCoordinator) {
        make(main: .notFound, agent: .notFound)
    }

    private func make(
        main: SMAppService.Status, agent: SMAppService.Status
    ) -> (main: FakeService, agent: FakeService, coordinator: LaunchAtLoginCoordinator) {
        let main = FakeService(status: main), agent = FakeService(status: agent)
        return (main, agent, LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: agent.backend))
    }

    func testTurningLaunchAtLoginOnAndOffMovesBothServicesTogether() {
        let (main, agent, coordinator) = makeNew()

        XCTAssertTrue(coordinator.set(true))
        XCTAssertEqual([main.currentStatus, agent.currentStatus], [.enabled, .enabled])
        XCTAssertEqual(coordinator.cache.snapshot()?.enabled, true)

        XCTAssertTrue(coordinator.set(false))
        XCTAssertEqual([main.currentStatus, agent.currentStatus], [.notRegistered, .notRegistered])
        XCTAssertEqual(coordinator.cache.snapshot()?.enabled, false)

        XCTAssertTrue(coordinator.set(true))
        XCTAssertEqual([main.currentStatus, agent.currentStatus], [.enabled, .enabled])
    }

    func testTheLoginItemAloneDecidesWhetherTheChangeWorked() {
        let refused = makeNew()
        refused.main.registerError = FakeError()
        XCTAssertFalse(refused.coordinator.set(true))
        XCTAssertEqual(refused.agent.registerCalls, 0)

        let agentFails = makeNew()
        agentFails.agent.registerError = FakeError()
        XCTAssertTrue(agentFails.coordinator.set(true))
        XCTAssertEqual(agentFails.main.currentStatus, .enabled)
        XCTAssertEqual(agentFails.agent.registerCalls, 1)

        let agentStays = make(main: .enabled, agent: .enabled)
        agentStays.agent.unregisterError = FakeError()
        XCTAssertTrue(agentStays.coordinator.set(false))
        XCTAssertEqual(agentStays.main.currentStatus, .notRegistered)
    }

    func testAgentSwitchedOffInSystemSettingsStaysOff() {
        let (main, agent, coordinator) = make(main: .enabled, agent: .requiresApproval)

        XCTAssertFalse(coordinator.syncAgent())
        XCTAssertTrue(coordinator.set(true))
        XCTAssertEqual(agent.currentStatus, .requiresApproval)
        XCTAssertEqual(agent.registerCalls, 0)

        XCTAssertTrue(coordinator.set(false))
        XCTAssertEqual([main.currentStatus, agent.currentStatus], [.notRegistered, .notRegistered])
    }

    func testLaunchRegistersTheAgentOnceForInstallsThatPredateIt() {
        for neverRegistered in [SMAppService.Status.notFound, .notRegistered] {
            let (_, agent, coordinator) = make(main: .enabled, agent: neverRegistered)
            XCTAssertFalse(coordinator.syncAgent())
            XCTAssertFalse(coordinator.syncAgent())
            XCTAssertEqual(agent.currentStatus, .enabled)
            XCTAssertEqual(agent.registerCalls, 1)
        }
    }

    /// Only an agent that was still on can have opened Geraldine, so only then may a login start quit.
    func testLaunchReportsAnAgentThatOutlivedItsLoginItemAndRemovesIt() {
        let outlived = make(main: .notRegistered, agent: .enabled)
        XCTAssertTrue(outlived.coordinator.syncAgent())
        XCTAssertEqual(outlived.agent.currentStatus, .notRegistered)
        XCTAssertFalse(outlived.coordinator.syncAgent())

        for agentStatus in [SMAppService.Status.notFound, .notRegistered, .requiresApproval] {
            let (main, agent, coordinator) = make(main: .notFound, agent: agentStatus)
            XCTAssertFalse(coordinator.syncAgent(), "\(agentStatus)")
            XCTAssertEqual([main.registerCalls, agent.registerCalls, agent.unregisterCalls], [0, 0, 0])
        }
    }

    func testBuildsWithoutTheAgentOnlyUseTheLoginItem() {
        let main = FakeService(status: .notFound)
        let coordinator = LaunchAtLoginCoordinator(mainApp: main.backend, earlyAgent: nil)
        XCTAssertFalse(coordinator.syncAgent())
        XCTAssertTrue(coordinator.set(true))
        XCTAssertFalse(coordinator.syncAgent())
        XCTAssertTrue(coordinator.set(false))
        XCTAssertEqual([main.registerCalls, main.unregisterCalls], [1, 1])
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
