import Darwin
import Foundation
import MachO

/// macOS opens login items only once the apps it reopens have finished launching. This launchd agent,
/// run by `Contents/Helpers/geraldine`, opens Geraldine as soon as the desktop is up instead. It opens
/// it the way macOS opens a login item, so no window appears and no app loses focus. The login item
/// stays registered as the fallback: opening an app that already runs does nothing.
public enum EarlyLoginAgent {
    public static let internalArgument = "--early-login-agent"
    public static let labelSuffix = ".early-login"
    public static let eventStream = "com.apple.notifyd.matching"
    public static let eventName = "desktopUp"
    public static let desktopUpNotification = "com.apple.system.loginwindow.desktopUp"
    public static let loginInitiatedNotification = "com.apple.system.loginwindow.loginInitiated"

    public struct BundleMetadata: Equatable, Sendable {
        public var bundleIdentifier: String?
        public var executableName: String?

        public init(bundleIdentifier: String?, executableName: String?) {
            self.bundleIdentifier = bundleIdentifier
            self.executableName = executableName
        }

        public static func read(from appURL: URL) -> BundleMetadata {
            let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                return BundleMetadata(bundleIdentifier: nil, executableName: nil)
            }
            let bundleID = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let executable = (plist["CFBundleExecutable"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return BundleMetadata(
                bundleIdentifier: bundleID?.isEmpty == false ? bundleID : nil,
                executableName: executable?.isEmpty == false ? executable : nil
            )
        }
    }

    public struct Dependencies {
        public var executableURL: () -> URL?
        public var bundleMetadata: (URL) -> BundleMetadata
        public var isLaunchdManaged: (_ expectedLabel: String?) -> Bool
        public var consumeEvent: () -> String?
        public var loginInitiatedUID: () -> UInt64?
        public var currentUID: () -> UInt64
        public var isAppRunning: (String) -> Bool
        public var openAsLoginItem: (URL) -> Bool

        public init(
            executableURL: @escaping () -> URL? = EarlyLoginAgent.currentExecutableURL,
            bundleMetadata: @escaping (URL) -> BundleMetadata = BundleMetadata.read(from:),
            isLaunchdManaged: @escaping (_ expectedLabel: String?) -> Bool = { EarlyLoginAgent.isLaunchdManaged(expectedLabel: $0) },
            consumeEvent: @escaping () -> String?,
            loginInitiatedUID: @escaping () -> UInt64?,
            currentUID: @escaping () -> UInt64 = { UInt64(geteuid()) },
            isAppRunning: @escaping (String) -> Bool = { ProcessLookup.isRunning(named: $0) },
            openAsLoginItem: @escaping (URL) -> Bool
        ) {
            self.executableURL = executableURL
            self.bundleMetadata = bundleMetadata
            self.isLaunchdManaged = isLaunchdManaged
            self.consumeEvent = consumeEvent
            self.loginInitiatedUID = loginInitiatedUID
            self.currentUID = currentUID
            self.isAppRunning = isAppRunning
            self.openAsLoginItem = openAsLoginItem
        }
    }

    public enum Outcome: Equatable, Sendable {
        case unbundled
        case notLaunchdManaged
        case noEvent
        case unexpectedEvent(String)
        case otherUserLogin
        case alreadyRunning
        case opened(URL)
        case openFailed(URL)
    }

    public static func agentLabel(forBundleIdentifier bundleID: String) -> String {
        bundleID + labelSuffix
    }

    public static func agentPlistName(forBundleIdentifier bundleID: String) -> String {
        agentLabel(forBundleIdentifier: bundleID) + ".plist"
    }

    public static func matchesInvocation(_ arguments: [String]) -> Bool {
        arguments.count == 2 && arguments[1] == internalArgument
    }

    /// Resolves the running executable via dyld independently of `argv[0]` and `PATH`,
    /// because `launchd` supplies a bundle-relative `ProgramArguments[0]`.
    public static func currentExecutableURL() -> URL? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let path = String(cString: buffer)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    }

    /// True only when `launchd` spawned this process as the early-login agent, so a
    /// manual run from a terminal or script exits immediately instead of waiting for XPC.
    public static func isLaunchdManaged(
        expectedLabel: String?,
        parentPID: pid_t = getppid(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard parentPID == 1,
              let service = environment["XPC_SERVICE_NAME"],
              !service.isEmpty, service != "0" else {
            return false
        }
        if let expectedLabel {
            return service == expectedLabel || service.hasSuffix(".\(expectedLabel)")
        }
        return !service.hasPrefix("application.")
    }

    @discardableResult
    public static func run(dependencies: Dependencies) -> Outcome {
        guard let executable = dependencies.executableURL()?.standardizedFileURL,
              let appURL = CLIInstaller.bundledAppURL(for: executable) else {
            return .unbundled
        }
        let metadata = dependencies.bundleMetadata(appURL)
        let expectedLabel = metadata.bundleIdentifier.map(agentLabel(forBundleIdentifier:))
        guard dependencies.isLaunchdManaged(expectedLabel) else {
            return .notLaunchdManaged
        }
        // Always consume the event before filtering so launchd does not respawn the job.
        guard let receivedEvent = dependencies.consumeEvent() else {
            return .noEvent
        }
        guard receivedEvent == eventName else {
            return .unexpectedEvent(receivedEvent)
        }
        guard let loginUID = dependencies.loginInitiatedUID(),
              loginUID == dependencies.currentUID() else {
            return .otherUserLogin
        }
        let processName = metadata.executableName ?? "Geraldine"
        guard !dependencies.isAppRunning(processName) else {
            return .alreadyRunning
        }
        return dependencies.openAsLoginItem(appURL) ? .opened(appURL) : .openFailed(appURL)
    }
}
