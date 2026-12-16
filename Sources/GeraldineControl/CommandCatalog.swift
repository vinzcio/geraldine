import Foundation

public struct CommandArgument: Codable, Equatable, Sendable {
    public var name: String
    public var type: String
    public var required: Bool
    public var description: String

    public init(name: String, type: String, required: Bool, description: String) {
        self.name = name; self.type = type; self.required = required; self.description = description
    }
}

public struct CommandDefinition: Codable, Equatable, Sendable {
    public var name: String
    public var summary: String
    public var usage: String
    public var subcommands: [String]
    public var arguments: [CommandArgument]
    public var needsRunningApp: Bool
    public var sideEffects: [String]

    public init(
        name: String, summary: String, usage: String, subcommands: [String] = [],
        arguments: [CommandArgument] = [], needsRunningApp: Bool = true, sideEffects: [String] = []
    ) {
        self.name = name; self.summary = summary; self.usage = usage; self.subcommands = subcommands
        self.arguments = arguments; self.needsRunningApp = needsRunningApp; self.sideEffects = sideEffects
    }
}

public enum GeraldinePages {
    public static let all = [
        "dashboard", "smartCare", "activity", "codingUsage", "storage", "battery",
        "keepAwake", "appearance", "calendar", "cleanup", "largeFiles", "uninstaller",
        "powerTools", "privacy", "loginItems", "maintenance", "updater",
        "permissions", "settings"
    ]
}

struct UsageError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Grammar

/// One wire option shared by CLI parsing and server-side request validation.
struct CommandOption {
    let key: String
    var flags: [String] = []
    var fixed: String?
    var implies: [String: String] = [:]
    var strict = false
    var cliOnly = false
    var need = "a value"
    var wireNeed: String?
    var accepts: (String) -> Bool = { !$0.isEmpty }
    var fromCLI: (String) throws -> String = { $0 }
}

/// One accepted positional shape. Empty slot lists accept any string.
struct CommandForm {
    let slots: [[String]]
    var options: Set<String> = []

    func matches(_ arguments: [String]) -> Bool {
        arguments.count == slots.count && zip(slots, arguments).allSatisfy { $0.isEmpty || $0.contains($1) }
    }
}

/// Single description of a control command's request shape shared by CLI and server.
struct CommandGrammar {
    var forms: [CommandForm]
    var options: [CommandOption] = []
    let hint: String
    var check: ([String], [String: String]) -> String? = { _, _ in nil }

    func error(command: String, arguments: [String], options values: [String: String]) -> String? {
        guard let form = forms.first(where: { $0.matches(arguments) }) else { return hint }
        let unknown = Set(values.keys).subtracting(form.options).sorted()
        guard unknown.isEmpty else { return "Unknown option(s) for \(command): \(unknown.joined(separator: ", "))." }
        for option in options where !option.cliOnly {
            if let value = values[option.key], !option.accepts(value) {
                return "\(option.key) must be \(option.wireNeed ?? option.need)."
            }
        }
        return check(arguments, values)
    }

    func parse(command: String, tokens: [String]) throws -> (arguments: [String], options: [String: String]) {
        var arguments: [String] = []
        var values: [String: String] = [:]
        var strictKeys: Set<String> = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]; index += 1
            guard !options.isEmpty, token.hasPrefix("--") else { arguments.append(token); continue }
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = parts[0]
            guard let option = options.first(where: { $0.flags.contains(name) }) else {
                throw UsageError("Unknown \(command) option \"\(token)\".")
            }
            let value: String
            if let fixed = option.fixed {
                guard parts.count == 1 else { throw UsageError("\(name) takes no value.") }
                value = fixed
            } else {
                let raw: String? = parts.count == 2 ? parts[1] : index < tokens.count ? tokens[index] : nil
                if parts.count == 1 { index += 1 }
                guard let raw, !raw.isEmpty, !raw.hasPrefix("-") else { throw UsageError("\(name) needs \(option.need).") }
                do { value = try option.fromCLI(raw) } catch { throw UsageError(error.localizedDescription) }
                guard option.accepts(value) else { throw UsageError("\(name) needs \(option.need).") }
            }
            for (key, setting) in [(option.key, value)] + option.implies.map({ ($0.key, $0.value) }) {
                if values[key] != nil, option.strict || strictKeys.contains(key) {
                    throw UsageError("\(name) repeats or conflicts with an earlier option.")
                }
                if option.strict { strictKeys.insert(key) }
                values[key] = setting
            }
        }
        return (arguments, values)
    }
}

