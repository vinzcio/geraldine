import Foundation
import Darwin

public enum ControlEndpoint {
    public static let environmentKey = "GERALDINE_CONTROL_SOCKET"
    public static let defaultSupportFolderName = "Geraldine"

    /// `~/Library/Application Support/Geraldine/control.sock`, unless overridden.
    public static func socketURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        supportFolderName: String = defaultSupportFolderName
    ) -> URL {
        if let override = environment[environmentKey], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent(supportFolderName, isDirectory: true)
            .appendingPathComponent("control.sock", isDirectory: false)
    }
}

/// Reusable 64 KiB read chunk: keeps large scan replies to a few syscalls with no per-event allocation.
let controlReadChunk = 64 * 1024

/// Cursor-based newline frame buffer shared by server and client connections.
/// Invariant (`startIndex`-relative): `0 <= cursor <= scanned <= storage.count`.
private struct LineFrameBuffer {
    private var storage = Data()
    private var cursor = 0
    private var scanned = 0
    private var chunk = [UInt8](repeating: 0, count: controlReadChunk)

    var isEmpty: Bool { cursor == storage.count }

    /// Pass `store: false` while closing to drain incoming bytes and observe EOF without retaining data.
    mutating func receive(from descriptor: Int32, store: Bool = true) -> Int {
        let count = chunk.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, $0.count, 0) }
        if count > 0, store { storage.append(contentsOf: chunk[..<count]) }
        return count
    }

    mutating func nextLine<T>(_ decode: (Data) -> T) -> T? {
        let base = storage.startIndex
        let end = base + storage.count
        guard let newline = storage[(base + scanned)..<end].firstIndex(of: 0x0A) else {
            scanned = storage.count
            return nil
        }
        // Decode the zero-copy slice before resetting or compacting storage.
        let value = decode(storage[(base + cursor)..<newline])
        let next = (newline - base) + 1
        cursor = next
        scanned = next
        if cursor == storage.count {
            storage.removeAll(keepingCapacity: storage.count <= controlReadChunk * 4)
            cursor = 0
            scanned = 0
        } else if cursor >= controlReadChunk && cursor * 2 >= storage.count {
            if storage.count > controlReadChunk * 4 {
                storage = Data(storage[(base + cursor)..<end])
            } else {
                storage.removeSubrange(base..<(base + cursor))
            }
            cursor = 0
            scanned = 0
        }
        return value
    }

    mutating func clear() {
        storage.removeAll(keepingCapacity: false)
        cursor = 0
        scanned = 0
    }
}

enum ControlSocketAddress {
    static func withAddress<T>(path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.contains(0) else { errno = EINVAL; return nil }
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { errno = ENAMETOOLONG; return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// Sets FD_CLOEXEC, O_NONBLOCK, and per-FD SO_NOSIGPIPE (never modifies process-wide SIGPIPE).
    static func configureDescriptor(_ descriptor: Int32) -> Bool {
        var noSignal: Int32 = 1
        return fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
            && fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
            && setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    static func verifyPeerUID(_ descriptor: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(descriptor, &uid, &gid) == 0 && uid == geteuid()
    }

    static func isOwnedSocket(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == geteuid()
    }

    static func remaining(until deadline: Date?, now: () -> Date = Date.init) throws -> TimeInterval? {
        guard let deadline else { return nil }
        let seconds = deadline.timeIntervalSince(now())
        guard seconds > 0 else { throw ControlClientError.timedOut }
        return seconds
    }

    private static func makeDescriptor() -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return -1 }
        guard configureDescriptor(descriptor) else {
            let code = errno; Darwin.close(descriptor); errno = code; return -1
        }
        return descriptor
    }

    static func connect(path: String, timeout: TimeInterval? = nil) -> Int32 {
        if let timeout, !timeout.isFinite || timeout <= 0 { errno = EINVAL; return -1 }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        let descriptor = makeDescriptor()
        guard descriptor >= 0 else { return -1 }
        let result = withAddress(path: path) { Darwin.connect(descriptor, $0, $1) }
        if result != 0 {
            let code = errno
            guard result != nil, code == EINPROGRESS,
                  waitUntilReady(descriptor, events: Int16(POLLOUT), deadline: deadline) else {
                let failure = errno; Darwin.close(descriptor); errno = failure; return -1
            }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
                let failure = error == 0 ? errno : error
                Darwin.close(descriptor); errno = failure; return -1
            }
        }
        return descriptor
    }

