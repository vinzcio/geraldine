import Darwin
import Foundation

/// Drives an official agent TUI inside its own session with a PTY as its
/// controlling terminal so closing the master hangs it up on exit or crash.
enum AgentPTY {
    struct Step: Sendable {
        var afterContaining: String?
        var afterSeconds: TimeInterval
        var write: Data
    }

    struct PromptReply: Sendable {
        var containing: String
        var write: Data
    }

    private static let ansiReplacements: [(regex: NSRegularExpression, template: String)] = [
        // Cursor-positioned redraws contain no newlines; separate their text.
        (try! NSRegularExpression(pattern: #"\x{1B}\[[0-9;]*[Hf]"#), "\n"),
        // Any CSI sequence, including private forms like kitty keyboard `ESC[>1u`.
        (try! NSRegularExpression(pattern: #"\x{1B}\[[0-?]*[ -/]*[@-~]"#), ""),
        (try! NSRegularExpression(pattern: #"\x{1B}\][^\x{07}]*\x{07}"#), ""),
        (try! NSRegularExpression(pattern: #"\x{1B}[=>]"#), "")
    ]

    static func capture(
        executable: URL,
        arguments: [String],
        homeDirectory: URL,
        workingDirectory: URL? = nil,
        environment: [String: String] = [:],
        replyColorQuery: Bool = false,
        steps: [Step],
        promptReplies: [PromptReply] = [],
        stopContaining: [String],
        abortContaining: [String] = [],
        timeout: TimeInterval
    ) -> String {
        let master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0,
              let name = ptsname(master), let slaveName = String(cString: name, encoding: .utf8) else {
            if master >= 0 { close(master) }
            return ""
        }
        // Hold the slave open briefly so TIOCSWINSZ sticks before the child's first open.
        let sizer = open(slaveName, O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard sizer >= 0 else { close(master); return "" }
        var size = winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(sizer, TIOCSWINSZ, &size)
        _ = ioctl(master, TIOCSWINSZ, &size)

        var env = AgentCLI.environment(homeDirectory: homeDirectory)
        env.removeValue(forKey: "NO_COLOR")
        env.removeValue(forKey: "CI")
        env["COLUMNS"] = "120"
        env["LINES"] = "40"
        env["TERM"] = env["TERM"].flatMap { $0.isEmpty ? nil : $0 } ?? "xterm-256color"
        env["COLORTERM"] = env["COLORTERM"] ?? "truecolor"
        for (k, v) in environment { env[k] = v }

        let spawned = spawnSession(executable: executable, arguments: arguments, terminal: slaveName,
                                   directory: workingDirectory ?? homeDirectory, environment: env)
        close(sizer)
        guard let pid = spawned else { close(master); return "" }
        setNonBlocking(master)
        kill(pid, SIGWINCH)

        let started = Date()
        var collected = Data()
        var raw = "", plain = "", freshPlain = ""
        var fresh = 0, nextStep = 0
        var lastStepAt = started
        var answered = Set<Int>()
        var queries = QueryResponder()
        var reaped = false
        defer { finish(pid: pid, master: master, reaped: reaped) }

        func keystroke(_ data: Data) {
            writeMaster(master, data)
            lastStepAt = Date()
            fresh = collected.count
            freshPlain = ""
        }

        while Date().timeIntervalSince(started) < timeout {
            let chunk = readAvailable(master)
            if let chunk, !chunk.isEmpty {
                collected.append(chunk)
                raw = decode(collected)
                plain = stripANSI(raw)
                freshPlain = fresh == 0 ? plain : stripANSI(decode(collected.suffix(from: fresh)))
            } else if !isRunning(pid, reaped: &reaped) {
                if let rest = readAvailable(master) { collected.append(rest) }
                break
            } else if chunk == nil {
                AgentCLI.waitReadable(master, timeout: 0.05)
            } else {
                AgentCLI.waitForExit([pid], until: Date().addingTimeInterval(0.05))
            }

            if abortContaining.contains(where: { containsLoose(plain, $0) }) { break }
            for reply in queries.replies(for: raw, colorQuery: replyColorQuery) {
                writeMaster(master, reply)
            }
            if let index = promptReplies.indices.first(where: {
                !answered.contains($0) && containsLoose(freshPlain, promptReplies[$0].containing)
            }) {
                answered.insert(index)
                keystroke(promptReplies[index].write)
                continue
            }
            if nextStep < steps.count {
                let step = steps[nextStep]
                let matched = step.afterContaining.map { containsLoose(freshPlain, $0) } ?? true
                if matched, Date().timeIntervalSince(lastStepAt) >= step.afterSeconds {
                    keystroke(step.write)
                    nextStep += 1
                }
            } else if stopContaining.contains(where: { containsLoose(freshPlain, $0) }) {
                let drainUntil = Date().addingTimeInterval(0.9)
                while Date() < drainUntil {
                    guard let extra = readAvailable(master) else {
                        AgentCLI.waitReadable(master, timeout: drainUntil.timeIntervalSinceNow)
                        continue
                    }
                    guard !extra.isEmpty else { break }
                    collected.append(extra)
                }
                break
            }
        }
        return stripANSI(decode(collected))
    }

    /// Table-driven responder for terminal queries TUIs send before painting.
    struct QueryResponder {
        var cursor = false
        var version = false
        var color = false
        var deviceAttributes = false
        var kittyKeyboard = false
        var trustedDirectory = false

        private struct Rule {
            let flag: WritableKeyPath<QueryResponder, Bool>
            let requiresColorQuery: Bool
            let matches: (String) -> Bool
            let responses: [Data]
        }

        private static let rules: [Rule] = [
            Rule(flag: \.cursor, requiresColorQuery: false,
                 matches: { $0.contains("[6n") },
                 responses: [Data("\u{1b}[1;1R".utf8)]),
            Rule(flag: \.version, requiresColorQuery: false,
                 matches: { $0.contains("[>0q") },
                 responses: [Data("\u{1b}P>|xterm-256color\u{1b}\\".utf8)]),
            Rule(flag: \.deviceAttributes, requiresColorQuery: false,
                 matches: { $0.contains("\u{1b}[c") || $0.contains("\u{1b}[0c") },
                 responses: [Data("\u{1b}[?62;1;4;6;9;15;22;29c".utf8)]),
            Rule(flag: \.kittyKeyboard, requiresColorQuery: false,
                 matches: { $0.contains("[?u") },
                 responses: [Data("\u{1b}[?0u".utf8)]),
            Rule(flag: \.color, requiresColorQuery: true,
                 matches: { $0.contains("]11;?") },
                 responses: [Data("\u{1b}]11;rgb:1e1e/1e1e/1e1e\u{07}".utf8),
                             Data("\u{1b}]10;rgb:ffff/ffff/ffff\u{07}".utf8)]),
            Rule(flag: \.trustedDirectory, requiresColorQuery: false,
                 matches: { AgentPTY.containsLoose($0, "Do you trust the contents of this directory") },
                 responses: [Data("y\r".utf8)])
        ]

        mutating func replies(for text: String, colorQuery: Bool) -> [Data] {
            var out: [Data] = []
            for rule in Self.rules {
                if rule.requiresColorQuery && !colorQuery { continue }
                guard !self[keyPath: rule.flag], rule.matches(text) else { continue }
                self[keyPath: rule.flag] = true
                out.append(contentsOf: rule.responses)
            }
            return out
        }
    }

    private static func spawnSession(executable: URL, arguments: [String], terminal: String,
                                     directory: URL, environment: [String: String]) -> pid_t? {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, directory.path) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, terminal, O_RDWR, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO) == 0 else { return nil }
        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp) == 0 ? pid : nil
    }

    private static func isRunning(_ pid: pid_t, reaped: inout Bool) -> Bool {
        guard !reaped else { return false }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid || (result < 0 && errno == ECHILD) { reaped = true; return false }
        return true
    }

    /// Close master before waiting so output drain cannot block exit; SIGTERM then SIGKILL the group.
    private static func finish(pid: pid_t, master: Int32, reaped: Bool) {
        killpg(pid, SIGTERM)
        close(master)
        var reaped = reaped
        let grace = Date().addingTimeInterval(1)
        while Date() < grace {
            if isRunning(pid, reaped: &reaped) {
                AgentCLI.waitForExit([pid], until: min(grace, Date().addingTimeInterval(0.25)))
                continue
            }
            let members = groupMembers(pid)
            if members.isEmpty || killpg(pid, 0) != 0 { return }
            AgentCLI.waitForExit(members, until: grace)
        }
        killpg(pid, SIGKILL)
        if !reaped { kill(pid, SIGKILL) }
        guard !reaped else { return }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }

    private static func groupMembers(_ group: pid_t) -> [pid_t] {
        var members = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpgrppids(group, &members, Int32(members.count * MemoryLayout<pid_t>.stride))
        guard bytes > 0 else { return [] }
        return members.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }

    /// nil = nothing ready yet; empty = EOF.
    private static func readAvailable(_ fd: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
            raw.baseAddress.map { read(fd, $0, raw.count) } ?? -1
        }
        if count > 0 { return Data(buffer.prefix(count)) }
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return nil }
        return Data()
    }

    static func containsLoose(_ text: String, _ needle: String) -> Bool {
        if text.contains(needle) { return true }
        let target = needle.filter { !$0.isWhitespace && !$0.isNewline }
        guard !target.isEmpty else { return false }
        return text.filter { !$0.isWhitespace && !$0.isNewline }.contains(target)
    }

    private static func writeMaster(_ master: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress { _ = write(master, base, raw.count) }
        }
    }

    private static func decode(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    static func stripANSI(_ text: String) -> String {
        guard text.utf8.contains(0x1B) else { return text }
        var stripped = text
        for entry in ansiReplacements {
            stripped = entry.regex.stringByReplacingMatches(
                in: stripped, range: NSRange(stripped.startIndex..., in: stripped), withTemplate: entry.template
            )
        }
        return stripped
    }
}
