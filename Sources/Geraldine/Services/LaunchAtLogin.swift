import Foundation
import ServiceManagement

/// Launch-at-login state. `SMAppService.mainApp.status` is a synchronous XPC
/// round trip (about 90 ms in the live profile, nearly all of `status`), and
/// macOS offers no supported notification for changes made elsewhere, so the
/// control surface reads a cached answer with these freshness rules:
///
/// - `isEnabled` and `set(_:)` always ask macOS and replace the cache, so the
///   UI and every change made through Geraldine are authoritative.
/// - `invalidate()` (app activation, control-server start) drops the cache; the
///   next read asks macOS instead of serving the old value.
/// - A cached read older than `maxAge` still returns at once but revalidates in
///   the background, so a System Settings change made while Geraldine stays
///   inactive shows up on a later read.
/// - `value(fresh: true)` (`geraldine status --fresh`) asks macOS now.
///
/// The control surface never runs the XPC query on the caller's actor.
enum LaunchAtLogin {
    static let maxAge: TimeInterval = 30
    private static let cache = StatusCache()

    /// Authoritative: asks macOS now (blocking) and refreshes the cache.
    static var isEnabled: Bool { cache.query() }

    /// When the cached answer was obtained, if there is one.
    static var checkedAt: Date? { cache.snapshot()?.at }

    /// The cached answer, querying synchronously only when there is none yet.
    static var cachedIsEnabled: Bool { cache.cachedValue() ?? cache.query() }

    /// The cached answer when warm and `fresh` is false; otherwise asks macOS on
    /// a background thread. Never blocks the caller's actor on XPC.
    static func value(fresh: Bool) async -> Bool {
        if !fresh, let cached = cache.cachedValue() { return cached }
        return await Task.detached(priority: .userInitiated) { cache.query() }.value
    }

    static func invalidate() {
        cache.invalidate()
    }

    @discardableResult
    static func set(_ enabled: Bool) -> Bool {
        // Re-read even on failure: registration may land in requiresApproval.
        defer { _ = cache.query() }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return true
        } catch {
            return false
        }
    }
}

private final class StatusCache: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (enabled: Bool, at: Date)?
    /// Each query takes a ticket when it starts; only an answer that started
    /// after the stored one (and after the last invalidation) may replace it,
    /// so a slow background query can never overwrite a newer answer.
    private var issued = 0
    private var storedTicket = 0
    private var revalidating = false

    func snapshot() -> (enabled: Bool, at: Date)? {
        lock.withLock { stored }
    }

    func query() -> Bool {
        let ticket = lock.withLock {
            issued += 1
            return issued
        }
        let enabled = SMAppService.mainApp.status == .enabled
        lock.withLock {
            if ticket > storedTicket {
                stored = (enabled, Date())
                storedTicket = ticket
            }
        }
        return enabled
    }

    func cachedValue() -> Bool? {
        guard let stored = snapshot() else { return nil }
        if Date().timeIntervalSince(stored.at) > LaunchAtLogin.maxAge { revalidate() }
        return stored.enabled
    }

    func invalidate() {
        lock.withLock {
            stored = nil
            storedTicket = issued
        }
        revalidate()
    }

    private func revalidate() {
        let start = lock.withLock {
            defer { revalidating = true }
            return !revalidating
        }
        guard start else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            _ = query()
            lock.withLock { revalidating = false }
        }
    }
}