    static func waitUntilReady(_ descriptor: Int32, events: Int16, deadline: Date?, now: () -> Date = Date.init) -> Bool {
        while true {
            var milliseconds: Int32 = -1
            if let deadline {
                let left = deadline.timeIntervalSince(now())
                guard left > 0 else { errno = ETIMEDOUT; return false }
                milliseconds = left >= Double(Int32.max) / 1_000 ? Int32.max : Int32(max(1, ceil(left * 1_000)))
            }
            var event = pollfd(fd: descriptor, events: events, revents: 0)
            let ready = Darwin.poll(&event, 1, milliseconds)
            if ready < 0, errno == EINTR { continue }
            if ready < 0 { return false }
            if ready == 0 { continue }
            if event.revents & Int16(POLLNVAL) != 0 { errno = EBADF; return false }
            return true
        }
    }

    /// Only ECONNREFUSED proves a stale socket; pending or uncertain connections are preserved.
    static func probe(path: String) -> Int32 {
        let descriptor = makeDescriptor()
        guard descriptor >= 0 else { return errno }
        let result = withAddress(path: path) { Darwin.connect(descriptor, $0, $1) }
        let code = result == 0 ? 0 : errno
        Darwin.close(descriptor)
        return code
    }
}

public enum ControlServerError: Error, LocalizedError, Equatable {
    case pathTooLong, socketInUse(String), couldNotCreateDirectory(String)
    case socketFailed(Int32), bindFailed(Int32), listenFailed(Int32)
    case unsafePath(String), fileOperationFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .pathTooLong: "The control socket path is too long for a Unix socket."
        case .socketInUse(let path): "Another Geraldine control server is already listening at \(path)."
        case .couldNotCreateDirectory(let path): "Could not create the control directory at \(path)."
        case .unsafePath(let path): "The control path requires an owned directory with mode 0700 and an owned socket, without symlinks: \(path). Existing permissions were not changed."
        case .fileOperationFailed(let path, let code): "Could not safely prepare the control path at \(path) (errno \(code))."
        case .socketFailed(let code), .bindFailed(let code), .listenFailed(let code): "The control socket failed with errno \(code)."
        }
    }
}

/// Newline-delimited JSON over a Unix-domain socket using a dispatch read source (zero idle CPU).
public final class ControlServer {
    public typealias Handler = @Sendable (ControlRequest) async -> ControlResponse

    public let socketURL: URL
    private let defaultDirectoryURL: URL
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.vincent.geraldine.control-server", qos: .utility)
    private let stateLock = NSLock()
    private var listenDescriptor: Int32 = -1
    private var source: DispatchSourceRead?
    private var generation: UUID?
    private var socketIdentity: SocketIdentity?
    private var directoryDescriptor: Int32 = -1
    private var clients: [UUID: ControlConnection] = [:]
    public var isRunning: Bool { stateLock.withLock { source != nil } }

