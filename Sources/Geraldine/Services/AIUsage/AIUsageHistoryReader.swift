// Provider accounting adapted from T3 Code (MIT), revision c0f9e3618495.
// Copyright (c) 2026 T3 Tools Inc. See Resources/Licenses/T3Code.txt.
import Darwin
import Foundation
import SQLite3

struct AIHistoryReader: Sendable {
    var home: URL
    var environment: [String: String] = ProcessInfo.processInfo.environment

    func directories(_ identity: AIUsageIdentity) -> [URL] {
        func path(_ variable: String, fallback: String) -> URL {
            guard let value = environment[variable], !value.isEmpty else { return home.appendingPathComponent(fallback) }
            return expand(value)
        }
        switch identity.provider {
        case .claude, .codex:
            let name = identity.provider.rawValue
            let base = identity.accountKey.isEmpty
                ? path(name == "claude" ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME", fallback: ".\(name)")
                : home.appendingPathComponent(".\(name)-\(identity.accountKey)")
            return name == "claude"
                ? [base.appendingPathComponent("projects")]
                : [base.appendingPathComponent("sessions"), base.appendingPathComponent("archived_sessions")]
        case .grok:
            return [path("GROK_HOME", fallback: ".grok").appendingPathComponent("sessions")]
        case .pi:
            if let dir = environment["PI_CODING_AGENT_SESSION_DIR"], !dir.isEmpty { return [expand(dir)] }
            return [path("PI_CODING_AGENT_DIR", fallback: ".pi/agent").appendingPathComponent("sessions")]
        case .opencode:
            if let dirs = environment["OPENCODE_DATA_DIR"], !dirs.isEmpty {
                return dirs.split(separator: ",").map { expand(String($0)) }
            }
            return [path("XDG_DATA_HOME", fallback: ".local/share").appendingPathComponent("opencode")]
        case .antigravity:
            let roots = environment["ANTIGRAVITY_DATA_DIR"]?.split(separator: ",").map { expand(String($0)) }
                ?? [".gemini/antigravity", ".gemini/antigravity-cli", ".gemini/antigravity-ide",
                    ".gemini/antigravity-backup", ".config/antigravity"].map { home.appendingPathComponent($0) }
            return roots.map { root in
                let nested = root.appendingPathComponent("conversations")
                return FileManager.default.fileExists(atPath: nested.path) ? nested : root
            }
        case .muse:
            return museHome().map { [$0.appendingPathComponent("sessions")] } ?? []
        case .cursor:
            return []
        }
    }

    private func expand(_ raw: String) -> URL {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))) }
        return URL(fileURLWithPath: path)
    }

    private func museHome() -> URL? {
        guard let executable = AgentCLI.executable(named: "muse", homeDirectory: home) else { return nil }
        let request = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"geraldine","version":"1"},"capabilities":{"requestedCapabilities":[]}}}"#
        guard let reply = AgentCLI.exchange(
            executable: executable,
            arguments: ["serve", "--disable-shell", "--disable-write", "--no-session-log"],
            homeDirectory: home, workingDirectory: home, requests: [(1, request)], timeout: CodexCLIUsage().timeout
        ),
            let json = AIUsageJSON.object(from: reply),
            let path = HistoryJSON.object(json["result"])["museHome"] as? String, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path)
    }

    private struct Candidate {
        let url: URL
        let path: String
        let isDB: Bool
        let stamp: AIHistoryFileCache.FileStamp?
    }

    func read(_ identity: AIUsageIdentity, directory: URL? = nil) throws -> AIHistoryRead {
        let roots = directory.map { [$0] } ?? directories(identity)
        let fm = FileManager.default
        let scope = "\(identity.provider.rawValue)|\(identity.accountKey)|\(directory?.path ?? home.path)"
        var seenPaths = Set<String>()
        var ordered: [Candidate] = []
        var directoryFailures = 0
        var found = false
        var allStamped = true

        for root in roots {
            try Task.checkCancellation()
            guard fm.fileExists(atPath: root.path) else { continue }
            found = true
            // Resolve symlinked roots once; symlinks inside each root are skipped during walk.
            let resolvedRoot = root.resolvingSymlinksInPath()
            guard let files = fm.enumerator(
                at: resolvedRoot,
                includingPropertiesForKeys: Self.fileKeyList,
                options: [],
                errorHandler: { _, _ in directoryFailures += 1; return true }
            ) else { directoryFailures += 1; continue }

            var rootCandidates: [Candidate] = []
            for case let file as URL in files {
                try Task.checkCancellation()
                guard let info = try? file.resourceValues(forKeys: Self.fileKeys) else { directoryFailures += 1; continue }
                guard info.isSymbolicLink != true else { files.skipDescendants(); continue }
                guard info.isRegularFile == true else { continue }
                let path = file.path
                guard seenPaths.insert(path).inserted else { continue }
                let isDB = path.hasSuffix(".db")
                let stamp = Self.stamp(from: info, path: path, isDB: isDB)
                if stamp == nil { allStamped = false }
                rootCandidates.append(Candidate(url: file, path: path, isDB: isDB, stamp: stamp))
            }
            // Native OpenCode databases take precedence over stale legacy JSON copies.
            rootCandidates.sort { $0.isDB != $1.isDB ? $0.isDB : $0.path < $1.path }
            ordered.append(contentsOf: rootCandidates)
        }

        let snapshot: AIHistoryFileCache.ScopeSnapshot? = allStamped
            ? AIHistoryFileCache.ScopeSnapshot(
                files: ordered.map { AIHistoryFileCache.FileSnapshot(path: $0.path, stamp: $0.stamp!) },
                found: found,
                directoryFailures: directoryFailures
            )
            : nil

        let previous = AIHistoryFileCache.shared.scopeState(for: scope)
        if let snapshot, let previous, previous.snapshot == snapshot, let cachedRead = previous.read {
            return cachedRead
        }

        let previousEntries = previous?.entries ?? [:]
        var parsed: [String: AIHistoryFileCache.Entry] = [:]
        parsed.reserveCapacity(ordered.count)
        var records: [AIHistoryRecord] = []
        var failures = directoryFailures
        var allCached = snapshot != nil

        for candidate in ordered {
            try Task.checkCancellation()
            if let stamp = candidate.stamp, let cached = previousEntries[candidate.path], cached.stamp == stamp {
                records += cached.records
                failures += cached.failures
                parsed[candidate.path] = cached
                continue
            }
            var fileRecords: [AIHistoryRecord] = []
            var fileFailures = 0
            do {
                try parse(candidate.url, provider: identity.provider, into: &fileRecords, failures: &fileFailures)
                if let stamp = candidate.stamp {
                    parsed[candidate.path] = AIHistoryFileCache.Entry(stamp: stamp, records: fileRecords, failures: fileFailures)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                fileFailures += 1
                allCached = false
            }
            records += fileRecords
            failures += fileFailures
        }

        let notice: String? = !found
            ? "Local history unavailable. Choose its history folder if it is stored elsewhere."
            : failures > 0 ? "Partial history: \(failures) unreadable or invalid records/sources were skipped." : nil
        let result = AIHistoryRead(
            records: Self.deduplicate(records, merge: identity.provider == .antigravity),
            source: "\(identity.provider.title) local history",
            notice: notice
        )
        AIHistoryFileCache.shared.replace(
            scope: scope,
            entries: parsed,
            snapshot: allCached ? snapshot : nil,
            read: allCached ? result : nil
        )
        return result
    }

    private static let fileKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey
    ]
    private static let fileKeyList = Array(fileKeys)

    private static func stamp(from values: URLResourceValues, path: String, isDB: Bool) -> AIHistoryFileCache.FileStamp? {
        guard let modified = values.contentModificationDate, let size = values.fileSize else { return nil }
        var stamp = AIHistoryFileCache.FileStamp(modified: modified.timeIntervalSinceReferenceDate, size: size)
        if isDB {
            var st = stat()
            if stat(path + "-wal", &st) == 0 {
                stamp.walModifiedSec = st.st_mtimespec.tv_sec
                stamp.walModifiedNsec = st.st_mtimespec.tv_nsec
                stamp.walSize = st.st_size
            }
        }
        return stamp
    }

    private func parse(_ file: URL, provider: AICodingProvider, into records: inout [AIHistoryRecord], failures: inout Int) throws {
        let ext = file.pathExtension
        if ext == "db", provider == .antigravity {
            records += try AntigravityHistory.read(file)
        } else if ext == "db", provider == .opencode, file.lastPathComponent.hasPrefix("opencode") {
            records += try openCodeDatabase(file)
        } else if ext == "json", provider == .opencode, file.path.contains("/storage/message/") {
            var parser = AIHistoryParser(provider: .opencode)
            if let row = AIUsageJSON.object(from: try Data(contentsOf: file)) { records += parser.parse(row) }
            else { failures += 1 }
        } else if ext == "jsonl", provider != .opencode, provider != .antigravity,
                  provider != .grok || file.lastPathComponent == "updates.jsonl",
                  provider != .muse || file.lastPathComponent == "session.jsonl" {
            var parser = AIHistoryParser(provider: provider)
            try Self.lines(file) { line in
                guard let row = AIUsageJSON.object(from: line) else { failures += 1; return }
                records += parser.parse(row)
            }
            failures += parser.malformed
        }
    }

    static func lines(_ file: URL, consume: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var buffer = Data()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            try Task.checkCancellation()
            buffer.append(chunk)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 10) {
                if newline > start { try consume(buffer[start..<newline]) }
                start = buffer.index(after: newline)
            }
            if start == buffer.endIndex {
                buffer.removeAll(keepingCapacity: true)
            } else if start > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<start)
            }
        }
        // An incomplete live append is retried on refresh, never treated as a zero-usage event.
        if !buffer.isEmpty, AIUsageJSON.object(from: buffer) != nil { try consume(buffer) }
    }

    static func deduplicate(_ input: [AIHistoryRecord], merge: Bool = false) -> [AIHistoryRecord] {
        if !merge {
            var seen = Set<String>()
            seen.reserveCapacity(input.count)
            var result: [AIHistoryRecord] = []
            result.reserveCapacity(input.count)
            for record in input where record.tokens.total > 0 || record.reportedCost != nil {
                if record.keys.contains(where: { seen.contains($0) }) { continue }
                for key in record.keys { seen.insert(key) }
                result.append(record)
            }
            return result
        }
        var records: [Int: AIHistoryRecord] = [:], owners: [String: Int] = [:]
        var nextID = 0
        for record in input where record.tokens.total > 0 || record.reportedCost != nil {
            let matches = Set(record.keys.compactMap { owners[$0] }).sorted()
            let owner = matches.first ?? nextID
            nextID += 1
            if matches.isEmpty {
                records[owner] = record
            } else {
                var merged = record
                for key in matches {
                    guard let old = records.removeValue(forKey: key) else { continue }
                    merged.keys += old.keys
                    merged.date = min(merged.date, old.date)
                    merged.tokens = AIHistoryTokens(
                        input: max(merged.tokens.input, old.tokens.input),
                        cacheRead: max(merged.tokens.cacheRead, old.tokens.cacheRead),
                        cacheWrite: max(merged.tokens.cacheWrite, old.tokens.cacheWrite),
                        output: max(merged.tokens.output, old.tokens.output),
                        reasoning: max(merged.tokens.reasoning, old.tokens.reasoning)
                    )
                    if merged.model.contains("unknown") { merged.model = old.model; merged.rateModel = old.rateModel }
                }
                records[owner] = merged
            }
            for key in records[owner]?.keys ?? [] { owners[key] = owner }
        }
        return records.sorted { $0.key < $1.key }.map(\.value)
    }

    private func openCodeDatabase(_ file: URL) throws -> [AIHistoryRecord] {
        let db = try HistoryDatabase(file)
        var parser = AIHistoryParser(provider: .opencode), records: [AIHistoryRecord] = []
        let tables = try db.names("SELECT name FROM sqlite_master WHERE type = 'table'")
        guard tables.contains("message") || tables.contains("session_message") else { throw HistoryReadError.invalid }
        for table in ["message", "session_message"] where tables.contains(table) {
            let columns = try db.names("SELECT name FROM pragma_table_info('\(table)')")
            let time = columns.contains("time_created") ? "time_created" : "NULL"
            let filter = table == "session_message" ? " WHERE type = 'assistant'" : ""
            try db.rows("SELECT id, data, \(time) FROM \(table)\(filter)") { statement in
                guard let data = HistoryDatabase.data(statement, 1), var row = AIUsageJSON.object(from: data) else {
                    throw HistoryReadError.invalid
                }
                if row["id"] == nil { row["id"] = HistoryDatabase.string(statement, 0) }
                if row["time"] == nil, sqlite3_column_type(statement, 2) != SQLITE_NULL {
                    row["time"] = ["created": sqlite3_column_double(statement, 2)]
                }
                records += parser.parse(row)
            }
        }
        return records
    }
}

