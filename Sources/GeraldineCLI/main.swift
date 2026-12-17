import CoreServices
import Darwin
import Foundation
import GeraldineControl
import notify
import os

private final class EarlyLoginEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var name: String?
    private var delivered = false

    func deliver(_ value: String?) -> Bool {
        lock.withLock {
            guard !delivered else { return false }
            delivered = true
            name = value
            return true
        }
    }

    func read() -> String? { lock.withLock { name } }
}

/// launchd started this job because of an event and hands it over here. Taking it keeps launchd
/// from starting the job again.
private func consumeNotifydEvent() -> String? {
    let queue = DispatchQueue(label: "com.vincent.geraldine.early-login")
    let semaphore = DispatchSemaphore(value: 0)
    let box = EarlyLoginEventBox()
    xpc_set_event_stream_handler(EarlyLoginAgent.eventStream, queue) { event in
        let name = xpc_dictionary_get_string(event, XPC_EVENT_KEY_NAME).map { String(cString: $0) }
        if box.deliver(name) { semaphore.signal() }
    }
    semaphore.wait()
    return box.read()
}

private func readLoginInitiatedUID() -> UInt64? {
    var token: Int32 = NOTIFY_TOKEN_INVALID
    guard notify_register_check(EarlyLoginAgent.loginInitiatedNotification, &token) == NOTIFY_STATUS_OK else {
        return nil
    }
    defer { notify_cancel(token) }
    var state: UInt64 = 0
    guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else { return nil }
    return state
}

private func openBundleAsLoginItem(_ appURL: URL) -> Bool {
    var mark = OSType(keyAELaunchedAsLogInItem)
    var desc = AEDesc()
    guard AECreateDesc(DescType(typeType), &mark, MemoryLayout<OSType>.size, &desc) == noErr else {
        return false
    }
    defer { AEDisposeDesc(&desc) }
    let items = [appURL] as CFArray
    let status: OSStatus = withUnsafePointer(to: &desc) { passThru in
        var spec = LSLaunchURLSpec(
            appURL: nil,
            itemURLs: Unmanaged.passUnretained(items),
            passThruParams: passThru,
            launchFlags: [.dontSwitch, .dontAddToRecents],
            asyncRefCon: nil
        )
        return LSOpenFromURLSpec(&spec, nil)
    }
    return status == noErr
}

if EarlyLoginAgent.matchesInvocation(CommandLine.arguments) {
    let outcome = EarlyLoginAgent.run(dependencies: EarlyLoginAgent.Dependencies(
        consumeEvent: consumeNotifydEvent,
        loginInitiatedUID: readLoginInitiatedUID,
        openAsLoginItem: openBundleAsLoginItem
    ))
    if outcome != .unbundled, outcome != .notLaunchdManaged {
        Logger(subsystem: "com.vincent.geraldine", category: "early-login").notice("\(String(describing: outcome), privacy: .public)")
    }
    exit(0)
}

exit(GeraldineCommandLine.run(arguments: CommandLine.arguments))
