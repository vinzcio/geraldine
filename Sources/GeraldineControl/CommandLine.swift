import Foundation
import Darwin

public struct CommandLineIO: Sendable {
    public var out: @Sendable (String) -> Void
    public var err: @Sendable (String) -> Void
    public var isTTY: Bool

    public init(out: @escaping @Sendable (String) -> Void, err: @escaping @Sendable (String) -> Void, isTTY: Bool) {
        self.out = out; self.err = err; self.isTTY = isTTY
    }

    public static let standard = CommandLineIO(
        out: { FileHandle.standardOutput.write(Data($0.utf8)) },
        err: { FileHandle.standardError.write(Data($0.utf8)) },
        isTTY: isatty(STDOUT_FILENO) == 1
    )
}

/// Explicit seams for CLI tests so none touches the installed app, real URLs, or test runner path.
public struct CommandLineDependencies {
    public typealias Exchange = (ControlRequest, TimeInterval?) throws -> ControlResponse

    public var send: (ControlRequest, URL, TimeInterval?) throws -> ControlResponse
    public var isAppRunning: () -> Bool
    public var launchApp: (TimeInterval?) throws -> Void
    public var openURL: (String, TimeInterval?) throws -> Void
    public var executableURL: () -> URL?
    public var installedAppURL: () -> URL?
    public var sleep: (TimeInterval) -> Void
    /// One stdin line per call for `batch`, nil at end of input.
    public var readLine: () -> String?
    /// Opens one kept-alive connection for `batch`; nil sends each line through `send`.
    public var openSession: ((URL) -> Exchange)?

    public init(
        send: @escaping (ControlRequest, URL, TimeInterval?) throws -> ControlResponse,
        isAppRunning: @escaping () -> Bool,
        launchApp: @escaping (TimeInterval?) throws -> Void,
        openURL: @escaping (String, TimeInterval?) throws -> Void,
        executableURL: @escaping () -> URL?,
        installedAppURL: @escaping () -> URL? = { nil },
        sleep: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
        readLine: @escaping () -> String? = { Swift.readLine() },
        openSession: ((URL) -> Exchange)? = nil
    ) {
        self.send = send; self.isAppRunning = isAppRunning; self.launchApp = launchApp
        self.openURL = openURL; self.executableURL = executableURL; self.installedAppURL = installedAppURL
        self.sleep = sleep; self.readLine = readLine; self.openSession = openSession
    }

    public static var live: CommandLineDependencies {
        CommandLineDependencies(
            send: { try ControlClient(socketURL: $1).send($0, timeout: $2) },
            isAppRunning: { ProcessLookup.isRunning() },
            launchApp: { try runOpen(["-a", "Geraldine"], timeout: $0) },
            openURL: { try runOpen([$0], timeout: $1) },
            executableURL: GeraldineCommandLine.currentExecutable,
            installedAppURL: { URL(fileURLWithPath: "/Applications/Geraldine.app", isDirectory: true) },
            openSession: { url in
                let session = ControlSession(client: ControlClient(socketURL: url))
                return { try session.send($0, timeout: $1) }
            }
        )
    }

    private static func runOpen(_ arguments: [String], timeout: TimeInterval?) throws {
        let process = Process()
        let finished = DispatchSemaphore(value: 0)
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if let deadline {
            while true {
                let left = deadline.timeIntervalSinceNow
                guard left > 0 else {
                    if process.isRunning { process.terminate() }
                    throw ControlClientError.timedOut
                }
                let ns = left >= Double(Int.max) / 1_000_000_000 ? Int.max : (Int(exactly: ceil(left * 1_000_000_000)) ?? Int.max)
                if finished.wait(timeout: .now() + .nanoseconds(ns)) == .success { break }
            }
        } else {
            finished.wait()
        }
        if process.terminationStatus != 0 { throw NSError(domain: "GeraldineCLI.open", code: Int(process.terminationStatus)) }
    }
}

public enum GeraldineCommandLine {
    private static let batchMaxParallelism = 8
    private static let parallelSafeCommands: Set<String> = [
        "help", "commands", "status", "stats", "processes", "devices", "permissions", "doctor",
        "cleanup", "large-files", "storage", "smart-care", "privacy", "uninstaller", "login-items"
    ]