    private struct SocketIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }

    public convenience init(socketURL: URL = ControlEndpoint.socketURL(), handler: @escaping Handler) {
        self.init(socketURL: socketURL,
                  defaultDirectoryURL: ControlEndpoint.socketURL(environment: [:]).deletingLastPathComponent(),
                  handler: handler)
    }

    /// Internal only so tests can model the app-owned default directory without changing Application Support.
    init(socketURL: URL, defaultDirectoryURL: URL, handler: @escaping Handler) {
        self.socketURL = socketURL
        self.defaultDirectoryURL = defaultDirectoryURL.standardizedFileURL
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard source == nil else { return }
        let path = socketURL.path
        let directory = socketURL.deletingLastPathComponent()
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw ControlServerError.pathTooLong
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw ControlServerError.couldNotCreateDirectory(directory.path)
        }

        // O_NOFOLLOW rejects a symlink at the parent itself; custom directory permissions are never repaired.
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw ControlServerError.fileOperationFailed(directory.path, errno) }
        var keepParent = false
        defer { if !keepParent { Darwin.close(parent) } }
        var dirInfo = stat()
        guard fstat(parent, &dirInfo) == 0 else { throw ControlServerError.fileOperationFailed(directory.path, errno) }
        guard dirInfo.st_uid == geteuid() else { throw ControlServerError.unsafePath(directory.path) }

        // Narrow approved upgrade: only the app's own default directory may move from 0755 to 0700.
        if directory.standardizedFileURL == defaultDirectoryURL, dirInfo.st_mode & 0o7777 == 0o755 {
            var current = stat()
            guard lstat(directory.path, &current) == 0,
                  current.st_mode & S_IFMT == S_IFDIR, current.st_uid == geteuid(),
                  SocketIdentity(current) == SocketIdentity(dirInfo) else {
                throw ControlServerError.unsafePath(directory.path)
            }
            guard fchmod(parent, 0o700) == 0, fstat(parent, &dirInfo) == 0 else {
                throw ControlServerError.fileOperationFailed(directory.path, errno)
            }
        }
        guard dirInfo.st_mode & 0o777 == 0o700 else { throw ControlServerError.unsafePath(directory.path) }

        // Serialize cooperating starters through bind/chmod/listen so an in-progress bind is never treated as stale.
        guard flock(parent, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw ControlServerError.socketInUse(path) }
            throw ControlServerError.fileOperationFailed(directory.path, errno)
        }
        defer { _ = flock(parent, LOCK_UN) }

        let name = socketURL.lastPathComponent
        var existing = stat()
        if fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            guard ControlSocketAddress.isOwnedSocket(existing) else { throw ControlServerError.unsafePath(path) }
            let probeError = ControlSocketAddress.probe(path: path)
            if probeError == 0 { throw ControlServerError.socketInUse(path) }
            guard probeError == ECONNREFUSED else { throw ControlServerError.fileOperationFailed(path, probeError) }
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  SocketIdentity(current) == SocketIdentity(existing),
                  unlinkat(parent, name, 0) == 0 else {
                throw ControlServerError.fileOperationFailed(path, errno)
            }
        } else if errno != ENOENT {
            throw ControlServerError.fileOperationFailed(path, errno)
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlServerError.socketFailed(errno) }
        var keepDescriptor = false
        defer { if !keepDescriptor { Darwin.close(descriptor) } }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw ControlServerError.socketFailed(errno) }

        let bound = ControlSocketAddress.withAddress(path: path) { Darwin.bind(descriptor, $0, $1) }
        guard bound == 0 else {
            let code = errno
            throw code == ENAMETOOLONG ? ControlServerError.pathTooLong : .bindFailed(code)
        }
        var boundInfo = stat()
        guard fstatat(parent, name, &boundInfo, AT_SYMLINK_NOFOLLOW) == 0,
              ControlSocketAddress.isOwnedSocket(boundInfo) else {
            throw ControlServerError.unsafePath(path)
        }
        let identity = SocketIdentity(boundInfo)
        var keepSocket = false
        defer { if !keepSocket { removeSocketIfOwned(parent: parent, identity: identity) } }
        guard fchmodat(parent, name, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ControlServerError.fileOperationFailed(path, errno)
        }
        guard Darwin.listen(descriptor, SOMAXCONN) == 0 else { throw ControlServerError.listenFailed(errno) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw ControlServerError.socketFailed(errno) }

        let generation = UUID()
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAvailable(generation: generation) }
        source.setCancelHandler { Darwin.close(descriptor) }
        listenDescriptor = descriptor
        self.generation = generation
        self.source = source
        directoryDescriptor = parent
        socketIdentity = identity
        keepParent = true; keepDescriptor = true; keepSocket = true
        source.resume()
    }

    public func stop() {
        stateLock.lock()
        guard source != nil else { stateLock.unlock(); return }
        source?.cancel()
        source = nil
        listenDescriptor = -1
        generation = nil
        let connections = Array(clients.values)
        clients.removeAll()
        if let identity = socketIdentity { removeSocketIfOwned(parent: directoryDescriptor, identity: identity) }
        Darwin.close(directoryDescriptor)
        directoryDescriptor = -1
        socketIdentity = nil
        stateLock.unlock()
        for connection in connections { connection.cancel() }
    }

    private func removeSocketIfOwned(parent: Int32, identity: SocketIdentity) {
        var current = stat()
        let name = socketURL.lastPathComponent
        if fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
           ControlSocketAddress.isOwnedSocket(current), SocketIdentity(current) == identity {
            _ = unlinkat(parent, name, 0)
        }
    }

    private func acceptAvailable(generation expectedGeneration: UUID) {
        while true {
            stateLock.lock()
            guard generation == expectedGeneration, listenDescriptor >= 0 else { stateLock.unlock(); return }
            let client = Darwin.accept(listenDescriptor, nil, nil)
            if client < 0 {
                let code = errno
                stateLock.unlock()
                if code == EINTR { continue }
                return
            }
            guard ControlSocketAddress.verifyPeerUID(client), ControlSocketAddress.configureDescriptor(client) else {
                Darwin.close(client)
                stateLock.unlock()
                continue
            }
            let id = UUID()
            let connection = ControlConnection(descriptor: client, queue: queue, handler: handler) { [weak self] in
                self?.stateLock.withLock { self?.clients[id] = nil }
            }
            clients[id] = connection
            connection.start()
            stateLock.unlock()
        }
    }
}

