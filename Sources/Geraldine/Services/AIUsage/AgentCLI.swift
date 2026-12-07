import Darwin
import Foundation

enum AgentCLI {
    /// Resolve an official agent CLI without consulting PATH. Isolated tests pass a
    /// fake home, so system locations are only consulted for the real user home.
    static func executable(named name: String, homeDirectory: URL, extraHomePaths: [String] = []) -> URL? {
        let candidates = extraHomePaths.map { homeDirectory.appendingPathComponent($0) }
            + binDirectories(homeDirectory: homeDirectory).map { $0.appendingPathComponent(name) }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Prepends local CLI install directories ahead of GUI PATH (`/usr/bin:/bin:...`).
    static func environment(homeDirectory: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let existing = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        let prepend = binDirectories(homeDirectory: homeDirectory).map(\.path).filter {
            !existing.contains($0) && FileManager.default.fileExists(atPath: $0)
        }
        env["PATH"] = (prepend + existing).joined(separator: ":")
        return env
    }

    private static func binDirectories(homeDirectory: URL) -> [URL] {
        var directories = [
            homeDirectory.appendingPathComponent(".local/bin"),
            homeDirectory.appendingPathComponent(".homebrew/bin")
        ]
        if homeDirectory.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path {
            directories.append(URL(fileURLWithPath: "/opt/homebrew/bin"))
            directories.append(URL(fileURLWithPath: "/usr/local/bin"))
        }
        return directories
    }

    static func makeProcess(
        executable: URL,
        arguments: [String],
        homeDirectory: URL,
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardInput: Any = FileHandle.nullDevice,
        standardOutput: Pipe
    ) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory ?? homeDirectory
        process.environment = environment ?? self.environment(homeDirectory: homeDirectory)
        process.standardInput = standardInput
        process.standardOutput = standardOutput
        process.standardError = FileHandle.nullDevice
        return process
    }

    static func run(executable: URL, arguments: [String], homeDirectory: URL,
                    stdin: Data? = nil, environment: [String: String]? = nil) -> (data: Data, status: Int32) {
        let input = Pipe()
        let output = Pipe()
        let process = makeProcess(executable: executable, arguments: arguments, homeDirectory: homeDirectory,
                                  environment: environment, standardInput: input, standardOutput: output)
        do { try process.run() } catch { return (Data(), -1) }
        if let stdin { input.fileHandleForWriting.write(stdin) }
        input.fileHandleForWriting.closeFile()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (data, process.terminationStatus)
    }