    private struct GlobalOptions {
        var json = false
        var socketURL: URL
        var explicitEndpoint: Bool
        var timeout: TimeInterval?
        var launch = false
        var help = false
        var version = false
        var arguments: [String] = []
        var environment: [String: String]
        var dependencies: CommandLineDependencies
    }

    private struct UncheckedBox<T>: @unchecked Sendable { let value: T }

    private final class LineCapture: @unchecked Sendable {
        var text = ""
        var io: CommandLineIO { CommandLineIO(out: { self.text += $0 }, err: { self.text += $0 }, isTTY: false) }
    }

    /// Reuses up to `limit` kept-alive sessions across parallel waves and serial barriers.
    private final class SessionPool: @unchecked Sendable {
        private let lock = NSLock()
        private var idle: [CommandLineDependencies.Exchange] = []
        private var closed = false
        private let limit: Int
        private let socketURL: URL
        private let openSession: ((URL) -> CommandLineDependencies.Exchange)?
        private let fallback: (ControlRequest, URL, TimeInterval?) throws -> ControlResponse

        init(limit: Int, socketURL: URL, dependencies: CommandLineDependencies) {
            self.limit = limit; self.socketURL = socketURL
            self.openSession = dependencies.openSession; self.fallback = dependencies.send
        }

        deinit { closeAll() }

        func send(_ request: ControlRequest, to url: URL, timeout: TimeInterval?) throws -> ControlResponse {
            guard let openSession else { return try fallback(request, url, timeout) }
            let session: CommandLineDependencies.Exchange = lock.withLock {
                idle.isEmpty ? openSession(socketURL) : idle.removeLast()
            }
            defer {
                lock.withLock { if !closed, idle.count < limit { idle.append(session) } }
            }
            return try session(request, timeout)
        }

        func closeAll() {
            let drained: [CommandLineDependencies.Exchange] = lock.withLock {
                closed = true
                let current = idle
                idle.removeAll()
                return current
            }
            _ = drained // Dropping the closures invokes ControlSession.deinit outside the lock.
        }
    }

    /// Buffers out-of-order parallel completions and streams envelopes strictly in input order.
    private final class OrderedBatchEmitter: @unchecked Sendable {
        private let lock = NSLock()
        private var nextIndex = 0
        private var buffered: [Int: String] = [:]
        private var firstFailure: (index: Int, code: Int32)?
        private let write: @Sendable (String) -> Void

        init(write: @escaping @Sendable (String) -> Void) { self.write = write }

        func complete(index: Int, output: String, code: Int32) {
            lock.lock()
            defer { lock.unlock() }
            if code != 0, firstFailure.map({ index < $0.index }) ?? true {
                firstFailure = (index, code)
            }
            buffered[index] = output
            while let ready = buffered.removeValue(forKey: nextIndex) {
                if !ready.isEmpty { write(ready) }
                nextIndex += 1
            }
        }