/// Validates every socket request against the shared grammar before dispatching to any controller.
public enum ControlRequestValidation {
    public static func processSampleLimit(top: Int) -> Int? {
        guard top > 0 else { return nil }
        let (count, overflow) = top.multipliedReportingOverflow(by: 2)
        return overflow ? nil : max(count, 20)
    }

    public static func positiveSeconds(_ raw: String) -> TimeInterval? {
        guard let seconds = Double(raw), seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    public static func durationSeconds(_ raw: String) -> TimeInterval? {
        guard let seconds = positiveSeconds(raw), Int(exactly: seconds.rounded(.up)) != nil else { return nil }
        return seconds
    }

    public static func largeFileMinimumBytes(megabytes: Int) -> UInt64? {
        guard megabytes > 0, let value = UInt64(exactly: megabytes) else { return nil }
        let (bytes, overflow) = value.multipliedReportingOverflow(by: 1_000_000)
        return overflow ? nil : bytes
    }

    public static func error(for request: ControlRequest) -> String? {
        guard request.protocolVersion == ControlProtocol.version else { return "Unsupported control protocol version." }
        guard let grammar = CommandCatalog.grammar(for: request.command) else {
            return "Unknown control command \"\(request.command)\"."
        }
        return grammar.error(command: request.command, arguments: request.arguments, options: request.options)
    }
}

// MARK: - Catalog

public enum CommandCatalog {
    public static let version = "0.1.0"

    private struct Entry {
        let definition: CommandDefinition
        /// Nil for commands handled locally by the CLI and never sent over the socket.
        let grammar: CommandGrammar?
    }

    private static func arg(_ name: String, _ type: String, _ description: String, required: Bool = false) -> CommandArgument {
        CommandArgument(name: name, type: type, required: required, description: description)
    }

    private static func entry(
        _ name: String, _ summary: String, usage: String, subcommands: [String] = [],
        arguments: [CommandArgument] = [], app: Bool = true, effects: [String] = [], grammar: CommandGrammar?
    ) -> Entry {
        Entry(definition: CommandDefinition(name: name, summary: summary, usage: usage, subcommands: subcommands,
                                            arguments: arguments, needsRunningApp: app, sideEffects: effects),
              grammar: grammar)
    }

    private static let globalArguments: [CommandArgument] = [
        arg("--json", "boolean", "Emit one schemaVersion 1 envelope per result; errors go to stderr."),
        arg("--socket", "path", "Socket path (value required). Explicit endpoints never launch or fall back to the installed app."),
        arg("--timeout", "number", "Finite positive seconds for an entire request, including launch/retry. No implicit deadline; watch applies this to each sample request."),
        arg("--launch", "boolean", "For app requests on the default endpoint, ask macOS to launch a closed app and retry once immediately. Readiness must be confirmed; local commands need no launch."),
        arg("--help", "boolean", "Show overview or command help without executing an action; alias -h."),
        arg("--version", "boolean", "Show helper/protocol/schema versions with no command or action arguments; alias -v."),
        arg("--no-color", "boolean", "Accepted for scripts; output contains no ANSI color.")
    ]

    private static let metrics = ["cpu", "memory", "gpu", "network", "battery", "thermal", "storage", "all"]
    private static let trueWhenSupplied = (need: "true when supplied", accepts: { (value: String) in value == "true" })

