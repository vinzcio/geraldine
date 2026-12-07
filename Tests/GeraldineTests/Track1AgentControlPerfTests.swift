import Darwin
import Foundation
import XCTest
@testable import GeraldineControl
@testable import Geraldine

/// Keep-alive transport, `geraldine batch`, the shared command grammar, and the
/// cached launch-at-login read. Benchmarks print their medians so a reviewer
/// can compare one-shot and kept-alive latency on the machine at hand.
final class Track1AgentControlPerfTests: XCTestCase {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ chunk: String) { lock.withLock { text += chunk } }
        var all: [String] { lock.withLock { text.split(separator: "\n").map(String.init) } }
    }

    private func echoServer(_ root: URL, name: String = "c.sock") throws -> (ControlServer, URL) {
        let socket = root.appendingPathComponent(name)
        let server = ControlServer(socketURL: socket) { request in
            ControlResponse.success(for: request, text: [request.command], result: .object(["arguments": .array(request.arguments.map(JSONValue.string))]))
        }
        try server.start()
        return (server, socket)
    }

    private func connect(_ socket: URL) throws -> Int32 {
        let descriptor = ControlSocketAddress.connect(path: socket.path, timeout: 2)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { throw XCTSkip("connect failed: \(errno)") }
        // The product connect is non-blocking; these probes read with a timeout.
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return descriptor
    }

    private func write(_ descriptor: Int32, _ requests: [ControlRequest]) throws {
        var data = Data()
        for request in requests {
            data.append(try ControlCoding.compact.encode(request))
            data.append(0x0A)
        }
        let sent = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        XCTAssertEqual(sent, data.count)
    }

    /// Reads until `count` lines or EOF; returns the lines and whether EOF came.
    private func readLines(_ descriptor: Int32, count: Int) -> (lines: [ControlResponse], eof: Bool) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var lines: [ControlResponse] = []
        while lines.count < count {
            let received = chunk.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, $0.count, 0) }
            if received <= 0 { return (lines, received == 0) }
            buffer.append(contentsOf: chunk[..<received])
            while let newline = buffer.firstIndex(of: 0x0A) {
                if let response = try? ControlCoding.decoder.decode(ControlResponse.self, from: buffer[buffer.startIndex..<newline]) {
                    lines.append(response)
                }
                buffer.removeSubrange(buffer.startIndex...newline)
            }
        }
        return (lines, false)
    }

    // MARK: - Keep-alive transport

    func testKeepAliveConnectionAnswersPipelinedRequestsInOrder() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let (server, socket) = try echoServer(root)
        defer { server.stop() }

        let descriptor = try connect(socket)
        defer { Darwin.close(descriptor) }
        let requests = (0..<20).map { ControlRequest(command: "stats", arguments: ["\($0)"], keepAlive: true) }
        try write(descriptor, requests)
        let replies = readLines(descriptor, count: requests.count)
        XCTAssertFalse(replies.eof)
        XCTAssertEqual(replies.lines.map(\.id), requests.map(\.id))
        XCTAssertTrue(replies.lines.allSatisfy { $0.ok && $0.keepAlive == true })

        // The same descriptor still works after the pipelined burst.
        let later = ControlRequest(command: "status", keepAlive: true)
        try write(descriptor, [later])
        XCTAssertEqual(readLines(descriptor, count: 1).lines.first?.id, later.id)
    }

    func testRequestWithoutKeepAliveStillRepliesOnceThenCloses() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let (server, socket) = try echoServer(root)
        defer { server.stop() }

        let descriptor = try connect(socket)
        defer { Darwin.close(descriptor) }
        let first = ControlRequest(command: "status")
        // Peer EOF cancels an in-flight handler, so keep the write side open.
        try write(descriptor, [first, ControlRequest(command: "status")])
        let replies = readLines(descriptor, count: 2)
        XCTAssertEqual(replies.lines.map(\.id), [first.id])
        XCTAssertNil(replies.lines.first?.keepAlive)
        XCTAssertTrue(replies.eof, "a legacy request must still end with EOF after one reply")
    }

    func testMalformedLineOnKeptAliveConnectionGetsUsageReplyAndClose() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let (server, socket) = try echoServer(root)
        defer { server.stop() }

        let descriptor = try connect(socket)
        defer { Darwin.close(descriptor) }
        let good = ControlRequest(command: "status", keepAlive: true)
        try write(descriptor, [good])
        _ = Darwin.send(descriptor, "not json\n", 9, 0)
        let replies = readLines(descriptor, count: 3)
        XCTAssertEqual(replies.lines.count, 2)
        XCTAssertEqual(replies.lines.first?.id, good.id)
        XCTAssertEqual(replies.lines.last?.error?.code, .usage)
        XCTAssertTrue(replies.eof)
    }

    func testSessionStripsKeepAliveAndReconnectsAfterServerRestart() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        var (server, socket) = try echoServer(root)
        let session = ControlSession(client: ControlClient(socketURL: socket))
        defer { session.close() }

        for index in 0..<5 {
            let response = try session.send(ControlRequest(command: "stats", arguments: ["\(index)"]), timeout: 2)
            XCTAssertTrue(response.ok)
            XCTAssertNil(response.keepAlive)
            XCTAssertEqual(response.result?["arguments"], .array([.string("\(index)")]))
        }

        // The server drops the idle connection; the next send reconnects
        // before writing rather than retrying after a write.
        server.stop()
        // stop() closes its connections asynchronously on their own queues.
        Thread.sleep(forTimeInterval: 0.2)
        (server, socket) = try echoServer(root)
        defer { server.stop() }
        XCTAssertTrue(try session.send(ControlRequest(command: "status"), timeout: 2).ok)
    }

    func testSessionReportsUnavailableServer() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ControlSession(client: ControlClient(socketURL: root.appendingPathComponent("missing.sock")))
        XCTAssertThrowsError(try session.send(ControlRequest(command: "status"))) { error in
            XCTAssertEqual(error as? ControlClientError, .unavailable(ENOENT))
        }
    }

    // MARK: - Batch

    private func runBatch(_ lines: [String], send: @escaping (ControlRequest, URL, TimeInterval?) throws -> ControlResponse) -> (code: Int32, out: [String], err: [String]) {
        let out = Lines()
        let err = Lines()
        var input = lines[...]
        var dependencies = CommandLineDependencies(
            send: send, isAppRunning: { true }, launchApp: { _ in XCTFail("batch must not launch the app") },
            openURL: { _, _ in XCTFail("batch must not open URLs") }, executableURL: { nil }
        )
        dependencies.readLine = { input.popFirst() }
        let code = GeraldineCommandLine.run(
            arguments: ["geraldine", "batch"], environment: [:],
            io: CommandLineIO(out: out.append, err: err.append, isTTY: false), dependencies: dependencies
        )
        return (code, out.all, err.all)
    }

    func testBatchAnswersEveryLineWithOneJSONEnvelopeInOrder() throws {
        var sent: [ControlRequest] = []
        let result = runBatch([
            #"["stats","cpu"]"#,
            "",
            #"["awake","on","--for","90m"]"#,
            #"["status","--fresh"]"#
        ]) { request, _, _ in
            sent.append(request)
            return ControlResponse.success(for: request, text: ["ok"])
        }
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.err.isEmpty)
        XCTAssertEqual(sent.map(\.command), ["stats", "awake", "status"])
        XCTAssertEqual(sent[1].options["duration"], "5400")
        XCTAssertEqual(sent[2].options["fresh"], "true")
        let responses = try result.out.map { try ControlCoding.decoder.decode(ControlResponse.self, from: Data($0.utf8)) }
        XCTAssertEqual(responses.map(\.command), ["stats", "awake", "status"])
        XCTAssertEqual(responses.map(\.id), sent.map(\.id))
    }

    func testBatchRejectsBadLinesWithoutStoppingAndReturnsFirstFailure() throws {
        var sent: [String] = []
        let result = runBatch([
            "not json",
            #"["--socket","/tmp/x","status"]"#,
            #"["batch"]"#,
            #"["stats","--watch","1"]"#,
            #"["awake","sideways"]"#,
            #"["status"]"#
        ]) { request, _, _ in
            sent.append(request.command)
            return ControlResponse.success(for: request)
        }
        XCTAssertEqual(result.code, 2)
        XCTAssertEqual(sent, ["status"], "only the valid line reaches the server")
        let responses = try result.out.map { try ControlCoding.decoder.decode(ControlResponse.self, from: Data($0.utf8)) }
        XCTAssertEqual(responses.count, 6)
        XCTAssertEqual(responses.prefix(5).map { $0.error?.code }, Array(repeating: .usage, count: 5))
        XCTAssertTrue(responses[5].ok)
    }

    func testBatchRejectsArguments() {
        let out = Lines()
        let dependencies = CommandLineDependencies(
            send: { request, _, _ in ControlResponse.success(for: request) }, isAppRunning: { true },
            launchApp: { _ in }, openURL: { _, _ in }, executableURL: { nil }
        )
        let code = GeraldineCommandLine.run(arguments: ["geraldine", "batch", "status"], environment: [:],
                                            io: CommandLineIO(out: out.append, err: out.append, isTTY: false),
                                            dependencies: dependencies)
        XCTAssertEqual(code, 2)
    }

    // MARK: - Shared grammar

    func testCLIAndServerShareTheStatusFreshGrammar() throws {
        let grammar = try XCTUnwrap(CommandCatalog.grammar(for: "status"))
        XCTAssertEqual(try grammar.parse(command: "status", tokens: ["--fresh"]).options, ["fresh": "true"])
        XCTAssertThrowsError(try grammar.parse(command: "status", tokens: ["--fresh=no"]))
        XCTAssertNil(ControlRequestValidation.error(for: ControlRequest(command: "status", options: ["fresh": "true"])))
        XCTAssertNotNil(ControlRequestValidation.error(for: ControlRequest(command: "status", options: ["fresh": "false"])))
        XCTAssertNotNil(ControlRequestValidation.error(for: ControlRequest(command: "status", arguments: ["extra"])))
        XCTAssertNil(CommandCatalog.grammar(for: "batch"), "batch is answered by the CLI and never sent")
        XCTAssertNotNil(CommandCatalog.command(named: "batch"))
    }

    func testKeepAliveFieldIsOmittedFromLegacyRequests() throws {
        let legacy = String(decoding: try ControlCoding.compact.encode(ControlRequest(command: "status")), as: UTF8.self)
        XCTAssertFalse(legacy.contains("keepAlive"))
        let kept = String(decoding: try ControlCoding.compact.encode(ControlRequest(command: "status", keepAlive: true)), as: UTF8.self)
        XCTAssertTrue(kept.contains(#""keepAlive":true"#))
    }

    // MARK: - Launch at login cache

    func testCachedLaunchAtLoginReadsDoNotQueryMacOS() async {
        let queried = Date()
        let fresh = await LaunchAtLogin.value(fresh: true)
        print("Track1 launch-at-login fresh query: \(String(format: "%.2f", Date().timeIntervalSince(queried) * 1_000)) ms")
        XCTAssertNotNil(LaunchAtLogin.checkedAt)
        let start = Date()
        for _ in 0..<1_000 {
            let cached = await LaunchAtLogin.value(fresh: false)
            XCTAssertEqual(cached, fresh)
        }
        let perRead = Date().timeIntervalSince(start) / 1_000
        print("Track1 launch-at-login cached read: \(String(format: "%.2f", perRead * 1_000_000)) µs")
        XCTAssertLessThan(perRead, 0.001)
    }

    // MARK: - Benchmarks

    private func median(_ samples: [TimeInterval]) -> TimeInterval {
        samples.sorted()[samples.count / 2]
    }

    /// One CLI process per command versus one `batch` process for all of them,
    /// against an in-process echo server on an explicit fixture socket.
    func testBatchAmortizesCLIStartupAcrossCommands() throws {
        guard let binary = ProcessInfo.processInfo.environment["GERALDINE_CLI_BINARY"],
              FileManager.default.isExecutableFile(atPath: binary) else {
            throw XCTSkip("Set GERALDINE_CLI_BINARY to the built geraldine executable.")
        }
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let (server, socket) = try echoServer(root)
        defer { server.stop() }
        let count = 20
        let input = root.appendingPathComponent("batch.ndjson")
        try String(repeating: #"["stats","cpu"]"# + "\n", count: count).write(to: input, atomically: true, encoding: .utf8)

        // posix_spawn + waitpid avoids Process's run-loop polling noise.
        func spawn(_ arguments: [String], stdin: URL?) -> TimeInterval {
            var argv: [UnsafeMutablePointer<CChar>?] = ([binary] + arguments).map { strdup($0) }
            argv.append(nil)
            defer { for pointer in argv { free(pointer) } }
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, stdin?.path ?? "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            var pid: pid_t = 0
            let start = Date()
            XCTAssertEqual(posix_spawn(&pid, binary, &actions, nil, &argv, environ), 0)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            XCTAssertEqual(status, 0)
            return Date().timeIntervalSince(start)
        }

        _ = spawn(["--json", "--socket", socket.path, "status"], stdin: nil)
        let separate = (0..<count).reduce(0) { total, _ in
            total + spawn(["--json", "--socket", socket.path, "stats", "cpu"], stdin: nil)
        }
        let batched = spawn(["--socket", socket.path, "batch"], stdin: input)
        print(String(format: "Track1 CLI %d commands: separate processes %.1f ms, one batch %.1f ms (%.1fx)",
                     count, separate * 1_000, batched * 1_000, separate / batched))
        XCTAssertLessThan(batched, separate)
    }

    func testKeptAliveRequestsAreFasterThanOneShotConnections() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let (server, socket) = try echoServer(root)
        defer { server.stop() }
        let client = ControlClient(socketURL: socket)
        let session = ControlSession(client: client)
        defer { session.close() }
        _ = try client.send(ControlRequest(command: "status"))
        _ = try session.send(ControlRequest(command: "status"))

        let count = 300
        var oneShot: [TimeInterval] = []
        var kept: [TimeInterval] = []
        for _ in 0..<count {
            var start = Date()
            XCTAssertTrue(try client.send(ControlRequest(command: "status")).ok)
            oneShot.append(Date().timeIntervalSince(start))
            start = Date()
            XCTAssertTrue(try session.send(ControlRequest(command: "status")).ok)
            kept.append(Date().timeIntervalSince(start))
        }
        print(String(format: "Track1 socket median: one-shot %.1f µs, kept-alive %.1f µs (%d requests each)",
                     median(oneShot) * 1_000_000, median(kept) * 1_000_000, count))
        XCTAssertLessThan(median(kept), median(oneShot))
    }
}