/// One accepted connection. Answers requests strictly in arrival order on one serial queue;
/// only the read source's cancel handler closes the FD. EOF cancels any suspended handler.
private final class ControlConnection: @unchecked Sendable {
    private let descriptor: Int32
    private let queue: DispatchQueue
    private let handler: ControlServer.Handler
    private let onClose: () -> Void
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var handlerTask: Task<Void, Never>?
    private var finished = false
    private var busy = false
    private var closing = false
    private var input = LineFrameBuffer()
    private var output = Data()
    private var written = 0

    init(descriptor: Int32, queue: DispatchQueue, handler: @escaping ControlServer.Handler, onClose: @escaping () -> Void) {
        self.descriptor = descriptor; self.queue = queue; self.handler = handler; self.onClose = onClose
    }

    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { [descriptor, onClose] in Darwin.close(descriptor); onClose() }
        reader = source
        source.resume()
    }

    func cancel() { queue.async { [self] in finish() } }

    private func finish() {
        guard !finished else { return }
        finished = true
        handlerTask?.cancel(); handlerTask = nil
        writer?.cancel(); writer = nil
        reader?.cancel(); reader = nil
        input.clear()
        output = Data()
    }

    private func readAvailable() {
        while !finished {
            let count = input.receive(from: descriptor, store: !closing)
            if count < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { finish() }
                return
            }
            if count == 0 { finish(); return } // Peer EOF cancels any suspended handler.
            if !closing { dispatchNextRequest() }
        }
    }

    private func dispatchNextRequest() {
        guard !finished, !busy, !closing else { return }
        guard case .some(let decoded) = input.nextLine({ try? ControlCoding.decoder.decode(ControlRequest.self, from: $0) }) else {
            return
        }
        busy = true
        guard let request = decoded else {
            closing = true
            input.clear()
            return send(ControlResponse.localFailure(
                command: "", code: .usage, message: "The control request was not valid JSON.",
                hint: "Send one newline-delimited JSON object that matches the control protocol."
            ), keepAlive: false)
        }
        let keepAlive = request.keepAlive == true
        if !keepAlive { closing = true; input.clear() }
        guard request.protocolVersion == ControlProtocol.version else {
            return send(ControlResponse.localFailure(
                id: request.id, command: request.command, code: .unsupported,
                message: "Control protocol \(request.protocolVersion) is not supported by this build.",
                hint: "Update the CLI and Geraldine so both use protocol \(ControlProtocol.version)."
            ), keepAlive: keepAlive)
        }
        handlerTask = Task { [weak self, handler] in
            guard !Task.isCancelled else { return }
            let response = await handler(request)
            guard !Task.isCancelled else { return }
            self?.queue.async { [weak self] in self?.send(response, keepAlive: keepAlive) }
        }
    }

    private func send(_ response: ControlResponse, keepAlive: Bool) {
        guard !finished else { return }
        var response = response
        if keepAlive { response.keepAlive = true }
        output = response.encodedOutput().data
        output.append(0x0A)
        written = 0
        writeAvailable()
    }

    private func writeAvailable() {
        guard !finished else { return }
        while written < output.count {
            let sent = output.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress!.advanced(by: written), output.count - written, 0) }
            if sent < 0, errno == EINTR { continue }
            if sent < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                if writer == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
                    source.setEventHandler { [weak self] in self?.writeAvailable() }
                    writer = source
                    source.resume()
                }
                return
            }
            if sent <= 0 { finish(); return }
            written += sent
        }
        if closing { return finish() }
        writer?.cancel(); writer = nil
        handlerTask = nil
        output = Data()
        busy = false
        dispatchNextRequest()
    }
}