    private static let cacheArguments: [CommandArgument] = [
        arg("--cached", "boolean", "Return the app's most recent completed scan result instead of rescanning when available."),
        arg("--max-age", "number", "Finite positive seconds for maximum cached scan age; implies --cached.")
    ]

    private static let cacheOptions: [CommandOption] = [
        CommandOption(key: "cached", flags: ["--cached"], fixed: "true", need: trueWhenSupplied.need, accepts: trueWhenSupplied.accepts),
        CommandOption(key: "maxAge", flags: ["--max-age"], implies: ["cached": "true"],
                      need: "a finite positive number of seconds", accepts: { ControlRequestValidation.positiveSeconds($0) != nil })
    ]

    private static func readOnly(_ name: String, _ verb: String, _ summary: String, _ effect: String) -> Entry {
        entry(name, summary, usage: "geraldine \(name) \(verb) [--cached] [--max-age SECONDS] [--json]", subcommands: [verb],
              arguments: [arg("action", "enum", "\(verb) (read-only)", required: true)] + cacheArguments, effects: [effect],
              grammar: CommandGrammar(forms: [CommandForm(slots: [[verb]], options: ["cached", "maxAge"])],
                                      options: cacheOptions, hint: "Use `geraldine \(name) \(verb) [--cached] [--max-age SECONDS]`."))
    }

    private static func bare(_ name: String, _ summary: String) -> Entry {
        entry(name, summary, usage: "geraldine \(name) [--json]",
              grammar: CommandGrammar(forms: [CommandForm(slots: [])], hint: "\(name) takes no arguments."))
    }