    /// An empty folder Geraldine owns so CLI trust/MCP decisions never touch `$HOME`.
    static func usageWorkspace(homeDirectory: URL) -> URL {
        let folder = homeDirectory.appendingPathComponent(
            "Library/Application Support/Geraldine/Usage Workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Newline-delimited JSON-RPC over stdin/stdout; returns the last reply, or nil on timeout/exit.
    static func exchange(executable: URL, arguments: [String], homeDirectory: URL,
                         workingDirectory: URL, requests: [(id: Int, line: String)],
                         timeout: TimeInterval) -> Data? {
        let input = Pipe()
        let output = Pipe()
        let process = makeProcess(executable: executable, arguments: arguments, homeDirectory: homeDirectory,
                                  workingDirectory: workingDirectory, standardInput: input, standardOutput: output)
        let writer = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(writer, F_SETNOSIGPIPE, 1) // Prevent SIGPIPE if the CLI exits early.
        let exit = ProcessExitSignal(process)
        do { try process.run() } catch { return nil }
        defer { finish(process, exit: exit, input: input) }

        let reader = output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var received = Data()
        var reply: Data?
        for request in requests {
            guard writeAll(Data((request.line + "\n").utf8), to: writer) else { return nil }
            let earlier = received
            received = earlier + read(from: reader, until: deadline) { fresh in
                replyLine(id: request.id, in: earlier + fresh) != nil
            }
            guard let line = replyLine(id: request.id, in: received) else { return nil }
            reply = line
        }
        return reply
    }

    /// Reads until `done` accepts what arrived, `onIdle` returns false on poll timeout,
    /// the stream ends, or `deadline` passes.
    static func read(from descriptor: Int32, until deadline: Date,
                     pollInterval: TimeInterval = 1,
                     onIdle: () -> Bool = { true },
                     done: (Data) -> Bool) -> Data {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while !done(collected) {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&state, 1, Int32(min(remaining, pollInterval) * 1000))
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { break }
            guard ready > 0 else {
                if onIdle() { continue }
                break
            }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count > 0 else { break }
            collected.append(contentsOf: buffer[0..<count])
        }
        return collected
    }

    private static func replyLine(id: Int, in data: Data) -> Data? {
        var rest = data[...]
        while let newline = rest.firstIndex(of: 10) {
            let line = Data(rest[rest.startIndex..<newline])
            rest = rest[rest.index(after: newline)...]
            if let object = AIUsageJSON.object(from: line), AIUsageJSON.number(object["id"]) == Double(id) {
                return line
            }
        }
        return nil
    }

    static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let written = write(descriptor, base, left)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { return false }
                base += written
                left -= written
            }
            return true
        }
    }

    /// Close stdin, wait briefly for EOF exit, then terminate/kill and reap.
    static func finish(_ process: Process, exit: ProcessExitSignal, input: Pipe) {
        try? input.fileHandleForWriting.close()
        if !exit.wait(until: Date().addingTimeInterval(2)) {
            stop(process, exit: exit, grace: 1)
        }
        process.waitUntilExit()
    }

    /// SIGTERM, then SIGKILL once `grace` seconds pass without exit.
    static func stop(_ process: Process, exit: ProcessExitSignal, grace: TimeInterval) {
        process.terminate()
        if !exit.wait(until: Date().addingTimeInterval(grace)) {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }

    static func waitReadable(_ descriptor: Int32, timeout: TimeInterval) {
        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        _ = poll(&state, 1, Int32(max(0, min(timeout, 3_600)) * 1000))
    }

    /// Waits on kqueue exit notifications until every listed PID exits or `deadline` passes.
    @discardableResult
    static func waitForExit(_ pids: [pid_t], until deadline: Date) -> Bool {
        let queue = kqueue()
        guard queue >= 0 else { return false }
        defer { close(queue) }
        var pending = 0
        for pid in pids {
            var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                                fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            if kevent(queue, &change, 1, nil, 0, nil) == 0 { pending += 1 }
        }
        var event = kevent()
        while pending > 0 {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            var timeout = timespec(tv_sec: Int(remaining), tv_nsec: Int(remaining.truncatingRemainder(dividingBy: 1) * 1e9))
            let count = kevent(queue, nil, 0, &event, 1, &timeout)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return false }
            pending -= Int(count)
        }
        return true
    }
}

/// Signals a `Process` exit from its termination handler so waits block on a semaphore.
final class ProcessExitSignal: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    init(_ process: Process) {
        process.terminationHandler = { [semaphore] _ in semaphore.signal() }
    }

    func wait(until deadline: Date) -> Bool {
        let timeout = DispatchTime.now() + max(0, deadline.timeIntervalSinceNow)
        guard semaphore.wait(timeout: timeout) == .success else { return false }
        semaphore.signal()
        return true
    }
}

protocol ProviderUsageReading: Sendable {
    func snapshot(homeDirectory: URL, now: Date) async -> AIUsageSnapshot
    func snapshot(for identity: AIUsageIdentity, homeDirectory: URL, now: Date) async -> AIUsageSnapshot
}

extension ProviderUsageReading {
    func snapshot(for identity: AIUsageIdentity, homeDirectory: URL, now: Date) async -> AIUsageSnapshot {
        await snapshot(homeDirectory: homeDirectory, now: now)
    }

    func snapshotOffMain(_ work: @escaping () -> AIUsageSnapshot) async -> AIUsageSnapshot {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }
}