        var exitCode: Int32 { lock.withLock { firstFailure?.code ?? 0 } }
    }

    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        io: CommandLineIO = .standard,
        dependencies: CommandLineDependencies = .live
    ) -> Int32 {
        let raw = Array(arguments.dropFirst())
        let base = GlobalOptions(socketURL: ControlEndpoint.socketURL(environment: environment),
                                 explicitEndpoint: environment[ControlEndpoint.environmentKey] != nil,
                                 environment: environment, dependencies: dependencies)
        do {
            if environment[ControlEndpoint.environmentKey]?.isEmpty == true {
                throw UsageError("\(ControlEndpoint.environmentKey) must name a socket path.")
            }
            return execute(try parseGlobal(raw, onto: base), io: io)
        } catch {
            return fail(command: "", code: .usage, message: error.localizedDescription, hint: nil, json: raw.contains("--json"), io: io)
        }
    }

    private static func execute(_ global: GlobalOptions, io: CommandLineIO) -> Int32 {
        if global.version {
            guard global.arguments.isEmpty, !global.help else {
                return usageFailure(command: "version", hint: "--version takes no command or arguments.", json: global.json, io: io)
            }
            return emit(ControlResponse(command: "version", ok: true,
                text: ["geraldine \(CommandCatalog.version) (protocol \(ControlProtocol.version), schema \(ControlProtocol.schemaVersion))"],
                result: .object(["version": .string(CommandCatalog.version),
                                 "protocolVersion": .int(ControlProtocol.version),
                                 "schemaVersion": .int(ControlProtocol.schemaVersion)])), json: global.json, io: io)
        }
        if global.arguments.isEmpty, global.help { return emitHelp(topic: nil, json: global.json, io: io) }
        let first = global.arguments.first ?? "status"
        let rest = Array(global.arguments.dropFirst())
        if first == "help" {
            guard rest.count <= 1 else {
                return usageFailure(command: "help", hint: "help takes at most one command name.", json: global.json, io: io)
            }
            return emitHelp(topic: rest.first, json: global.json, io: io)
        }
        if global.help {
            guard rest.isEmpty else {
                return usageFailure(command: first, hint: "Use `geraldine <command> --help` without action arguments.", json: global.json, io: io)
            }
            return emitHelp(topic: first, json: global.json, io: io)
        }
        switch first {
        case "commands":
            guard rest.isEmpty else { return usageFailure(command: first, hint: "commands takes no arguments.", json: global.json, io: io) }
            let lines = CommandCatalog.commands.map { "\($0.name)  [\($0.needsRunningApp ? "app" : "local")]  \($0.summary)" }
            return emit(ControlResponse(command: "commands", ok: true, text: lines, result: .object([
                "schemaVersion": .int(ControlProtocol.schemaVersion),
                "protocolVersion": .int(ControlProtocol.version),
                "commands": CommandCatalog.jsonValue
            ])), json: global.json, io: io)
        case "install-cli": return runInstallCLI(arguments: rest, global: global, io: io)
        case "batch": return runBatch(arguments: rest, global: global, io: io)
        default: return runRemote(command: first, tokens: rest, global: global, io: io)
        }
    }

    // MARK: - Global parsing

    private static func parseGlobal(_ arguments: [String], onto base: GlobalOptions) throws -> GlobalOptions {
        var global = base
        global.arguments = []
        func socketPath(_ raw: String) throws -> URL {
            guard !raw.isEmpty, !raw.hasPrefix("-"), !raw.utf8.contains(0) else { throw UsageError("--socket needs a non-empty path.") }
            return URL(fileURLWithPath: raw)
        }
        func timeout(_ raw: String) throws -> TimeInterval {
            guard let value = ControlRequestValidation.positiveSeconds(raw) else {
                throw UsageError("--timeout needs a finite positive number of seconds.")
            }
            return value
        }
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]; index += 1
            let parts = argument.hasPrefix("--")
                ? argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                : [argument]
            switch parts[0] {
            case "--json" where parts.count == 1: global.json = true
            case "--launch" where parts.count == 1: global.launch = true
            case "--help" where parts.count == 1, "-h": global.help = true
            case "--version" where parts.count == 1, "-v": global.version = true
            case "--no-color" where parts.count == 1: break
            case "--socket", "--timeout":
                let raw: String
                if parts.count == 2 {
                    raw = parts[1]
                } else if index < arguments.count {
                    raw = arguments[index]; index += 1
                } else {
                    throw UsageError(parts[0] == "--socket" ? "--socket needs a path." : "--timeout needs a value.")
                }
                if parts[0] == "--socket" { global.socketURL = try socketPath(raw); global.explicitEndpoint = true }
                else { global.timeout = try timeout(raw) }
            default: global.arguments.append(argument)
            }
        }
        return global
    }

    // MARK: - Remote dispatch

    private static func runRemote(command: String, tokens: [String], global: GlobalOptions, io: CommandLineIO) -> Int32 {
        guard let grammar = CommandCatalog.grammar(for: command) else {
            return fail(command: command, code: .usage, message: "Unknown command \"\(command)\".",
                        hint: "Run `geraldine --help` or `geraldine commands --json`.", json: global.json, io: io)
        }
        var request: (arguments: [String], options: [String: String])
        do { request = try grammar.parse(command: command, tokens: tokens) }
        catch { return usageFailure(command: command, hint: error.localizedDescription, json: global.json, io: io) }
        let watch = request.options.removeValue(forKey: "watch").flatMap(Double.init)
        if let problem = grammar.error(command: command, arguments: request.arguments, options: request.options) {
            return usageFailure(command: command, hint: problem, json: global.json, io: io)
        }
        guard let watch else {
            return performRemote(command: command, arguments: request.arguments, options: request.options, global: global, io: io)
        }
        var first = true
        while true {
            if !first, !global.json { io.out("\n") }
            first = false
            let code = performRemote(command: command, arguments: request.arguments, options: request.options, global: global, io: io)
            if code != 0 { return code }
            global.dependencies.sleep(watch)
        }
    }

    private static func performRemote(
        command: String, arguments: [String], options: [String: String], global: GlobalOptions, io: CommandLineIO
    ) -> Int32 {
        let request = ControlRequest(command: command, arguments: arguments, options: options)
        let deadline = global.timeout.map { Date().addingTimeInterval($0) }
        do {
            let reply = try global.dependencies.send(request, global.socketURL, ControlSocketAddress.remaining(until: deadline))
            return emitRemote(reply, global: global, io: io)
        } catch {
            return handleUnavailable(request, global: global, deadline: deadline, error: error, io: io)
        }
    }

    private static func failureCode(for error: Error) -> ControlErrorCode {
        switch error {
        case ControlClientError.unavailable(let code): code == EACCES || code == EPERM ? .permission : .notRunning
        case ControlClientError.untrustedPeer: .permission
        case ControlClientError.unsupportedProtocol, ControlClientError.unsupportedSchema: .unsupported
        case ControlClientError.invalidTimeout: .usage
        default: .failed
        }
    }

    private static func handleUnavailable(
        _ request: ControlRequest, global: GlobalOptions, deadline: Date?, error: Error, io: CommandLineIO
    ) -> Int32 {
        let command = request.command
        // Only an absent/refused connection allows a fallback; never retry ambiguous failures.
        guard case ControlClientError.unavailable(let code) = error else {
            return fail(command: command, code: failureCode(for: error), message: error.localizedDescription,
                        hint: "The request was not retried; verify the endpoint and resulting state before retrying.",
                        json: global.json, io: io)
        }
        guard code == ENOENT || code == ECONNREFUSED else {
            return fail(command: command, code: failureCode(for: error), message: error.localizedDescription,
                        hint: "Check the requested socket and its permissions.", json: global.json, io: io)
        }
        if global.explicitEndpoint {
            return fail(command: command, code: .notRunning,
                        message: "The requested control endpoint is unavailable at \(global.socketURL.path).",
                        hint: "Check this socket path. An explicit endpoint never launches Geraldine or uses the installed app's URL handler or saved preferences.",
                        json: global.json, io: io)
        }
        let running = global.dependencies.isAppRunning()
        if global.launch, !running {
            do {
                try global.dependencies.launchApp(ControlSocketAddress.remaining(until: deadline))
                let retry = ControlRequest(command: command, arguments: request.arguments, options: request.options)
                let reply = try global.dependencies.send(retry, global.socketURL, ControlSocketAddress.remaining(until: deadline))
                return emitRemote(reply, global: global, io: io)
            } catch {
                return fail(command: command, code: failureCode(for: error), message: error.localizedDescription,
                            hint: "The launch/retry did not return a confirmed result. Wait for Geraldine's control socket to become ready, then retry; the command was not sent through another transport.",
                            json: global.json, io: io)
            }
        }
        switch command {
        case "settings": return runSettingsLocally(arguments: request.arguments, appRunning: running, json: global.json, io: io)
        case "doctor": return runLocalDoctor(global: global, io: io, appError: error)
        case "awake" where running: return awakeURLFallback(request, global: global, deadline: deadline, io: io)
        default:
            return fail(command: command, code: .notRunning,
                        message: running ? "Geraldine is running, but its control socket is unavailable." : "Geraldine is not running.",
                        hint: running ? "This build may predate the command line. Rebuild or restart Geraldine, then try again."
                                      : "Open Geraldine, or rerun with --launch.",
                        json: global.json, io: io)
        }
    }

    private static func awakeURLFallback(_ request: ControlRequest, global: GlobalOptions, deadline: Date?, io: CommandLineIO) -> Int32 {
        let sub = request.arguments.first ?? "on"
        var url = "geraldine:\(sub == "off" ? "deactivate" : sub == "toggle" ? "toggle" : "activate")"
        if sub != "off", let raw = request.options["duration"] {
            if raw == "indefinitely" { url += "?duration=indefinitely" }
            else if let seconds = Double(raw) { url += "?minutes=\(String(format: "%.4f", seconds / 60))" }
        }
        do { try global.dependencies.openURL(url, ControlSocketAddress.remaining(until: deadline)) }
        catch {
            return fail(command: "awake", code: .failed, message: "Could not run the URL fallback: \(error.localizedDescription)",
                        hint: nil, json: global.json, io: io)
        }
        return emit(ControlResponse(
            command: "awake", ok: true,
            text: ["Sent the request through Geraldine's URL handler.",
                   "This build has no control socket, so the result could not be confirmed."],
            result: .object(["method": .string("url"), "url": .string(url)]),
            warnings: ["No control socket; the URL fallback cannot report the resulting state."]
        ), json: global.json, io: io)
    }

    // MARK: - Batch

    private static func parseBatchLine(_ line: String, onto base: GlobalOptions) throws -> GlobalOptions {
        guard let words = try? ControlCoding.decoder.decode([String].self, from: Data(line.utf8)) else {
            throw UsageError("Each batch line must be a JSON array of command-line arguments, such as [\"stats\",\"cpu\"].")
        }
        if words.contains(where: { $0 == "--socket" || $0.hasPrefix("--socket=") }) {
            throw UsageError("Pass --socket to batch itself; every line shares its connection.")
        }
        let lineGlobal = try parseGlobal(words, onto: base)
        if lineGlobal.arguments.first == "batch"
            || lineGlobal.arguments.first == "stats" && lineGlobal.arguments.contains(where: { $0 == "--watch" || $0.hasPrefix("--watch=") }) {
            throw UsageError("batch lines cannot nest batch or use stats --watch.")
        }
        return lineGlobal
    }

    private static func isParallelSafe(_ lineGlobal: GlobalOptions) -> Bool {
        guard !lineGlobal.launch else { return false }
        if lineGlobal.version || lineGlobal.help { return true }
        let first = lineGlobal.arguments.first ?? "status"
        if parallelSafeCommands.contains(first) { return true }
        let rest = lineGlobal.arguments.dropFirst()
        switch first {
        case "usage": return !rest.contains { $0 == "--refresh" || $0.hasPrefix("--refresh=") }
        case "settings": return rest.first == "list" || rest.first == "get"
        case "widgets": return rest.first == "list"
        default: return false
        }
    }

    private static func runBatch(arguments: [String], global: GlobalOptions, io: CommandLineIO) -> Int32 {
        let parallel: Bool
        switch arguments {
        case []: parallel = false
        case ["--parallel"]: parallel = true
        default:
            return usageFailure(command: "batch", hint: "batch accepts only an optional --parallel flag and reads one JSON argument array per stdin line.",
                                json: global.json, io: io)
        }
        var base = global
        base.json = true
        if !parallel {
            let exchange = global.dependencies.openSession?(global.socketURL)
            if let exchange { base.dependencies.send = { request, _, timeout in try exchange(request, timeout) } }
            let lineIO = CommandLineIO(out: io.out, err: io.out, isTTY: false)
            var status: Int32 = 0
            while let line = global.dependencies.readLine() {
                guard !line.allSatisfy(\.isWhitespace) else { continue }
                let code: Int32
                do { code = execute(try parseBatchLine(line, onto: base), io: lineIO) }
                catch { code = fail(command: "batch", code: .usage, message: error.localizedDescription, hint: nil, json: true, io: lineIO) }
                if status == 0 { status = code }
            }
            return status
        }

        let pool = SessionPool(limit: batchMaxParallelism, socketURL: global.socketURL, dependencies: global.dependencies)
        defer { pool.closeAll() }
        base.dependencies.send = { request, url, timeout in try pool.send(request, to: url, timeout: timeout) }
        let emitter = OrderedBatchEmitter(write: io.out)
        let semaphore = DispatchSemaphore(value: batchMaxParallelism)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "com.vincent.geraldine.cli-batch", qos: .userInitiated, attributes: .concurrent)
        var nextIndex = 0

        let emitCaptured: @Sendable (Int, (CommandLineIO) -> Int32) -> Void = { index, body in
            let capture = LineCapture()
            let code = body(capture.io)
            emitter.complete(index: index, output: capture.text, code: code)
        }

        while let line = global.dependencies.readLine() {
            guard !line.allSatisfy(\.isWhitespace) else { continue }
            let index = nextIndex; nextIndex += 1
            let lineGlobal: GlobalOptions
            do {
                lineGlobal = try parseBatchLine(line, onto: base)
            } catch {
                emitCaptured(index) {
                    fail(command: "batch", code: .usage, message: error.localizedDescription, hint: nil, json: true, io: $0)
                }
                continue
            }
            if isParallelSafe(lineGlobal) {
                let boxed = UncheckedBox(value: lineGlobal)
                semaphore.wait()
                group.enter()
                queue.async {
                    defer { semaphore.signal(); group.leave() }
                    emitCaptured(index) { execute(boxed.value, io: $0) }
                }
            } else {
                group.wait()
                emitCaptured(index) { execute(lineGlobal, io: $0) }
            }
        }
        group.wait()
        return emitter.exitCode
    }

    // MARK: - Offline fallbacks

    private static func runSettingsLocally(arguments: [String], appRunning: Bool, json: Bool, io: CommandLineIO) -> Int32 {
        let reader = SettingsReader(appRunning: appRunning)
        let note = appRunning
            ? "Geraldine is running, but its control socket is unavailable. Showing saved preferences."
            : "Geraldine is not running. Showing saved preferences; changes need the app."
        switch arguments.first {
        case "get":
            guard let definition = SettingsCatalog.definition(for: arguments[1]) else {
                return usageFailure(command: "settings", hint: "settings get needs a known key; run `geraldine settings list`.", json: json, io: io)
            }
            let value = reader.value(for: definition)
            return emit(ControlResponse(command: "settings", ok: true,
                text: ["\(definition.key) = \(value?.displayString ?? "(app is required)")", note],
                result: .object(["appRunning": .bool(appRunning), "key": .string(definition.key), "value": value ?? .null,
                                 "requiresRunningApp": .bool(definition.requiresRunningApp)])), json: json, io: io)
        case "set":
            return fail(command: "settings", code: .notRunning,
                        message: appRunning ? "Geraldine is running, but its control socket is unavailable." : "Geraldine is not running.",
                        hint: "Changes need the app; run `geraldine settings list` to read saved values.", json: json, io: io)
        default:
            let snapshot = reader.snapshot()
            var settings: [String: JSONValue] = [:]
            var lines = [note]
            for definition in SettingsCatalog.definitions {
                settings[definition.key] = snapshot[definition.key] ?? .null
                lines.append("\(definition.key) = \(snapshot[definition.key]?.displayString ?? "(app is required)")")
            }
            return emit(ControlResponse(command: "settings", ok: true, text: lines,
                result: .object(["appRunning": .bool(appRunning), "settings": .object(settings)])), json: json, io: io)
        }
    }

    private static func runLocalDoctor(global: GlobalOptions, io: CommandLineIO, appError: Error) -> Int32 {
        let appRunning = global.dependencies.isAppRunning()
        let socketPath = global.socketURL.path
        let socket = DoctorCheck.socketFile(at: socketPath)
        var checks = [
            DoctorCheck(name: "Geraldine", status: appRunning ? "ok" : "fail",
                        detail: appRunning ? "The app process is running." : "The app process is not running."),
            DoctorCheck(name: "Control socket", status: socket?.owned == true ? "ok" : appRunning ? "fail" : "warn",
                        detail: socket.map { $0.owned
                            ? "Socket exists with mode \(String($0.mode, radix: 8)) and the current owner."
                            : "A file exists but is not an owned socket (mode \(String($0.mode, radix: 8)))." } ?? "No socket at \(socketPath).")
        ]
        if appRunning { checks.append(DoctorCheck(name: "Control handshake", status: "fail", detail: appError.localizedDescription)) }
        let diagnostics = cliDiagnostics(global: global, appIdentity: nil)
        checks += diagnostics.checks
        var fields: [String: JSONValue] = ["appRunning": .bool(appRunning), "checks": .array(checks.map(\.json))]
        fields.merge(diagnostics.fields) { _, local in local }
        return emit(ControlResponse(
            command: "doctor", ok: false, text: checks.map(\.line), result: .object(fields),
            error: ControlErrorPayload(
                code: .notRunning,
                message: appRunning ? "Geraldine is running but the control socket is not ready." : "Geraldine is not running.",
                hint: appRunning ? "Reopen Geraldine from a build that includes the command line." : "Open Geraldine, or rerun with --launch.")
        ), json: global.json, io: io)
    }

    private static func cliDiagnostics(global: GlobalOptions, appIdentity: JSONValue?) -> CLIDiagnostics {
        CLIDiagnostics(executableURL: global.dependencies.executableURL(), installedAppURL: global.dependencies.installedAppURL(),
                       environment: global.environment, appIdentity: appIdentity)
    }

    private static func emitRemote(_ original: ControlResponse, global: GlobalOptions, io: CommandLineIO) -> Int32 {
        guard original.command == "doctor" else { return emit(original, json: global.json, io: io) }
        var response = original
        var fields = response.result?.objectValue ?? [:]
        let diagnostics = cliDiagnostics(global: global, appIdentity: fields["app"])
        let localNames = Set(diagnostics.checks.map(\.name))
        let checks = (fields["checks"]?.arrayValue ?? []).filter { !localNames.contains($0["name"]?.stringValue ?? "") }
            + diagnostics.checks.map(\.json)
        fields.merge(diagnostics.fields) { _, local in local }
        fields["appRunning"] = .bool(true)
        fields["checks"] = .array(checks)
        response.result = .object(fields)
        response.text = checks.compactMap { check in
            guard let name = check["name"]?.stringValue, let status = check["status"]?.stringValue,
                  let detail = check["detail"]?.stringValue else { return nil }
            return DoctorCheck(name: name, status: status, detail: detail).line
        }
        if diagnostics.identityMismatch, response.ok {
            response.ok = false
            response.error = ControlErrorPayload(code: .failed, message: "The CLI's containing app and responding app have different build identities.")
        }
        return emit(response, json: global.json, io: io)
    }

    // MARK: - Install

    private static func runInstallCLI(arguments: [String], global: GlobalOptions, io: CommandLineIO) -> Int32 {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var directory = home.appendingPathComponent(".local/bin", isDirectory: true)
        var index = 0
        while index < arguments.count {
            let path = index + 1 < arguments.count ? arguments[index + 1] : ""
            guard arguments[index] == "--dir", !path.isEmpty, !path.hasPrefix("-"), !path.utf8.contains(0) else {
                return usageFailure(command: "install-cli", hint: "Use `geraldine install-cli [--dir DIR]`.", json: global.json, io: io)
            }
            let expanded = path == "~" ? home.path : path.hasPrefix("~/") ? home.appendingPathComponent(String(path.dropFirst(2))).path : path
            directory = URL(fileURLWithPath: expanded, isDirectory: true)
            index += 2
        }
        guard let source = global.dependencies.executableURL()?.resolvingSymlinksInPath() else {
            return fail(command: "install-cli", code: .failed, message: "Could not locate the running geraldine executable.",
                        hint: nil, json: global.json, io: io)
        }
        let destination = directory.appendingPathComponent("geraldine")
        do { try CLIInstaller.install(source: source, directory: directory) }
        catch {
            return fail(command: "install-cli", code: .failed,
                        message: "Could not install the CLI at \(destination.path): \(error.localizedDescription)",
                        hint: "Choose a writable directory with --dir. Existing unrelated files and links are preserved.",
                        json: global.json, io: io)
        }
        let onPath = (global.environment["PATH"] ?? "").split(separator: ":").contains { $0 == directory.path }
        return emit(ControlResponse(
            command: "install-cli", ok: true,
            text: ["Linked geraldine at \(destination.path) to \(source.path).",
                   onPath ? "The directory is already on PATH." : "Add \(directory.path) to PATH to run `geraldine` from anywhere."],
            result: .object(["installed": .bool(true), "path": .string(destination.path),
                             "source": .string(source.path), "onPath": .bool(onPath)])
        ), json: global.json, io: io)
    }

    fileprivate static func currentExecutable() -> URL? {
        let first = ProcessInfo.processInfo.arguments.first ?? ""
        if first.contains("/") { return URL(fileURLWithPath: first).resolvingSymlinksInPath() }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(first)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate.resolvingSymlinksInPath() }
        }
        return nil
    }

    // MARK: - Output

    @discardableResult
    private static func emit(_ response: ControlResponse, json: Bool, io: CommandLineIO) -> Int32 {
        if json {
            let output = response.encodedOutput()
            writeLine(String(decoding: output.data, as: UTF8.self), to: output.response.ok ? io.out : io.err)
            return output.response.exitCode
        }
        if let text = response.text, !text.isEmpty {
            for line in text { writeLine(line, to: io.out) }
        } else if let result = response.result, let rendered = JSONValue.encodeLine(result) {
            writeLine(rendered, to: io.out)
        }
        for warning in response.warnings { writeLine("warning: \(warning)", to: io.err) }
        if !response.ok, let error = response.error {
            writeLine("error: \(error.message)", to: io.err)
            if let hint = error.hint { writeLine("hint: \(hint)", to: io.err) }
        }
        return response.exitCode
    }

    private static func fail(command: String, code: ControlErrorCode, message: String, hint: String?, json: Bool, io: CommandLineIO) -> Int32 {
        emit(ControlResponse.localFailure(command: command, code: code, message: message, hint: hint), json: json, io: io)
    }

    private static func usageFailure(command: String, hint: String?, json: Bool, io: CommandLineIO) -> Int32 {
        emit(ControlResponse.usageFailure(command: command, message: hint), json: json, io: io)
    }

    private static func writeLine(_ text: String, to sink: @Sendable (String) -> Void) { sink(text + "\n") }

    // MARK: - Help

    private static let overview = """
    geraldine \(CommandCatalog.version) — control Geraldine from the terminal

    USAGE
      geraldine [--json] [--socket PATH] [command] [arguments]
      (no command means status)

    CORE
      status [--fresh]           App, Keep Awake, assertions, and vitals
      awake on|off|toggle        Keep Awake control
      stay-active on|off|delay   Idle activity simulation
      settings list|get|set      Typed, live, persisted settings
      widgets list|show|hide|size|move|reset
                                 Popover and menu-bar layout
      stats [metric]             Cached metrics, optional --watch <seconds>
      processes --top N --sort   Busiest processes
      usage [--refresh]          Coding-assistant allowances
      devices | permissions      Hardware and access readiness
      open [page]                Navigate the main window
      doctor                     Diagnose the CLI and app

    READ-ONLY SCANS (optional --cached [--max-age SECONDS])
      cleanup scan | large-files scan | storage scan
      smart-care scan | privacy scan | uninstaller list | login-items list

    MORE
      batch [--parallel]         Many commands over kept-alive connections, NDJSON out
      commands --json            Machine-readable command catalog
      install-cli [--dir DIR]    Symlink the helper into ~/.local/bin
      geraldine <command> --help

    Every command supports --json. Exit codes: 0 ok, 1 failed, 2 usage,
    3 app not running, 4 permission missing.
    """

    private static let needs = [
        "settings": "list/get can read saved preferences offline on the default endpoint; set and virtual settings need Geraldine running",
        "doctor": "A working socket for complete checks; offline diagnostics report unavailable control",
        "batch": "Whatever each line's command needs; app lines reuse kept-alive connections (one by default, up to 8 with --parallel)"
    ]

    private static func help(for definition: CommandDefinition) -> String {
        var lines = [
            "geraldine \(definition.name)", "", definition.summary, "", "USAGE", "  \(definition.usage)", "", "NEEDS",
            "  \(needs[definition.name] ?? (definition.needsRunningApp ? "Geraldine running" : "No app required"))"
        ]
        if !definition.subcommands.isEmpty { lines += ["", "SUBCOMMANDS", "  \(definition.subcommands.joined(separator: " | "))"] }
        if !definition.arguments.isEmpty {
            lines += ["", "ARGUMENTS"] + definition.arguments.map { "  \($0.name) (\($0.type))\($0.required ? "" : ", optional"): \($0.description)" }
        }
        if !definition.sideEffects.isEmpty { lines += ["", "SIDE EFFECTS"] + definition.sideEffects.map { "  - \($0)" } }
        return (lines + ["", "Add --json for a stable machine-readable envelope."]).joined(separator: "\n")
    }

    private static func emitHelp(topic: String?, json: Bool, io: CommandLineIO) -> Int32 {
        let definition = topic.flatMap(CommandCatalog.command(named:))
        if let topic, definition == nil { return usageFailure(command: "help", hint: "Unknown command \"\(topic)\".", json: json, io: io) }
        let content = definition.map(help(for:)) ?? overview
        return emit(ControlResponse(command: "help", ok: true, text: [content],
            result: .object(["topic": topic.map(JSONValue.string) ?? .null, "usage": .string(content)])), json: json, io: io)
    }
}