enum HistoryReadError: Error { case invalid }

/// In-memory cache of parsed history files and deduplicated scope reads, keyed
/// by file modification time and size (plus SQLite WAL). Raw transcript records
/// are never written to disk.
final class AIHistoryFileCache: @unchecked Sendable {
    struct FileStamp: Equatable, Sendable {
        var modified: TimeInterval
        var size: Int
        var walModifiedSec: Int = 0
        var walModifiedNsec: Int = 0
        var walSize: Int64 = 0
    }

    struct FileSnapshot: Equatable, Sendable {
        var path: String
        var stamp: FileStamp
    }

    struct ScopeSnapshot: Equatable, Sendable {
        var files: [FileSnapshot]
        var found: Bool
        var directoryFailures: Int
    }

    struct Entry: Sendable {
        var stamp: FileStamp
        var records: [AIHistoryRecord]
        var failures: Int
    }

    struct ScopeState: Sendable {
        var entries: [String: Entry]
        var snapshot: ScopeSnapshot?
        var read: AIHistoryRead?
    }

    static let shared = AIHistoryFileCache()
    private let lock = NSLock()
    private var scopes: [String: ScopeState] = [:]

    func scopeState(for scope: String) -> ScopeState? {
        lock.withLock { scopes[scope] }
    }

    func replace(scope: String, entries: [String: Entry], snapshot: ScopeSnapshot?, read: AIHistoryRead?) {
        lock.withLock { scopes[scope] = ScopeState(entries: entries, snapshot: snapshot, read: read) }
    }
}

final class HistoryDatabase {
    private var db: OpaquePointer?

    init(_ file: URL) throws {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil; throw HistoryReadError.invalid
        }
    }

    deinit {
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        sqlite3_close(db)
    }

    func rows(_ query: String, consume: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw HistoryReadError.invalid
        }
        defer { sqlite3_finalize(statement) }
        while true {
            try Task.checkCancellation()
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { throw HistoryReadError.invalid }
            try consume(statement)
        }
    }

    func names(_ query: String) throws -> Set<String> {
        var names = Set<String>()
        try rows(query) { if let name = Self.string($0, 0) { names.insert(name) } }
        return names
    }

    static func string(_ statement: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    static func data(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
}