public enum ControlClientError: Error, LocalizedError, Equatable {
    case unavailable(Int32), transportFailed(Int32), untrustedPeer, invalidTimeout, timedOut
    case malformedResponse, unsupportedProtocol(Int), unsupportedSchema(Int)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let code): "Could not connect to Geraldine's control socket (errno \(code))."
        case .transportFailed(let code): "The control connection failed (errno \(code)); the request's result is unknown."
        case .untrustedPeer: "The control server does not belong to the current user."
        case .invalidTimeout: "The control timeout must be a finite positive number of seconds."
        case .timedOut: "Geraldine did not answer the control request in time."
        case .malformedResponse: "Geraldine returned a response that was not valid control JSON."
        case .unsupportedProtocol(let version): "The server returned unsupported control protocol \(version)."
        case .unsupportedSchema(let version): "The server returned unsupported response schema \(version)."
        }
    }
}

/// One request per connection: the legacy, universally supported exchange.
public struct ControlClient {
    public let socketURL: URL
    let now: () -> Date

    public init(socketURL: URL = ControlEndpoint.socketURL(), now: @escaping () -> Date = Date.init) {
        self.socketURL = socketURL; self.now = now
    }

    public func send(_ request: ControlRequest, timeout: TimeInterval? = nil) throws -> ControlResponse {
        let deadline = try deadline(for: timeout)
        let line = try ControlChannel.frame(request)
        let channel = try ControlChannel(client: self, deadline: deadline)
        defer { channel.close() }
        return try channel.exchange(line, for: request, deadline: deadline)
    }

    func deadline(for timeout: TimeInterval?) throws -> Date? {
        guard let timeout else { return nil }
        guard timeout.isFinite, timeout > 0 else { throw ControlClientError.invalidTimeout }
        return now().addingTimeInterval(timeout)
    }
}

/// Many requests over one keep-alive connection, answered strictly in order.
/// Reconnects only before writing a request (never silently retries an already-sent request).
public final class ControlSession {
    public let client: ControlClient
    private var channel: ControlChannel?

    public init(client: ControlClient) { self.client = client }
    deinit { close() }