    private static let entries: [Entry] = [
        entry("status", "Show app, Keep Awake, Stay Active, assertions, and live vitals.",
              usage: "geraldine [status] [--fresh] [--json]",
              arguments: [arg("--fresh", "boolean", "Ask macOS for launch-at-login now (about 90 ms) instead of the app's revalidated cache.")],
              grammar: CommandGrammar(
                forms: [CommandForm(slots: [], options: ["fresh"])],
                options: [CommandOption(key: "fresh", flags: ["--fresh"], fixed: "true", need: trueWhenSupplied.need, accepts: trueWhenSupplied.accepts)],
                hint: "Use `geraldine status [--fresh]`.")),
        entry("awake", "Turn Keep Awake on, off, or toggle it.",
              usage: "geraldine awake on [--for 90m | --indefinitely] | off | toggle [--json]", subcommands: ["on", "off", "toggle"],
              arguments: [
                arg("action", "enum", "on, off, or toggle", required: true),
                arg("--for", "duration", "Duration for on/toggle, such as 90m or 1h30m. Finite positive seconds round up to the app's whole-second representation."),
                arg("--indefinitely", "boolean", "Use no expiry for on/toggle; alias --forever.")
              ],
              effects: ["Creates or releases IOPM power assertions."],
              grammar: CommandGrammar(
                forms: [CommandForm(slots: [["on", "toggle"]], options: ["duration"]), CommandForm(slots: [["off"]])],
                options: [
                    CommandOption(key: "duration", flags: ["--for"], need: "a duration such as 90m",
                                  wireNeed: "finite positive seconds representable by the duration display, or indefinitely",
                                  accepts: { $0 == "indefinitely" || ControlRequestValidation.durationSeconds($0) != nil },
                                  fromCLI: { try wireDuration(DurationParser.parse($0)) }),
                    CommandOption(key: "duration", flags: ["--indefinitely", "--forever"], fixed: "indefinitely")
                ],
                hint: "Use `geraldine awake on|off|toggle`; only on and toggle take --for or --indefinitely.")),
        entry("stay-active", "Turn idle activity simulation on or off, or change its delay.",
              usage: "geraldine stay-active on|off | stay-active delay <1|2|5> [--json]", subcommands: ["on", "off", "delay"],
              arguments: [
                arg("action", "enum", "on, off, or delay", required: true),
                arg("minutes", "integer", "Required after delay: 1, 2, or 5, matching the app's existing choices.")
              ],
              effects: ["Starts or stops synthetic input pulses while Keep Awake is active."],
              grammar: CommandGrammar(forms: [CommandForm(slots: [["on", "off"]]), CommandForm(slots: [["delay"], ["1", "2", "5"]])],
                                      hint: "Use `geraldine stay-active on|off` or `stay-active delay 1|2|5`.")),
        entry("settings", "List/read saved settings offline on the default endpoint; changes and virtual settings need the running app.",
              usage: "geraldine settings list | get <key> | set <key> <value> [--json]", subcommands: ["list", "get", "set"],
              arguments: [
                arg("action", "enum", "list, get, or set. list/get can read saved preferences without the app; explicit endpoints disable this fallback.", required: true),
                arg("key", "string", "Required for get/set; a key from the settings catalog."),
                arg("value", "typed value", "Required for set; boolean, integer, enumeration, string, or JSON according to the setting definition.")
              ],
              effects: ["set applies immediately through the running app and persists to its preferences; list/get never write."],
              grammar: CommandGrammar(
                forms: [CommandForm(slots: [["list"]]), CommandForm(slots: [["get"], []]), CommandForm(slots: [["set"], [], []])],
                hint: "Use `geraldine settings list|get <key>|set <key> <value>`.",
                check: { arguments, _ in
                    guard arguments.count > 1 else { return nil }
                    guard let definition = SettingsCatalog.definition(for: arguments[1]) else {
                        return arguments[0] == "get" ? "settings get needs a known key; run `geraldine settings list`."
                                                     : "settings set needs a known key and a value."
                    }
                    guard arguments[0] == "set" else { return nil }
                    guard !definition.readOnly else { return "\"\(definition.key)\" is read-only." }
                    do { _ = try SettingsCatalog.parse(arguments[2], for: definition); return nil }
                    catch { return error.localizedDescription }
                })),
        entry("widgets", "Inspect or edit the popover widget layout.",
              usage: "geraldine widgets list|show|hide|size|move|reset [--json]", subcommands: ["list", "show", "hide", "size", "move", "reset"],
              arguments: [
                arg("action", "enum", "list, show, hide, size, move, or reset", required: true),
                arg("id", "string", "Required for show/hide/size/move; an id returned by widgets list."),
                arg("size", "enum", "Required after widgets size <id>: small, medium, or large."),
                arg("--front", "boolean", "For move, place the widget first (also the existing default)."),
                arg("--before", "string", "For move, the following widget id is required; mutually exclusive with --front.")
              ],
              effects: ["Changes the popover layout and the live menu-bar metric."],
              grammar: CommandGrammar(
                forms: [
                    CommandForm(slots: [["list", "reset"]]), CommandForm(slots: [["show", "hide"], []]),
                    CommandForm(slots: [["move"], []], options: ["position", "before"]),
                    CommandForm(slots: [["size"], [], ["small", "medium", "large"]])
                ],
                options: [
                    CommandOption(key: "position", flags: ["--front"], fixed: "front", strict: true),
                    CommandOption(key: "before", flags: ["--before"], implies: ["position": "before"], strict: true, need: "a widget id")
                ],
                hint: "Use `geraldine widgets list|reset|show <id>|hide <id>|size <id> small|medium|large|move <id> [--front | --before <id>]`.",
                check: { arguments, options in
                    let position = options["position"] ?? "front"
                    return arguments.first != "move" || (["front", "before"].contains(position) && (position == "before") == (options["before"] != nil))
                        ? nil : "widgets move needs front, or before with a widget id."
                })),
        entry("stats", "Read one live metric or all of them, optionally watching.",
              usage: "geraldine stats [cpu|memory|gpu|network|battery|thermal|storage|all] [--watch <seconds>] [--json]",
              arguments: [
                arg("metric", "enum", "cpu, memory, gpu, network, battery, thermal, storage, or all (default all)"),
                arg("--watch", "number", "Finite positive interval in seconds required when supplied; repeat cached samples with one JSON envelope per line.")
              ],
              grammar: CommandGrammar(
                forms: [CommandForm(slots: [], options: ["watch"]), CommandForm(slots: [metrics], options: ["watch"])],
                options: [
                    CommandOption(key: "watch", flags: ["--watch"], strict: true, cliOnly: true,
                                  need: "a finite positive interval in seconds",
                                  accepts: { ControlRequestValidation.durationSeconds($0) != nil }),
                    CommandOption(key: "watch", need: trueWhenSupplied.need, accepts: trueWhenSupplied.accepts)
                ],
                hint: "Use `geraldine stats [metric] [--watch <seconds>]`.")),
        entry("processes", "Show the busiest processes by CPU or memory.",
              usage: "geraldine processes [--top N] [--sort cpu|memory] [--json]",
              arguments: [
                arg("--top", "integer", "Positive count (default 10), with an overflow-safe doubled app sampling count."),
                arg("--sort", "enum", "cpu (default) or memory; value required when supplied.")
              ],
              grammar: CommandGrammar(
                forms: [CommandForm(slots: [], options: ["top", "sort"])],
                options: [
                    CommandOption(key: "top", flags: ["--top"], need: "a positive integer with a representable sampling count",
                                  accepts: { Int($0).flatMap(ControlRequestValidation.processSampleLimit(top:)) != nil }),
                    CommandOption(key: "sort", flags: ["--sort"], need: "cpu or memory", accepts: { ["cpu", "memory"].contains($0) })
                ],
                hint: "Use `geraldine processes [--top N] [--sort cpu|memory]`.")),
        entry("usage", "Show coding-assistant remaining usage and reset windows.",
              usage: "geraldine usage [--refresh] [--json]",
              arguments: [arg("--refresh", "boolean", "Refresh enabled accounts in the background and return cached values immediately.")],
              effects: ["--refresh runs enabled accounts' official provider CLIs using existing sign-ins; those CLIs may contact their providers and update local usage caches. Geraldine issues no usage HTTP requests and reads no Keychain."],
              grammar: CommandGrammar(
                forms: [CommandForm(slots: [], options: ["refresh"])],
                options: [CommandOption(key: "refresh", flags: ["--refresh"], fixed: "true", need: trueWhenSupplied.need, accepts: trueWhenSupplied.accepts)],
                hint: "Use `geraldine usage [--refresh]`.")),
        bare("devices", "List external drives, iOS devices, and Bluetooth peripherals."),
        bare("permissions", "Report Full Disk Access, Accessibility, Screen Recording, and location."),
        entry("open", "Navigate the main window to a page.", usage: "geraldine open [page] [--json]",
              arguments: [arg("page", "enum", GeraldinePages.all.joined(separator: ", "))],
              effects: ["Shows and focuses the main window."],
              grammar: CommandGrammar(forms: [CommandForm(slots: []), CommandForm(slots: [GeraldinePages.all])],
                                      hint: "Use `geraldine open [page]` with one of: \(GeraldinePages.all.joined(separator: ", ")).")),
        bare("doctor", "Check installed app presence, PATH, CLI/app identity, socket handshake, permissions, and Keep Awake. Offline diagnostics report unavailable control."),
        readOnly("cleanup", "scan", "Scan caches, logs, Trash, and old installers without deleting anything.", "Reads user folders; never deletes."),
        entry("large-files", "Find large and old files without moving them.",
              usage: "geraldine large-files scan [--path DIR] [--min-size MB] [--cached] [--max-age SECONDS] [--json]", subcommands: ["scan"],
              arguments: [
                arg("action", "enum", "scan (read-only)", required: true),
                arg("--path", "path", "Folder to scan (value required); otherwise the existing app scanner's selected/default folder."),
                arg("--min-size", "integer", "Positive decimal megabytes representable as UInt64 bytes; the app scanner's existing minimum applies when omitted.")
              ] + cacheArguments,
              effects: ["Reads the selected folder; never deletes."],
              grammar: CommandGrammar(
                forms: [CommandForm(slots: [["scan"]], options: ["path", "minSizeMB", "cached", "maxAge"])],
                options: [
                    CommandOption(key: "path", flags: ["--path"], need: "a folder", accepts: { !$0.isEmpty && !$0.utf8.contains(0) }),
                    CommandOption(key: "minSizeMB", flags: ["--min-size"], need: "positive integer megabytes representable in bytes",
                                  accepts: { Int($0).flatMap(ControlRequestValidation.largeFileMinimumBytes(megabytes:)) != nil })
                ] + cacheOptions,
                hint: "Use `geraldine large-files scan [--path DIR] [--min-size MB] [--cached] [--max-age SECONDS]`.")),
        readOnly("storage", "scan", "Measure storage categories on the startup volume.", "Reads folder sizes; never deletes."),
        readOnly("smart-care", "scan", "Run the Smart Care health scan without queuing actions.", "Reads disk and memory state; never changes anything."),
        readOnly("privacy", "scan", "Scan browser caches, cookies, and history without deleting them.", "Reads browser data sizes; never deletes."),
        readOnly("uninstaller", "list", "List installed applications and their sizes.", "Reads application bundles; never uninstalls."),
        readOnly("login-items", "list", "List launch agents and daemons without changing them.", "Reads property lists; never changes launchd state."),
        entry("commands", "Print the machine-readable command catalog.", usage: "geraldine commands [--json]", app: false, grammar: nil),
        entry("install-cli", "Symlink this helper into a directory on PATH.", usage: "geraldine install-cli [--dir DIR] [--json]",
              arguments: [arg("--dir", "path", "Installation directory (value required), default ~/.local/bin; creates a symlink to this resolved helper.")],
              app: false, effects: ["Creates or updates a Geraldine helper symlink; preserves unrelated destinations."], grammar: nil),
        entry("batch", "Run many commands over kept-alive app connections, reading one JSON argument array per stdin line.",
              usage: "geraldine batch [--parallel] [--json] < requests.ndjson",
              arguments: [
                arg("--parallel", "boolean", "Run read-only lines concurrently (up to 8 kept-alive connections), emitting envelopes in input order and serializing mutating commands as barriers."),
                arg("line", "JSON array", "One command per line, such as [\"stats\",\"cpu\"]; each answers with one JSON envelope on stdout, in order. --socket belongs on batch itself and --watch is not available.")
              ],
              effects: ["Each line has exactly the side effects of the same standalone command."], grammar: nil),
        entry("help", "Show the command overview or help for one command.", usage: "geraldine help [command] [--json]",
              arguments: [arg("command", "enum", "A command name from this catalog; omitted for the overview.")], app: false, grammar: nil)
    ]

    public static let commands: [CommandDefinition] = entries.map {
        var command = $0.definition; command.arguments += globalArguments; return command
    }

    private static let byName = Dictionary(uniqueKeysWithValues: commands.map { ($0.name, $0) })
    private static let grammars = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
        entry.grammar.map { (entry.definition.name, $0) }
    })

    public static func command(named name: String) -> CommandDefinition? { byName[name] }
    static func grammar(for name: String) -> CommandGrammar? { grammars[name] }

    /// Encoded once: the catalog is static for the life of the process.
    public static let jsonValue: JSONValue = (try? ControlCoding.compact.encode(commands))
        .flatMap { try? ControlCoding.decoder.decode(JSONValue.self, from: $0) } ?? .array([])

    static func wireDuration(_ duration: AwakeDuration) throws -> String {
        switch duration {
        case .indefinite: return "indefinitely"
        case .seconds(let seconds):
            guard seconds.isFinite, seconds > 0, let rounded = Int(exactly: seconds.rounded(.up)) else {
                throw UsageError("Duration must be finite positive seconds representable by the app.")
            }
            return String(rounded)
        }
    }
}
