import Darwin
import Foundation
import XCTest
@testable import GeraldineControl
@testable import Geraldine

final class Neon4AgentControlPerfTests: XCTestCase {
    private struct NoHistory: MonitorHistoryStoring {
        func load() -> MonitorHistorySnapshot? { nil }
        func save(_ snapshot: MonitorHistorySnapshot) throws {}
    }

    private final class OutputLines: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ chunk: String) { lock.withLock { text += chunk } }
        var io: CommandLineIO { CommandLineIO(out: { self.append($0) }, err: { self.append($0) }, isTTY: false) }
        var lines: [String] { lock.withLock { text.split(separator: "\n").map(String.init) } }
        var raw: String { lock.withLock { text } }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ initial: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = initial }
        func now() -> Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    private actor AsyncGate {
        private var released = false
        private var entryCount = 0
        private var entryWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        private var throwingWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

        func suspendCancellable(onCancelFlag: @escaping @Sendable () -> Void = {}) async throws {
            entryCount += 1
            entryWaiters = entryWaiters.filter { item in
                if entryCount >= item.target { item.continuation.resume(); return false }
                return true
            }
            if released { return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    if released { continuation.resume(); return }
                    throwingWaiters[id] = continuation
                }
            } onCancel: {
                onCancelFlag()
                Task { await self.cancelWaiter(id) }
            }
        }

        private func cancelWaiter(_ id: UUID) {
            throwingWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }

        func waitForEntries(_ target: Int) async {
            if entryCount >= target { return }
            await withCheckedContinuation { entryWaiters.append((target, $0)) }
        }

        func release() {
            released = true
            let pending = Array(throwingWaiters.values)
            throwingWaiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        @discardableResult func increment() -> Int { lock.withLock { count += 1; return count } }
        var value: Int { lock.withLock { count } }
    }

    // MARK: - 1. Scan cache grammar & validation

    func testScanCacheGrammarAcceptsBothFlagOrdersAndRejectsInvalidMaxAge() throws {
        let scans: [(String, String)] = [
            ("cleanup", "scan"), ("storage", "scan"), ("smart-care", "scan"),
            ("privacy", "scan"), ("uninstaller", "list"), ("login-items", "list"),
            ("large-files", "scan")
        ]
        for (command, verb) in scans {
            let grammar = try XCTUnwrap(CommandCatalog.grammar(for: command))
            let cachedOnly = try grammar.parse(command: command, tokens: [verb, "--cached"])
            XCTAssertEqual(cachedOnly.options, ["cached": "true"], command)
            XCTAssertNil(grammar.error(command: command, arguments: cachedOnly.arguments, options: cachedOnly.options))

            let maxAgeOnly = try grammar.parse(command: command, tokens: [verb, "--max-age", "60"])
            XCTAssertEqual(maxAgeOnly.options, ["cached": "true", "maxAge": "60"], command)
            XCTAssertNil(grammar.error(command: command, arguments: maxAgeOnly.arguments, options: maxAgeOnly.options))

            let forward = try grammar.parse(command: command, tokens: [verb, "--cached", "--max-age", "60"])
            let reverse = try grammar.parse(command: command, tokens: [verb, "--max-age", "60", "--cached"])
            XCTAssertEqual(forward.options, ["cached": "true", "maxAge": "60"], command)
            XCTAssertEqual(reverse.options, ["cached": "true", "maxAge": "60"], command)

            let huge = try grammar.parse(command: command, tokens: [verb, "--max-age=1e100"])
            XCTAssertNil(grammar.error(command: command, arguments: huge.arguments, options: huge.options))

            XCTAssertThrowsError(try grammar.parse(command: command, tokens: [verb, "--cached=true"]), command)
            XCTAssertThrowsError(try grammar.parse(command: command, tokens: [verb, "--cached=no"]), command)

            for bad in ["0", "-1", "nan", "inf", "-inf", "1e309", "1e-324", "abc"] {
                XCTAssertThrowsError(try grammar.parse(command: command, tokens: [verb, "--max-age", bad]), "\(command) \(bad)")
                XCTAssertNotNil(ControlRequestValidation.error(for: ControlRequest(
                    command: command, arguments: [verb], options: ["cached": "true", "maxAge": bad]
                )), "\(command) wire \(bad)")
            }
            XCTAssertNotNil(ControlRequestValidation.error(for: ControlRequest(
                command: command, arguments: [verb], options: ["cached": "false"]
            )), command)
        }
    }

    // MARK: - 2. Scan cache hit / miss / TTL / deleted dir + latency

    @MainActor
    func testLargeFilesScanCacheHitMissTTLAliasAndDeletedDirectory() async throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let subdir = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        let bigFile = root.appendingPathComponent("fixture.bin")
        try Data(repeating: 0x5A, count: 1_050_000).write(to: bigFile)

        let clock = MutableClock()
        let host = ControlHost()
        host.scanCache = ControlScanCache(maxEntries: 8, now: { clock.now() })

        let first = await host.handle(ControlRequest(
            command: "large-files", arguments: ["scan"], options: ["path": root.path, "minSizeMB": "1"]
        ))
        XCTAssertTrue(first.ok)
        XCTAssertEqual(first.result?["cached"], .bool(false))
        let firstISO = ControlFormat.iso(clock.now())
        XCTAssertEqual(first.result?["cachedAt"], .string(firstISO))
        XCTAssertFalse(first.text?.contains(where: { $0.hasPrefix("Cached result from ") }) ?? false)

        // Advance within TTL and read through an unstandardized alias path.
        clock.advance(by: 60)
        let aliasPath = subdir.appendingPathComponent("..").path
        let hit = await host.handle(ControlRequest(
            command: "large-files", arguments: ["scan"],
            options: ["path": aliasPath, "minSizeMB": "1", "cached": "true", "maxAge": "60"]
        ))
        XCTAssertTrue(hit.ok)
        XCTAssertEqual(hit.result?["cached"], .bool(true))
        XCTAssertEqual(hit.result?["cachedAt"], .string(firstISO))
        XCTAssertEqual(hit.result?["root"], .string(URL(fileURLWithPath: aliasPath).path))
        XCTAssertEqual(hit.text?.last, "Cached result from \(firstISO).")

        // Measure repeated cache-hit latency.
        var samples: [TimeInterval] = []
        let cachedRequest = ControlRequest(
            command: "large-files", arguments: ["scan"],
            options: ["path": root.path, "minSizeMB": "1", "cached": "true"]
        )
        for _ in 0..<100 {
            let start = Date()
            let reply = await host.handle(cachedRequest)
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(reply.result?["cached"], .bool(true))
        }
        samples.sort()
        let medianUs = samples[samples.count / 2] * 1_000_000
        print(String(format: "Neon4 scan cache-hit median: %.2f µs (100 calls)", medianUs))
        XCTAssertLessThan(samples[samples.count / 2], 0.005)

        // Past maxAge -> cache miss and rescan.
        clock.advance(by: 0.001)
        let expired = await host.handle(ControlRequest(
            command: "large-files", arguments: ["scan"],
            options: ["path": root.path, "minSizeMB": "1", "cached": "true", "maxAge": "60"]
        ))
        XCTAssertTrue(expired.ok)
        XCTAssertEqual(expired.result?["cached"], .bool(false))
        XCTAssertEqual(expired.result?["cachedAt"], .string(ControlFormat.iso(clock.now())))

        // Deleting the directory must still report pathNotFound even with --cached.
        try FileManager.default.removeItem(at: root)
        let missing = await host.handle(cachedRequest)
        XCTAssertFalse(missing.ok)
        XCTAssertEqual(missing.error?.code, .usage)

        // Replacing with a regular file must report notADirectory even with --cached.
        try Data("file".utf8).write(to: root)
        let notDir = await host.handle(cachedRequest)
        XCTAssertFalse(notDir.ok)
        XCTAssertEqual(notDir.error?.code, .usage)

        // Pre-cancelled scan task returns .failed (not .usage).
        let cancelledDir = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: cancelledDir) }
        let cancelledTask = Task { @MainActor in
            await Task.yield()
            return await host.handle(ControlRequest(
                command: "large-files", arguments: ["scan"], options: ["path": cancelledDir.path, "minSizeMB": "1"]
            ))
        }
        cancelledTask.cancel()
        let cancelledReply = await cancelledTask.value
        XCTAssertFalse(cancelledReply.ok)
        XCTAssertEqual(cancelledReply.error?.code, .failed)
    }

    // MARK: - 3. Single-flight coalescing, cancellation, diagnostics filtering, eviction

    @MainActor
    func testScanCacheSingleFlightCoalescingPartialAndFullCancellation() async throws {
        let clock = MutableClock()
        let cache = ControlScanCache(maxEntries: 8, now: { clock.now() })
        let key = ControlScanKey(command: "cleanup")

        // 5 concurrent identical requests run execute() once.
        let gate1 = AsyncGate()
        let runs1 = AtomicCounter()
        let tasks = (0..<5).map { _ in
            Task { @MainActor in
                try await cache.resolve(key: key, useCache: true, maxAge: nil) {
                    runs1.increment()
                    try await gate1.suspendCancellable()
                    return ControlOutput(result: .object(["value": .int(42)]), text: ["ok"])
                }
            }
        }
        await gate1.waitForEntries(1)
        await gate1.release()
        for task in tasks {
            let resolved = try await task.value
            XCTAssertFalse(resolved.cached)
            XCTAssertEqual(resolved.entry.output.result["value"], .int(42))
        }
        XCTAssertEqual(runs1.value, 1)

        // Partial cancellation: cancelling one of two waiters leaves underlying task running.
        let gate2 = AsyncGate()
        let taskCancelled = AtomicCounter()
        let key2 = ControlScanKey(command: "privacy")
        let waiterA = Task { @MainActor in
            try await cache.resolve(key: key2, useCache: false, maxAge: nil) {
                try await gate2.suspendCancellable { taskCancelled.increment() }
                return ControlOutput(result: .object(["v": .string("done")]), text: ["done"])
            }
        }
        await gate2.waitForEntries(1)
        let waiterB = Task { @MainActor in
            try await cache.resolve(key: key2, useCache: false, maxAge: nil) {
                XCTFail("waiterB should coalesce onto waiterA's flight")
                return ControlOutput(result: .object([:]), text: [])
            }
        }
        await Task.yield()
        waiterA.cancel()
        do {
            _ = try await waiterA.value
            XCTFail("waiterA should throw CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(taskCancelled.value, 0, "underlying scan must stay alive while waiterB waits")
        await gate2.release()
        let resultB = try await waiterB.value
        XCTAssertEqual(resultB.entry.output.result["v"], .string("done"))
        XCTAssertEqual(cache.count, 2)

        // Full cancellation: cancelling all waiters cancels underlying detached task and does not cache.
        let gate3 = AsyncGate()
        let cancelled3 = AtomicCounter()
        let key3 = ControlScanKey(command: "uninstaller")
        let w1 = Task { @MainActor in
            try await cache.resolve(key: key3, useCache: false, maxAge: nil) {
                try await gate3.suspendCancellable { cancelled3.increment() }
                return ControlOutput(result: .object(["never": .bool(true)]), text: [])
            }
        }
        await gate3.waitForEntries(1)
        let w2 = Task { @MainActor in
            try await cache.resolve(key: key3, useCache: false, maxAge: nil) {
                XCTFail("should coalesce")
                return ControlOutput(result: .object([:]), text: [])
            }
        }
        await Task.yield()
        w1.cancel()
        w2.cancel()
        for task in [w1, w2] {
            do {
                _ = try await task.value
                XCTFail("expected CancellationError")
            } catch is CancellationError {}
        }
        for _ in 0..<50 where cancelled3.value == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThanOrEqual(cancelled3.value, 1, "underlying task should cancel once all waiters leave")
        XCTAssertEqual(cache.count, 2, "cancelled flight must not populate cache")

        // Deallocating cache mid-flight must still resume waiter without leaking continuation.
        let gate4 = AsyncGate()
        let waiterDeinit: Task<(entry: ControlScanCache.Entry, cached: Bool), Error> = {
            let transient = ControlScanCache(maxEntries: 4, now: { clock.now() })
            return Task { @MainActor in
                try await transient.resolve(key: ControlScanKey(command: "storage"), useCache: false, maxAge: nil) {
                    try await gate4.suspendCancellable()
                    return ControlOutput(result: .object(["ok": .bool(true)]), text: [])
                }
            }
        }()
        await gate4.waitForEntries(1)
        await gate4.release()
        let settledAfterDeinit = try await waiterDeinit.value
        XCTAssertEqual(settledAfterDeinit.entry.output.result["ok"], .bool(true))
    }

    @MainActor
    func testScanCacheSkipsIncompleteOrFailedScansAndEvictsOldest() async throws {
        let clock = MutableClock()
        let cache = ControlScanCache(maxEntries: 2, now: { clock.now() })

        let cancelledDiag = ControlOutput(result: .object(["diagnostics": .object(["cancelled": .bool(true), "failure": .null])]), text: [])
        _ = try await cache.resolve(key: ControlScanKey(command: "cleanup"), useCache: false, maxAge: nil) { cancelledDiag }
        XCTAssertEqual(cache.count, 0)

        let failedDiag = ControlOutput(result: .object(["diagnostics": .object(["cancelled": .bool(false), "failure": .string("boom")])]), text: [])
        _ = try await cache.resolve(key: ControlScanKey(command: "privacy"), useCache: false, maxAge: nil) { failedDiag }
        XCTAssertEqual(cache.count, 0)

        let clean = ControlOutput(result: .object(["diagnostics": .object(["cancelled": .bool(false), "failure": .null])]), text: [])
        let keyA = ControlScanKey(command: "large-files", rootPath: "/a", minSizeMB: 1)
        let keyB = ControlScanKey(command: "large-files", rootPath: "/b", minSizeMB: 1)
        let keyC = ControlScanKey(command: "large-files", rootPath: "/c", minSizeMB: 1)

        _ = try await cache.resolve(key: keyA, useCache: false, maxAge: nil) { clean }
        clock.advance(by: 1)
        _ = try await cache.resolve(key: keyB, useCache: false, maxAge: nil) { clean }
        clock.advance(by: 1)
        // Refresh A so B becomes the oldest.
        _ = try await cache.resolve(key: keyA, useCache: false, maxAge: nil) { clean }
        clock.advance(by: 1)
        _ = try await cache.resolve(key: keyC, useCache: false, maxAge: nil) { clean }
        XCTAssertEqual(cache.count, 2)

        let hitA = try await cache.resolve(key: keyA, useCache: true, maxAge: nil) { XCTFail("A should hit"); return clean }
        let hitC = try await cache.resolve(key: keyC, useCache: true, maxAge: nil) { XCTFail("C should hit"); return clean }
        let missB = try await cache.resolve(key: keyB, useCache: true, maxAge: nil) { clean }
        XCTAssertTrue(hitA.cached)
        XCTAssertTrue(hitC.cached)
        XCTAssertFalse(missB.cached, "B should have been evicted")
    }

    // MARK: - 4. batch --parallel

    func testBatchParallelRejectsInvalidArguments() {
        let badArgs: [[String]] = [
            ["batch", "status"],
            ["batch", "--parallel", "status"],
            ["batch", "--parallel=yes"],
            ["batch", "--parallel", "--parallel"],
            ["batch", "--unknown"]
        ]
        for args in badArgs {
            let out = OutputLines()
            let deps = CommandLineDependencies(
                send: { request, _, _ in .success(for: request) },
                isAppRunning: { true }, launchApp: { _ in }, openURL: { _, _ in }, executableURL: { nil }
            )
            let code = GeraldineCommandLine.run(
                arguments: ["geraldine"] + args, environment: [:], io: out.io, dependencies: deps
            )
            XCTAssertEqual(code, 2, "\(args)")
        }
    }

    func testBatchParallelPreservesOrderLowestFailureAndBarrierSerialization() throws {
        let lock = NSLock()
        var activeReads = 0
        var maxConcurrentReads = 0
        var events: [String] = []
        var openedSessions = 0

        let inputLines = [
            #"["stats","cpu"]"#,            // 0: slow read (ok)
            #"["stats","memory"]"#,         // 1: medium read (fails code 3 / notRunning)
            "not valid json",               // 2: malformed (usage code 2 — completes immediately without barrier)
            #"["stats","gpu"]"#,            // 3: fast read (fails code 1 / failed)
            #"["settings","get","appShape"]"#, // 4: parallel-safe read
            #"["widgets","list"]"#,         // 5: parallel-safe read
            #"["usage"]"#,                  // 6: parallel-safe read (no --refresh)
            #"["awake","on","--for","5m"]"#,// 7: BARRIER
            #"["stats","storage"]"#,        // 8: post-barrier read
            #"["usage","--refresh"]"#,      // 9: BARRIER
            #"["stats","network"]"#,        // 10: post-barrier read
            #"["settings","set","appShape","menuBarOnly"]"#, // 11: BARRIER
            #"["stats","battery"]"#,        // 12: post-barrier read
            #"["widgets","show","cpu"]"#,   // 13: BARRIER
            #"["--launch","status"]"#       // 14: BARRIER
        ]
        var cursor = 0
        let out = OutputLines()
        let deps = CommandLineDependencies(
            send: { _, _, _ in XCTFail("should use openSession pool"); throw ControlClientError.unavailable(ENOENT) },
            isAppRunning: { true }, launchApp: { _ in }, openURL: { _, _ in }, executableURL: { nil },
            readLine: {
                guard cursor < inputLines.count else { return nil }
                defer { cursor += 1 }
                return inputLines[cursor]
            },
            openSession: { _ in
                lock.withLock { openedSessions += 1 }
                return { request, _ in
                    let isBarrier = request.command == "awake"
                        || (request.command == "usage" && request.options["refresh"] == "true")
                        || (request.command == "settings" && request.arguments.first == "set")
                        || (request.command == "widgets" && request.arguments.first == "show")
                        || request.command == "status"
                    if isBarrier {
                        lock.withLock {
                            XCTAssertEqual(activeReads, 0, "barrier \(request.command) overlapped with active read")
                            events.append("barrier-start:\(request.command)")
                        }
                        Thread.sleep(forTimeInterval: 0.01)
                        lock.withLock {
                            XCTAssertEqual(activeReads, 0)
                            events.append("barrier-end:\(request.command)")
                        }
                        return .success(for: request, result: .string(request.command))
                    }
                    let tag = ([request.command] + request.arguments).joined(separator: ":")
                    lock.withLock {
                        activeReads += 1
                        maxConcurrentReads = max(maxConcurrentReads, activeReads)
                        events.append("read-start:\(tag)")
                    }
                    switch tag {
                    case "stats:cpu": Thread.sleep(forTimeInterval: 0.06)
                    case "stats:memory": Thread.sleep(forTimeInterval: 0.04)
                    case "stats:gpu": Thread.sleep(forTimeInterval: 0.005)
                    default: Thread.sleep(forTimeInterval: 0.02)
                    }
                    lock.withLock {
                        activeReads -= 1
                        events.append("read-end:\(tag)")
                    }
                    if tag == "stats:memory" {
                        return .failure(for: request, code: .notRunning, message: "slow failure at index 1")
                    }
                    if tag == "stats:gpu" {
                        return .failure(for: request, code: .failed, message: "fast failure at index 3")
                    }
                    return .success(for: request, result: .string(tag))
                }
            }
        )
        let code = GeraldineCommandLine.run(
            arguments: ["geraldine", "batch", "--parallel"], environment: [:], io: out.io, dependencies: deps
        )
        // Index 1 failed with .notRunning (exit 3) even though index 2 (exit 2) and index 3 (exit 1) finished earlier.
        XCTAssertEqual(code, 3)
        XCTAssertGreaterThan(maxConcurrentReads, 1, "read-only lines should overlap in parallel mode")
        XCTAssertLessThanOrEqual(openedSessions, 8, "session pool must cap at 8 connections")

        let responses = try out.lines.map { try ControlCoding.decoder.decode(ControlResponse.self, from: Data($0.utf8)) }
        XCTAssertEqual(responses.count, inputLines.count)
        XCTAssertEqual(responses[0].result, .string("stats:cpu"))
        XCTAssertEqual(responses[1].error?.code, .notRunning)
        XCTAssertEqual(responses[2].error?.code, .usage)
        XCTAssertEqual(responses[3].error?.code, .failed)
        XCTAssertEqual(responses[4].result, .string("settings:get:appShape"))
        XCTAssertEqual(responses[5].result, .string("widgets:list"))
        XCTAssertEqual(responses[6].result, .string("usage"))
        XCTAssertEqual(responses[7].result, .string("awake"))
        XCTAssertEqual(responses[8].result, .string("stats:storage"))
        XCTAssertEqual(responses[9].result, .string("usage"))
        XCTAssertEqual(responses[10].result, .string("stats:network"))
        XCTAssertEqual(responses[11].result, .string("settings"))
        XCTAssertEqual(responses[12].result, .string("stats:battery"))
        XCTAssertEqual(responses[13].result, .string("widgets"))
        XCTAssertEqual(responses[14].result, .string("status"))

        // Every wave-1 read ended before awake barrier started; storage started after awake ended.
        let awakeStart = try XCTUnwrap(events.firstIndex(of: "barrier-start:awake"))
        let awakeEnd = try XCTUnwrap(events.firstIndex(of: "barrier-end:awake"))
        for tag in ["stats:cpu", "stats:memory", "stats:gpu", "settings:get:appShape", "widgets:list", "usage"] {
            XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "read-end:\(tag)")), awakeStart, tag)
        }
        XCTAssertGreaterThan(try XCTUnwrap(events.firstIndex(of: "read-start:stats:storage")), awakeEnd)
        _ = deps
    }

    func testBatchParallelSpeedupOverSerialAgainstSocketFixture() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appendingPathComponent("c.sock")
        let server = ControlServer(socketURL: socket) { request in
            try? await Task.sleep(nanoseconds: 35_000_000)
            return .success(for: request, result: .string(request.arguments.first ?? ""))
        }
        try server.start()
        defer { server.stop() }

        let count = 16
        let payload = (0..<count).map { _ in #"["stats","cpu"]"# }

        func runMode(parallel: Bool) -> TimeInterval {
            var index = 0
            var deps = CommandLineDependencies.live
            deps.readLine = {
                guard index < payload.count else { return nil }
                defer { index += 1 }
                return payload[index]
            }
            let out = OutputLines()
            let args = ["geraldine", "--socket", socket.path, "batch"] + (parallel ? ["--parallel"] : [])
            let start = Date()
            let code = GeraldineCommandLine.run(
                arguments: args, environment: [:], io: out.io, dependencies: deps
            )
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertEqual(code, 0)
            XCTAssertEqual(out.lines.count, count)
            return elapsed
        }

        let serial = runMode(parallel: false)
        let parallel = runMode(parallel: true)
        print(String(format: "Neon4 batch %d x 35ms requests: serial %.1f ms, parallel %.1f ms (%.2fx speedup)",
                     count, serial * 1_000, parallel * 1_000, serial / parallel))
        XCTAssertLessThan(parallel, serial * 0.5)

        if let binary = ProcessInfo.processInfo.environment["GERALDINE_CLI_BINARY"],
           FileManager.default.isExecutableFile(atPath: binary) {
            let input = root.appendingPathComponent("parallel.ndjson")
            try (payload.joined(separator: "\n") + "\n").write(to: input, atomically: true, encoding: .utf8)
            func spawnBatch(_ extra: [String]) -> TimeInterval {
                var argv: [UnsafeMutablePointer<CChar>?] = ([binary, "--socket", socket.path, "batch"] + extra).map { strdup($0) }
                argv.append(nil)
                defer { for p in argv { free(p) } }
                var actions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, input.path, O_RDONLY, 0)
                posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
                var pid: pid_t = 0
                let start = Date()
                XCTAssertEqual(posix_spawn(&pid, binary, &actions, nil, &argv, environ), 0)
                var status: Int32 = 0
                waitpid(pid, &status, 0)
                XCTAssertEqual(status, 0)
                return Date().timeIntervalSince(start)
            }
            let cliSerial = spawnBatch([])
            let cliParallel = spawnBatch(["--parallel"])
            print(String(format: "Neon4 built CLI batch %d x 35ms: serial %.1f ms, parallel %.1f ms (%.2fx speedup)",
                         count, cliSerial * 1_000, cliParallel * 1_000, cliSerial / cliParallel))
            XCTAssertLessThan(cliParallel, cliSerial * 0.5)
        }
    }

    // MARK: - 5. 200 pipelined requests & >300 KiB frame buffer release/reuse

    func testTwoHundredPipelinedRequestsAndLargeFrameBufferReuse() throws {
        let root = try AppReviewFixtureRoot.create()
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appendingPathComponent("c.sock")
        let server = ControlServer(socketURL: socket) { request in
            .success(for: request, result: .string(request.arguments.first ?? ""))
        }
        try server.start()
        defer { server.stop() }

        let fd = ControlSocketAddress.connect(path: socket.path, timeout: 2)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // 200 pipelined requests exceeding 64 KiB total to exercise cursor advance & compaction.
        let pad = String(repeating: "p", count: 350)
        let requests = (0..<200).map { ControlRequest(command: "stats", arguments: ["\($0)-\(pad)"], keepAlive: true) }
        var wire = Data()
        for req in requests {
            wire.append(try ControlCoding.compact.encode(req))
            wire.append(0x0A)
        }
        XCTAssertGreaterThan(wire.count, controlReadChunk)

        let start = Date()
        var offset = 0
        while offset < wire.count {
            let sent = wire.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), wire.count - offset, 0) }
            if sent < 0, errno == EINTR { continue }
            XCTAssertGreaterThan(sent, 0)
            offset += sent
        }
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var replies: [ControlResponse] = []
        while replies.count < requests.count {
            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            XCTAssertGreaterThan(n, 0)
            received.append(contentsOf: chunk[..<n])
            while let nl = received.firstIndex(of: 0x0A) {
                replies.append(try ControlCoding.decoder.decode(ControlResponse.self, from: received[received.startIndex..<nl]))
                received.removeSubrange(received.startIndex...nl)
            }
        }
        let burstMs = Date().timeIntervalSince(start) * 1_000
        print(String(format: "Neon4 200-request pipelined burst (%d KiB): %.2f ms", wire.count / 1024, burstMs))
        XCTAssertEqual(replies.map(\.id), requests.map(\.id))
        XCTAssertEqual(replies.map { $0.result?.stringValue }, requests.map(\.arguments.first))

        // >300 KiB frame (exceeds 4 * 64 KiB = 256 KiB release threshold) followed by small reuse on ControlSession.
        let session = ControlSession(client: ControlClient(socketURL: socket))
        defer { session.close() }
        let large = String(repeating: "L", count: 340_000)
        for round in 0..<2 {
            let bigReply = try session.send(ControlRequest(command: "status", arguments: [large]), timeout: 5)
            XCTAssertEqual(bigReply.result?.stringValue?.count, large.count, "round \(round)")
            let smallReply = try session.send(ControlRequest(command: "status", arguments: ["small-\(round)"]), timeout: 2)
            XCTAssertEqual(smallReply.result, .string("small-\(round)"))
            XCTAssertNil(smallReply.keepAlive)
        }
    }

    // MARK: - 6. stats <metric> parity with stats all

    @MainActor
    func testSingleMetricStatsMatchStatsAllInJSONAndText() async throws {
        let suite = "Neon4StatsParity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let monitor = SystemMonitor(defaults: defaults, historyStore: NoHistory(),
                                    performInitialRefresh: false, readDisplaysAsleep: { false })
        monitor.cpuUsage = 0.425
        monitor.memoryUsed = 9_600_000_000
        monitor.memoryTotal = 16_000_000_000
        monitor.diskUsed = 210_000_000_000
        monitor.diskTotal = 500_000_000_000
        monitor.netDown = 1_500_000
        monitor.netUp = 250_000
        monitor.hasBattery = true
        monitor.batteryLevel = 0.78
        monitor.batteryCharging = false
        monitor.batteryOnAC = false
        monitor.batteryMinutesToEmpty = 195
        monitor.batteryHealth = 0.94
        monitor.batteryCycles = 88

        let sampledAt = Date(timeIntervalSince1970: 1_800_000_123)
        var thermal = Thermal.Reading.empty
        thermal.cpu = 61.4
        thermal.peak = 68.2
        thermal.cpuSource = "SOC"
        monitor.applyThermal(thermal, sampledAt: sampledAt)
        monitor.applyGPU([GPUReading(id: 1, name: "Apple M3", activity: 0.35, counter: .device, poweredOff: false)], sampledAt: sampledAt)

        var monitorReads = 0
        let host = ControlHost(defaults: defaults, monitor: { monitorReads += 1; return monitor })
        let orderedMetrics = ["cpu", "memory", "gpu", "network", "battery", "thermal", "storage"]

        for unit in ["bytesPerSecond", "bitsPerSecond"] {
            defaults.set(unit, forKey: "networkRateUnit")
            monitorReads = 0
            let all = await host.handle(ControlRequest(command: "stats", arguments: ["all"]))
            XCTAssertTrue(all.ok)
            XCTAssertEqual(monitorReads, 1)
            let allLines = try XCTUnwrap(all.text)
            XCTAssertEqual(allLines.count, 8)
            XCTAssertTrue(allLines[5].hasPrefix("Temperature: "))
            XCTAssertTrue(allLines[7].hasPrefix("Uptime: "))

            for (index, metric) in orderedMetrics.enumerated() {
                monitorReads = 0
                let single = await host.handle(ControlRequest(command: "stats", arguments: [metric]))
                XCTAssertTrue(single.ok, "\(unit) \(metric)")
                XCTAssertEqual(monitorReads, 1, "\(metric) should fetch monitor once")
                XCTAssertEqual(single.result, .object([metric: try XCTUnwrap(all.result?[metric])]), "\(unit) \(metric) JSON mismatch")
                XCTAssertEqual(single.text, [allLines[index]], "\(unit) \(metric) text mismatch")
            }
        }
    }

    // MARK: - 7. LaunchAtLogin coalescing & invalidate()-during-revalidate()

    func testLaunchAtLoginCoalescesColdBurstAndHandlesInvalidateDuringRevalidate() async {
        // Part A: Cold-start burst coalesces 10 concurrent reads onto 1 query.
        let gateA = DispatchSemaphore(value: 0)
        let enteredA = DispatchSemaphore(value: 0)
        let readsA = AtomicCounter()
        let cacheA = LaunchAtLoginStatusCache(readStatus: {
            readsA.increment()
            enteredA.signal()
            gateA.wait()
            return true
        })
        let burst = (0..<10).map { _ in Task { await cacheA.value(fresh: false) } }
        XCTAssertEqual(enteredA.wait(timeout: .now() + 2), .success)
        try? await Task.sleep(nanoseconds: 25_000_000)
        gateA.signal()
        for task in burst {
            let value = await task.value
            XCTAssertTrue(value)
        }
        XCTAssertEqual(readsA.value, 1, "10 cold reads should coalesce onto one XPC ticket")
        XCTAssertEqual(cacheA.snapshot()?.enabled, true)

        // value(fresh: true) forces a new query even while warm.
        gateA.signal()
        let fresh = await cacheA.value(fresh: true)
        XCTAssertTrue(fresh)
        XCTAssertEqual(readsA.value, 2)

        // Part B: invalidate() while ticket 1 is in flight starts ticket 2,
        // ignores stale ticket 1 result, and resumes ticket 1's waiter with ticket 2's value.
        let entered1 = DispatchSemaphore(value: 0)
        let entered2 = DispatchSemaphore(value: 0)
        let release1 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        let callNum = AtomicCounter()
        let cacheB = LaunchAtLoginStatusCache(readStatus: {
            let n = callNum.increment()
            if n == 1 {
                entered1.signal()
                release1.wait()
                return false // stale
            }
            entered2.signal()
            release2.wait()
            return true // fresh post-invalidation
        })

        let waiter = Task { await cacheB.value(fresh: false) }
        XCTAssertEqual(entered1.wait(timeout: .now() + 2), .success)
        cacheB.invalidate()
        XCTAssertEqual(entered2.wait(timeout: .now() + 2), .success, "invalidate() must launch a new ticket even while a query is running")

        // Finish stale ticket 1 first: cache must remain empty (nil).
        release1.signal()
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertNil(cacheB.snapshot(), "stale ticket 1 must not populate cache after invalidate()")

        // Finish fresh ticket 2: cache becomes true and superseded waiter resumes with true.
        release2.signal()
        let waiterResult = await waiter.value
        XCTAssertTrue(waiterResult)
        XCTAssertEqual(cacheB.snapshot()?.enabled, true)

        // Part C: Reverse completion order (ticket 2 finishes before stale ticket 1).
        let cEntered1 = DispatchSemaphore(value: 0)
        let cEntered2 = DispatchSemaphore(value: 0)
        let cRelease1 = DispatchSemaphore(value: 0)
        let cRelease2 = DispatchSemaphore(value: 0)
        let cCalls = AtomicCounter()
        let cacheC = LaunchAtLoginStatusCache(readStatus: {
            if cCalls.increment() == 1 {
                cEntered1.signal(); cRelease1.wait(); return false
            }
            cEntered2.signal(); cRelease2.wait(); return true
        })
        let cWaiter = Task { await cacheC.value(fresh: false) }
        XCTAssertEqual(cEntered1.wait(timeout: .now() + 2), .success)
        cacheC.invalidate()
        XCTAssertEqual(cEntered2.wait(timeout: .now() + 2), .success)
        cRelease2.signal()
        let cValue = await cWaiter.value
        XCTAssertTrue(cValue)
        cRelease1.signal()
        try? await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(cacheC.snapshot()?.enabled, true, "late stale ticket 1 must not overwrite ticket 2")
    }

    // MARK: - 8. ISO8601 thread-safety, JSONValue, SettingsCatalog cache, CLIInstaller helper

    func testISOFormatThreadSafetyAndHelperContracts() async throws {
        let sample = Date(timeIntervalSince1970: 1_792_747_200)
        let expected = ISO8601DateFormatter().string(from: sample)
        XCTAssertEqual(ControlFormat.iso(sample), expected)
        await withTaskGroup(of: Void.self) { group in
            for offset in 0..<8 {
                group.addTask {
                    let target = sample.addingTimeInterval(Double(offset * 37))
                    let local = ISO8601DateFormatter().string(from: target)
                    for _ in 0..<200 {
                        XCTAssertEqual(ControlFormat.iso(target), local)
                    }
                }
            }
        }
        XCTAssertEqual(SettingsCatalog.definitionsJSON, .array(SettingsCatalog.definitions.map(\.json)))
        let helper = URL(fileURLWithPath: "/Applications/Geraldine.app/Contents/Helpers/geraldine")
        XCTAssertEqual(CLIInstaller.bundledAppURL(for: helper), URL(fileURLWithPath: "/Applications/Geraldine.app"))
        XCTAssertNil(CLIInstaller.bundledAppURL(for: URL(fileURLWithPath: "/usr/local/bin/geraldine")))
        XCTAssertEqual(ControlJSON.bytes(Double(4_096.9)), .int(4_096))
        XCTAssertEqual(ControlJSON.bytes(Double.nan), .int(0))
    }
}