    public func send(_ request: ControlRequest, timeout: TimeInterval? = nil) throws -> ControlResponse {
        let deadline = try client.deadline(for: timeout)
        var request = request
        request.keepAlive = true
        let line = try ControlChannel.frame(request)
        if let open = channel, !open.isIdleAndOpen { close() }
        let channel = try self.channel ?? ControlChannel(client: client, deadline: deadline)
        self.channel = channel
        do {
            var response = try channel.exchange(line, for: request, deadline: deadline)
            if response.keepAlive != true { close() }
            response.keepAlive = nil
            return response
        } catch {
            close()
            throw error
        }
    }

    public func close() {
        channel?.close()
        channel = nil
    }
}

/// A connected, peer-verified descriptor plus its read framing buffer.
final class ControlChannel {
    private let descriptor: Int32
    private let now: () -> Date
    private var isOpen = true
    private var input = LineFrameBuffer()

    static func frame(_ request: ControlRequest) throws -> Data {
        var line = try ControlCoding.compact.encode(request)
        line.append(0x0A)
        return line
    }

    init(client: ControlClient, deadline: Date?) throws {
        now = client.now
        let timeout = try ControlSocketAddress.remaining(until: deadline, now: client.now)
        let descriptor = ControlSocketAddress.connect(path: client.socketURL.path, timeout: timeout)
        guard descriptor >= 0 else {
            throw errno == ETIMEDOUT ? ControlClientError.timedOut : .unavailable(errno)
        }
        guard ControlSocketAddress.verifyPeerUID(descriptor) else {
            Darwin.close(descriptor)
            throw ControlClientError.untrustedPeer
        }
        self.descriptor = descriptor
    }

    deinit { close() }

    func close() {
        guard isOpen else { return }
        isOpen = false
        Darwin.close(descriptor)
        input.clear()
    }

    /// Between requests nothing may be readable: EOF means idle close; unsolicited bytes break framing.
    var isIdleAndOpen: Bool {
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return isOpen && input.isEmpty && Darwin.poll(&event, 1, 0) == 0
    }

    func exchange(_ line: Data, for request: ControlRequest, deadline: Date?) throws -> ControlResponse {
        var written = 0
        while written < line.count {
            _ = try ControlSocketAddress.remaining(until: deadline, now: now)
            let sent = line.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(descriptor, base.advanced(by: written), line.count - written, 0)
            }
            if sent < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { try wait(events: Int16(POLLOUT), deadline: deadline); continue }
                throw ControlClientError.transportFailed(errno)
            }
            if sent == 0 { throw ControlClientError.transportFailed(EPIPE) }
            written += sent
        }

        let decode: (Data) -> ControlResponse? = { try? ControlCoding.decoder.decode(ControlResponse.self, from: $0) }
        var frame = input.nextLine(decode)
        while frame == nil {
            _ = try ControlSocketAddress.remaining(until: deadline, now: now)
            let count = input.receive(from: descriptor)
            if count == 0 { break }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { try wait(events: Int16(POLLIN), deadline: deadline); continue }
                if errno == EINTR { continue }
                throw ControlClientError.transportFailed(errno)
            }
            frame = input.nextLine(decode)
        }
        guard case .some(let response?) = frame else { throw ControlClientError.malformedResponse }
        guard response.protocolVersion == ControlProtocol.version else {
            throw ControlClientError.unsupportedProtocol(response.protocolVersion)
        }
        guard response.schemaVersion == ControlProtocol.schemaVersion else {
            throw ControlClientError.unsupportedSchema(response.schemaVersion)
        }
        guard response.id == request.id, response.command == request.command,
              response.ok == (response.error == nil) else { throw ControlClientError.malformedResponse }
        _ = try ControlSocketAddress.remaining(until: deadline, now: now)
        return response
    }

    private func wait(events: Int16, deadline: Date?) throws {
        guard ControlSocketAddress.waitUntilReady(descriptor, events: events, deadline: deadline, now: now) else {
            throw errno == ETIMEDOUT ? ControlClientError.timedOut : .transportFailed(errno)
        }
    }
}
