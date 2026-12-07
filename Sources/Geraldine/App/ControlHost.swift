import AppKit
import Foundation
import GeraldineControl

/// The app-side endpoint for `geraldine`. It owns one Unix-domain socket, answers
/// newline-JSON requests on the main actor, and touches only existing controllers.
/// Starting the server is best-effort: a failed bind must never stop the app.
///
/// Mutations and controller reads stay on the main actor. Slow read-only work
/// (IOPM assertion queries, the launch-at-login XPC, scans, process sampling)
/// runs on detached tasks, so one agent request never stalls the UI.
@MainActor
final class ControlHost {
    static let shared = ControlHost()

    private var server: ControlServer?
    private var activationObserver: NSObjectProtocol?
    private(set) var startupError: String?
    private let keepAwakeProvider: @MainActor () -> KeepAwakeController
    private let monitorProvider: @MainActor () -> SystemMonitor
    private let usageProvider: @MainActor () -> AIUsageMonitor
    /// Injected snapshots run on the main actor; nil queries IOPM off it.
    private let assertionOverride: (() -> PowerAssertionSnapshot)?
    private let sampleProcesses: (Int) async -> [ProcUsage]
    private let defaults: UserDefaults
    private let controlSettings: ControlSettings

    /// Lazy providers keep isolated handler tests on the production dispatch
    /// path without initializing AppState.shared or any unrelated controllers.
    init(
        defaults: UserDefaults = .standard,
        keepAwake: @escaping @MainActor () -> KeepAwakeController = { AppState.shared.keepAwake },
        monitor: @escaping @MainActor () -> SystemMonitor = { AppState.shared.monitor },
        usage: @escaping @MainActor () -> AIUsageMonitor = { AppState.shared.aiUsage },
        assertions: (() -> PowerAssertionSnapshot)? = nil,
        sampleProcesses: @escaping (Int) async -> [ProcUsage] = { limit in
            await Task.detached(priority: .userInitiated) { ProcessSampler.sample(limit: limit) }.value
        }
    ) {
        self.defaults = defaults
        keepAwakeProvider = keepAwake
        monitorProvider = monitor
        usageProvider = usage
        assertionOverride = assertions
        self.sampleProcesses = sampleProcesses
        controlSettings = ControlSettings(defaults: defaults, keepAwake: keepAwake)
    }

    var socketPath: String {
        server?.socketURL.path ?? Self.socketURL.path
    }

    private static var socketURL: URL {
        ControlEndpoint.socketURL(supportFolderName: SupportDirectory.folderName)
    }

    var isRunning: Bool { server?.isRunning == true }

    // MARK: - Lifecycle

    func start() {
        guard server == nil else { return }
        let server = ControlServer(socketURL: Self.socketURL) { [weak self] request in
            guard let self else {
                return ControlResponse.localFailure(
                    command: request.command,
                    code: .failed,
                    message: "Geraldine's control host is unavailable.",
                    hint: "Reopen Geraldine."
                )
            }
            return await self.handle(request)
        }
        do {
            try server.start()
            self.server = server
            startupError = nil
        } catch {
            startupError = error.localizedDescription
            NSLog("Geraldine control socket unavailable: %@", error.localizedDescription)
        }
        // The launch-at-login cache has no change notification from macOS, so
        // coming to the front (often after System Settings) drops it.
        LaunchAtLogin.invalidate()
        activationObserver = activationObserver ?? NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in LaunchAtLogin.invalidate() }
    }

    func stop() {
        server?.stop()
        server = nil
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    // MARK: - Dispatch

    /// Every request is checked against the shared command grammar before any
    /// controller, provider, or sampler is touched.
    func handle(_ request: ControlRequest) async -> ControlResponse {
        if let error = ControlRequestValidation.error(for: request) {
            return usageFailure(request, error)
        }
        switch request.command {
        case "status": return await status(request)
        case "awake": return await awake(request)
        case "stay-active": return stayActive(request)
        case "settings": return await settings(request)
        case "widgets": return widgets(request)
        case "stats": return stats(request)
        case "processes": return await processes(request)
        case "usage": return usage(request)
        case "devices": return devices(request)
        case "permissions": return permissions(request)
        case "open": return open(request)
        case "doctor": return await doctor(request)
        default: return await scan(request)
        }
    }

    private func usageFailure(_ request: ControlRequest, _ message: String) -> ControlResponse {
        ControlResponse.usageFailure(id: request.id, command: request.command, message: message)
    }

    private func currentAssertions() async -> PowerAssertionSnapshot {
        if let assertionOverride { return assertionOverride() }
        return await Task.detached(priority: .userInitiated) { PowerAssertionSnapshot.current() }.value
    }

    // MARK: - Status

    /// Shared by status and doctor without resolving AppState or controllers.
    static func appIdentityJSON(build: BuildInfo = .current) -> [String: JSONValue] {
        [
            "name": .string("Geraldine"),
            "version": .string(build.version),
            "build": .string(build.bundleVersion),
            "configuration": .string(build.configuration),
            "commit": .string(build.commit),
            "shortCommit": .string(build.shortCommit),
            "isDirty": .bool(build.isDirty),
            "builtAt": .string(build.builtAt)
        ]
    }

    /// `launchAtLogin` is the revalidated cache described on `LaunchAtLogin`;
    /// `launchAtLoginCheckedAt` says when macOS last answered, and `--fresh`
    /// asks again now.
    private func status(_ request: ControlRequest) async -> ControlResponse {
        let assertions = await currentAssertions()
        let launchAtLogin = await LaunchAtLogin.value(fresh: request.options["fresh"] == "true")
        let state = AppState.shared
        let keepAwake = keepAwakeProvider()
        let build = BuildInfo.current

        var keepAwakeObject = keepAwakeJSON(keepAwake, assertions: assertions)
        keepAwakeObject["allowDisplaySleep"] = .bool(keepAwake.allowDisplaySleep)
        keepAwakeObject["deactivateOnBattery"] = .bool(keepAwake.deactivateOnBattery)
        keepAwakeObject["pauseWhenScreenLocked"] = .bool(keepAwake.pauseWhenScreenLocked)
        keepAwakeObject["idleActivityStatusLine"] = .string(keepAwake.idleActivityStatusLine)
        keepAwakeObject["progressFraction"] = ControlJSON.optionalNumber(keepAwake.progressFraction)

        var app = Self.appIdentityJSON(build: build)
        app["pid"] = .int(Int(getpid()))
        app["appShape"] = .string(state.appShape.rawValue)
        app["launchAtLogin"] = .bool(launchAtLogin)
        app["launchAtLoginCheckedAt"] = ControlJSON.date(LaunchAtLogin.checkedAt)
        app["socket"] = .string(socketPath)
        app["fullDiskAccess"] = .bool(state.hasFullDiskAccess)
        app["accessibility"] = .bool(state.hasAccessibility)
        let result = JSONValue.object([
            "app": .object(app),
            "keepAwake": .object(keepAwakeObject),
            "stayActive": stayActiveJSON(keepAwake),
            "vitals": vitalsJSON(includeAll: true)
        ])

        var text = [
            "Geraldine \(build.version) (running, pid \(getpid())) — \(state.appShape.label)",
            "Keep Awake: \(keepAwake.statusLine)"
        ]
        if keepAwake.isActive {
            text.append("            \(keepAwake.endTimeLine)")
        }
        text.append("Stay Active: \(keepAwake.idleActivityStatusLine)")
        text.append(assertions.humanLine)
        text.append(vitalsText(includeAll: true).joined(separator: " · "))
        return ControlResponse.success(for: request, text: text, result: result, warnings: vitalsWarnings())
    }

    private func stayActiveJSON(_ keepAwake: KeepAwakeController) -> JSONValue {
        .object([
            "enabled": .bool(keepAwake.simulateIdleActivity),
            "delayMinutes": .int(keepAwake.idleActivityDelayMinutes),
            "phase": .string(String(describing: keepAwake.idleActivityPhase)),
            "needsAccessibility": .bool(keepAwake.idleActivityNeedsAccessibility),
            "statusLine": .string(keepAwake.idleActivityStatusLine),
            "lastPulse": ControlJSON.date(keepAwake.idleActivityLastPulse),
            "lastUserInput": ControlJSON.date(keepAwake.idleActivityLastUserInput),
            "error": ControlJSON.string(keepAwake.idleActivityError)
        ])
    }

    /// The Keep Awake fields `awake` returns; `status` adds its policy fields.
    private func keepAwakeJSON(_ keepAwake: KeepAwakeController, assertions: PowerAssertionSnapshot) -> [String: JSONValue] {
        [
            "active": .bool(keepAwake.isActive),
            "paused": .bool(keepAwake.isPaused),
            "statusLine": .string(keepAwake.statusLine),
            "endTimeLine": .string(keepAwake.endTimeLine),
            "remainingSeconds": ControlJSON.optionalNumber(keepAwake.remaining),
            "activeUntil": ControlJSON.date(keepAwake.activeUntil),
            "defaultDuration": .string(keepAwake.defaultDuration.rawValue),
            "assertions": assertions.json,
            "pauseReason": ControlJSON.string(keepAwake.pauseReason),
            "lastError": ControlJSON.string(keepAwake.lastError)
        ]
    }

    // MARK: - Keep Awake

    private func awake(_ request: ControlRequest) async -> ControlResponse {
        let keepAwake = keepAwakeProvider()
        let requestedDuration: TimeInterval?
        switch request.options["duration"] {
        case nil:
            requestedDuration = keepAwake.defaultDuration.seconds
        case "indefinitely":
            requestedDuration = nil
        case let raw?:
            guard let seconds = ControlRequestValidation.durationSeconds(raw) else {
                return usageFailure(request, "The duration must be seconds or \"indefinitely\".")
            }
            requestedDuration = seconds
        }

        switch request.arguments.first {
        case "off":
            keepAwake.deactivate()
        case "toggle" where keepAwake.isActive:
            keepAwake.deactivate()
        default:
            keepAwake.activate(duration: requestedDuration)
        }

        if let error = keepAwake.lastError, !keepAwake.isActive {
            return ControlResponse.failure(
                for: request,
                code: .failed,
                message: error,
                hint: "Run `geraldine status` for the current policy state.",
                text: ["Keep Awake stayed off: \(error)"]
            )
        }

        let assertions = await currentAssertions()
        var text = ["Keep Awake: \(keepAwake.statusLine)"]
        if keepAwake.isActive { text.append(keepAwake.endTimeLine) }
        text.append(assertions.humanLine)
        return ControlResponse.success(for: request, text: text, result: .object(keepAwakeJSON(keepAwake, assertions: assertions)))
    }

    private func stayActive(_ request: ControlRequest) -> ControlResponse {
        let keepAwake = keepAwakeProvider()
        let subcommand = request.arguments[0]
        switch subcommand {
        case "on":
            keepAwake.simulateIdleActivity = true
            keepAwake.refreshIdleActivityAccess(prompt: false)
        case "off":
            keepAwake.simulateIdleActivity = false
        default:
            guard let minutes = Int(request.arguments[1]),
                  KeepAwakeController.idleActivityDelayOptions.contains(minutes) else {
                return usageFailure(request, "stay-active delay needs 1, 2, or 5 minutes.")
            }
            keepAwake.idleActivityDelayMinutes = minutes
        }

        let result = stayActiveJSON(keepAwake)
        if subcommand == "on", keepAwake.idleActivityNeedsAccessibility {
            return ControlResponse(
                id: request.id,
                command: request.command,
                ok: false,
                text: [
                    "Stay Active is enabled, but macOS is blocking synthetic input.",
                    "Grant Accessibility access, then run `geraldine stay-active on` again."
                ],
                result: result,
                error: ControlErrorPayload(
                    code: .permission,
                    message: "Accessibility access is missing, so Stay Active cannot pulse.",
                    hint: "Open System Settings > Privacy & Security > Accessibility and allow Geraldine."
                )
            )
        }

        var text = ["Stay Active: \(keepAwake.idleActivityStatusLine)"]
        if keepAwake.simulateIdleActivity {
            let minutes = keepAwake.idleActivityDelayMinutes
            text.append("Delay: \(minutes) minute\(minutes == 1 ? "" : "s") of idle time.")
        }
        return ControlResponse.success(for: request, text: text, result: result)
    }

    // MARK: - Settings and widgets

    private func settings(_ request: ControlRequest) async -> ControlResponse {
        let arguments = request.arguments
        // launchAtLogin is the one setting backed by a slow XPC query: list
        // warms the cache and get/set refresh it, both off the main actor.
        if arguments.count > 1, arguments[1] == "launchAtLogin" {
            _ = await LaunchAtLogin.value(fresh: true)
        } else if arguments[0] == "list" {
            _ = await LaunchAtLogin.value(fresh: false)
        }

        switch arguments[0] {
        case "list":
            let values = controlSettings.snapshot()
            let result = JSONValue.object([
                "appRunning": .bool(true),
                "settings": .object(values),
                "definitions": controlSettings.definitionsValue()
            ])
            let text = ["Live settings from the running app."] + SettingsCatalog.definitions.map { definition in
                "\(definition.key) = \(values[definition.key]?.displayString ?? "null")"
            }
            return ControlResponse.success(for: request, text: text, result: result)

        case "get":
            guard let definition = SettingsCatalog.definition(for: arguments[1]) else {
                return usageFailure(request, "settings get needs a known key; run `geraldine settings list`.")
            }
            let value = controlSettings.value(for: definition)
            let result = JSONValue.object([
                "key": .string(definition.key),
                "value": value,
                "kind": .string(definition.kind.rawValue),
                "options": .array(definition.options.map(JSONValue.string)),
                "requiresRunningApp": .bool(definition.requiresRunningApp),
                "readOnly": .bool(definition.readOnly)
            ])
            return ControlResponse.success(for: request, text: ["\(definition.key) = \(value.displayString)"], result: result)

        default:
            let key = arguments[1]
            do {
                let change = try controlSettings.set(key: key, rawValue: arguments[2])
                let result = JSONValue.object([
                    "key": .string(key),
                    "previousValue": change.previous,
                    "value": change.current,
                    "changed": .bool(change.previous != change.current)
                ])
                return ControlResponse.success(
                    for: request,
                    text: ["\(key): \(change.previous.displayString) → \(change.current.displayString)", "Applied live and saved."],
                    result: result
                )
            } catch ControlSettingsError.readOnly(let key) {
                return ControlResponse.failure(for: request, code: .usage, message: ControlSettingsError.readOnly(key).localizedDescription,
                                               hint: "Read-only settings cannot be changed.")
            } catch ControlSettingsError.unknownKey(let key) {
                return usageFailure(request, ControlSettingsError.unknownKey(key).localizedDescription)
            } catch ControlSettingsError.invalidValue(_, let message) {
                return ControlResponse.failure(for: request, code: .usage, message: message,
                                               hint: "Run `geraldine settings list` for allowed values.")
            } catch {
                return ControlResponse.failure(for: request, code: .failed, message: error.localizedDescription)
            }
        }
    }

    private func widgets(_ request: ControlRequest) -> ControlResponse {
        do {
            let outcome = try controlSettings.widgetsAction(
                subcommand: request.arguments[0],
                arguments: request.arguments,
                options: request.options
            )
            return ControlResponse.success(for: request, text: outcome.text, result: outcome.result)
        } catch let error as ControlWidgetError {
            return usageFailure(request, error.localizedDescription)
        } catch {
            return ControlResponse.failure(for: request, code: .failed, message: error.localizedDescription)
        }
    }

    // MARK: - Stats

    private func stats(_ request: ControlRequest) -> ControlResponse {
        let metric = request.arguments.first ?? "all"
        guard metric != "all" else {
            return ControlResponse.success(for: request, text: vitalsText(includeAll: true),
                                           result: vitalsJSON(includeAll: true), warnings: vitalsWarnings())
        }
        // The human line for "thermal" is the Temperature line.
        let prefix = metric == "thermal" ? "temperature" : metric
        let lines = vitalsText(includeAll: false)
        let matching = lines.filter { $0.lowercased().hasPrefix(prefix) }
        return ControlResponse.success(
            for: request,
            text: matching.isEmpty ? [lines.joined(separator: " · ")] : matching,
            result: .object([metric: vitalsJSON(includeAll: false)[metric] ?? .null]),
            warnings: vitalsWarnings(metric: metric)
        )
    }

    /// Every live metric in one object. `includeAll` is kept explicit so both
    /// `status` and `stats` use exactly the same shapes.
    private func vitalsJSON(includeAll: Bool) -> JSONValue {
        let monitor = monitorProvider()
        var object: [String: JSONValue] = [
            "sampledAt": ControlJSON.date(monitor.lastRefreshAt),
            "samplingPaused": .bool(!monitor.isRunning || monitor.displaysAsleep),
            "cpu": .object([
                "percent": ControlJSON.number(monitor.cpuUsage * 100),
                "loadAverage1m": ControlJSON.number(monitor.loadAverage)
            ]),
            "memory": .object([
                "usedBytes": ControlJSON.bytes(ControlJSON.uint64(monitor.memoryUsed)),
                "totalBytes": ControlJSON.bytes(ControlJSON.uint64(monitor.memoryTotal)),
                "usedPercent": ControlJSON.number(monitor.memoryFraction * 100)
            ])
        ]

        let gpuDevices = monitor.gpuHistory.devices.map { device in
            JSONValue.object([
                "id": .string(String(device.id)),
                "name": .string(device.displayName),
                "state": .string(device.state.rawValue),
                "activityPercent": ControlJSON.optionalNumber(device.activity.map { $0 * 100 })
            ])
        }
        var gpu: [String: JSONValue] = [
            "devices": .array(gpuDevices),
            "available": .bool(!gpuDevices.isEmpty),
            "selectedID": ControlJSON.string(monitor.gpuHistory.selectedDeviceID.map { String($0) })
        ]
        addSampleState(to: &gpu, sampledAt: monitor.lastGPUSampleAt, isDisplayed: monitor.demand.showsGPU, monitor: monitor)
        object["gpu"] = .object(gpu)

        let unit = networkRateUnit
        object["network"] = .object([
            "downBytesPerSecond": ControlJSON.number(monitor.netDown),
            "upBytesPerSecond": ControlJSON.number(monitor.netUp),
            "unit": .string(unit.rawValue),
            "down": .string(Fmt.rate(monitor.netDown, unit: unit)),
            "up": .string(Fmt.rate(monitor.netUp, unit: unit))
        ])

        object["battery"] = .object([
            "hasBattery": .bool(monitor.hasBattery),
            "charging": .bool(monitor.batteryCharging),
            "onAC": .bool(monitor.batteryOnAC),
            "draining": .bool(monitor.batteryDraining),
            "full": .bool(monitor.batteryFull),
            "levelPercent": ControlJSON.optionalNumber(monitor.batteryLevel.map { $0 * 100 }),
            "healthPercent": ControlJSON.optionalNumber(monitor.batteryHealth.map { $0 * 100 }),
            "cycles": monitor.batteryCycles.map(JSONValue.int) ?? .null,
            "minutesToEmpty": monitor.batteryMinutesToEmpty.map(JSONValue.int) ?? .null,
            "minutesToFull": monitor.batteryMinutesToFull.map(JSONValue.int) ?? .null
        ])

        let thermal = monitor.thermal
        var thermalObject: [String: JSONValue] = [
            "available": .bool(thermal.available),
            "sensorCount": .int(thermal.sensors.count),
            // CPU readings are meaningless until a sensor answered.
            "cpuCelsius": thermal.available ? ControlJSON.number(thermal.cpu) : .null,
            "peakCelsius": thermal.available ? ControlJSON.number(thermal.peak) : .null,
            "cpuSource": thermal.available ? .string(thermal.cpuSource) : .null,
            "batteryCelsius": ControlJSON.optionalNumber(thermal.battery),
            "storageCelsius": ControlJSON.optionalNumber(thermal.storage)
        ]
        addSampleState(to: &thermalObject, sampledAt: monitor.lastThermalSampleAt, isDisplayed: monitor.demand.showsThermal, monitor: monitor)
        object["thermal"] = .object(thermalObject)

        let diskTotal = monitor.diskTotal
        let diskUsed = monitor.diskUsed
        object["storage"] = .object([
            "totalBytes": ControlJSON.bytes(ControlJSON.uint64(diskTotal)),
            "usedBytes": ControlJSON.bytes(ControlJSON.uint64(diskUsed)),
            "freeBytes": ControlJSON.bytes(ControlJSON.uint64(max(0, diskTotal - diskUsed))),
            "usedPercent": ControlJSON.number(monitor.diskFraction * 100)
        ])

        if includeAll {
            object["uptimeSeconds"] = ControlJSON.number(monitor.uptime)
        }
        return .object(object)
    }

    private var networkRateUnit: NetworkRateUnit {
        defaults.string(forKey: "networkRateUnit").flatMap(NetworkRateUnit.init(rawValue:)) ?? .bytesPerSecond
    }

    private func vitalsText(includeAll: Bool) -> [String] {
        let monitor = monitorProvider()
        var lines = [
            "CPU: \(Fmt.percent(monitor.cpuUsage))",
            "Memory: \(Fmt.percent(monitor.memoryFraction)) used · \(Fmt.size(monitor.memoryUsed)) of \(Fmt.size(monitor.memoryTotal))"
        ]

        if monitor.lastGPUSampleAt == nil {
            lines.append("GPU: not sampled")
        } else if let device = monitor.gpuHistory.selectedDevice {
            lines.append(device.activity.map { "GPU: \(Fmt.percent($0)) · \(device.displayName)" }
                         ?? "GPU: \(device.displayName) · \(device.state.rawValue)")
        } else {
            lines.append("GPU: no accelerated device reported")
        }

        let unit = networkRateUnit
        lines.append("Network: ↓ \(Fmt.rate(monitor.netDown, unit: unit)) · ↑ \(Fmt.rate(monitor.netUp, unit: unit))")

        if monitor.hasBattery, let level = monitor.batteryLevel {
            var battery = "Battery: \(Fmt.percent(level))"
            if monitor.batteryCharging {
                battery += " · charging"
            } else if monitor.batteryOnAC {
                battery += " · on AC"
            }
            if let minutes = monitor.batteryMinutesToEmpty, !monitor.batteryCharging {
                battery += " · \(minutes)m remaining"
            }
            if let minutes = monitor.batteryMinutesToFull, monitor.batteryCharging {
                battery += " · \(minutes)m to full"
            }
            lines.append(battery)
        } else {
            lines.append("Battery: no internal battery")
        }

        if monitor.lastThermalSampleAt == nil {
            lines.append("Temperature: not sampled")
        } else if monitor.thermal.available {
            lines.append("Temperature: \(String(format: "%.1f", monitor.thermal.cpu))°C · peak \(String(format: "%.1f", monitor.thermal.peak))°C")
        } else {
            lines.append("Temperature: unavailable")
        }

        let diskTotal = monitor.diskTotal
        let diskFree = max(0, diskTotal - monitor.diskUsed)
        lines.append("Storage: \(Fmt.size(diskFree)) free of \(Fmt.size(diskTotal)) · \(Fmt.percent(monitor.diskFraction)) used")

        if includeAll {
            lines.append("Uptime: \(SystemMonitor.uptimeString(monitor.uptime))")
        }
        return lines
    }

    private func samplePauseReason(isDisplayed: Bool, monitor: SystemMonitor) -> String? {
        if monitor.displaysAsleep { return "displaysAsleep" }
        if !monitor.isRunning { return "monitorStopped" }
        if !isDisplayed { return "hidden" }
        return nil
    }

    private func addSampleState(
        to object: inout [String: JSONValue], sampledAt: Date?,
        isDisplayed: Bool, monitor: SystemMonitor
    ) {
        let pause = samplePauseReason(isDisplayed: isDisplayed, monitor: monitor)
        object["sampledAt"] = ControlJSON.date(sampledAt)
        object["samplingState"] = .string(sampledAt == nil ? "neverSampled" : (pause == nil ? "observed" : "paused"))
        object["samplingPaused"] = .bool(pause != nil)
        object["pauseReason"] = ControlJSON.string(pause)
    }

    private func vitalsWarnings(metric: String = "all") -> [String] {
        let monitor = monitorProvider()
        var warnings: [String] = []
        if let pause = samplePauseReason(isDisplayed: true, monitor: monitor) {
            let when = monitor.lastRefreshAt.map { "cached vitals from \(ControlFormat.iso($0))" } ?? "no live sample yet"
            warnings.append("Vitals sampling paused (\(pause)); \(when).")
        }
        for (key, name, sampledAt, displayed) in [
            ("gpu", "GPU", monitor.lastGPUSampleAt, monitor.demand.showsGPU),
            ("thermal", "Temperature", monitor.lastThermalSampleAt, monitor.demand.showsThermal)
        ] where metric == "all" || metric == key {
            let pause = samplePauseReason(isDisplayed: displayed, monitor: monitor)
            let state = pause.map { "sampling paused (\($0))" } ?? "sampling enabled"
            if let sampledAt {
                warnings.append("\(name): cached sample from \(ControlFormat.iso(sampledAt)); \(state).")
            } else {
                warnings.append("\(name): never sampled; \(state).")
            }
        }
        return warnings
    }

    // MARK: - Processes

    private func processes(_ request: ControlRequest) async -> ControlResponse {
        let top = request.options["top"].flatMap(Int.init) ?? 10
        guard let sampleLimit = ControlRequestValidation.processSampleLimit(top: top) else {
            return usageFailure(request, "top needs a positive integer with a representable sampling count.")
        }
        let byMemory = request.options["sort"] == "memory"
        let sampled = await sampleProcesses(sampleLimit)
        let rows = sampled.sorted { lhs, rhs in
            let left = byMemory ? lhs.mem : lhs.cpu
            let right = byMemory ? rhs.mem : rhs.cpu
            return left == right ? lhs.id < rhs.id : left > right
        }.prefix(top)

        let result = JSONValue.object([
            "sort": .string(byMemory ? "memory" : "cpu"),
            "top": .int(top),
            "processes": .array(rows.map { process in
                .object([
                    "pid": .int(Int(process.id)),
                    "name": .string(process.name),
                    "cpuPercent": ControlJSON.number(process.cpu),
                    "memoryPercent": ControlJSON.number(process.mem),
                    "path": ControlJSON.string(process.executablePath)
                ])
            })
        ])
        let lines = ["Top \(rows.count) processes by \(byMemory ? "memory" : "CPU"):"] + rows.map { process in
            String(format: "  %-6d %5.1f%% CPU  %5.1f%% MEM  %@", process.id, process.cpu, process.mem, process.name)
        }
        return ControlResponse.success(for: request, text: lines, result: result)
    }

    // MARK: - Coding usage

    /// Always answers from the cache; `--refresh` starts each enabled provider's
    /// refresh in the background instead of waiting on the network.
    private func usage(_ request: ControlRequest) -> ControlResponse {
        let usage = usageProvider()
        var warnings: [String] = []
        if request.options["refresh"] == "true" {
            usage.refreshConnected()
            warnings.append("Refreshing enabled accounts in the background; showing the last known values.")
            if usage.accounts.allSatisfy({ !usage.isConnected($0.identity) }) {
                warnings.append("No coding-usage tiles are connected. Show one with `geraldine widgets show ai.claude`.")
            }
        }

        let identities = Set(usage.accounts.map(\.identity)).union(usage.snapshots.keys).sorted { $0.id < $1.id }
        var accounts: [JSONValue] = []
        var lines: [String] = identities.isEmpty ? ["No coding-assistant logins were discovered on this Mac."] : []
        for identity in identities {
            let snapshot = usage.snapshot(for: identity)
            let name = usage.displayName(for: identity)
            let windows = snapshot.displayWindows.map { "\($0.title) \(Int($0.remainingPercent.rounded()))% left" }
            let status: String
            var error: String?
            switch snapshot.status {
            case .disconnected:
                status = "disconnected"
                lines.append("\(name): not connected")
            case .needsSignIn:
                status = "needsSignIn"
                lines.append("\(name): sign in with its own CLI to read usage")
            case .loading:
                status = "loading"
                lines.append("\(name): reading…")
            case .ready:
                status = "ready"
                lines.append("\(name): " + (windows.isEmpty ? "no quota windows reported" : windows.joined(separator: " · ")))
            case .error(let message):
                status = "error"
                error = message
                lines.append("\(name): " + windows.joined(separator: " · ") + " · Couldn't refresh: \(message)")
            }
            accounts.append(.object([
                "id": .string(identity.id),
                "provider": .string(identity.provider.rawValue),
                "account": .string(identity.accountKey),
                "displayName": .string(name),
                "status": .string(status),
                "windows": .array(snapshot.displayWindows.map { window in
                    .object([
                        "id": .string(window.id),
                        "title": .string(window.title),
                        "usedPercent": ControlJSON.number(window.usedPercent),
                        "remainingPercent": ControlJSON.number(window.remainingPercent),
                        "resetsAt": ControlJSON.date(window.resetsAt),
                        "durationSeconds": ControlJSON.optionalNumber(window.durationSeconds)
                    ])
                }),
                "plan": ControlJSON.string(snapshot.plan),
                "fetchedAt": ControlJSON.date(snapshot.fetchedAt),
                "sourceLabel": ControlJSON.string(snapshot.sourceLabel),
                "accountEmail": ControlJSON.string(snapshot.accountEmail),
                "error": ControlJSON.string(error)
            ]))
        }
        for identity in identities {
            guard let fetchedAt = usage.snapshot(for: identity).fetchedAt else { continue }
            lines.append("\(usage.displayName(for: identity)): \(UsageAge.text(fetchedAt, now: Date()))")
        }
        if let last = usage.lastRefresh {
            lines.append("Last refreshed \(last.formatted(date: .omitted, time: .shortened)).")
        }
        let result = JSONValue.object(["accounts": .array(accounts), "refreshed": .bool(false)])
        return ControlResponse.success(for: request, text: lines, result: result, warnings: warnings)
    }

    // MARK: - Devices and permissions

    private func devices(_ request: ControlRequest) -> ControlResponse {
        let monitor = AppState.shared.devices
        let result = JSONValue.object([
            "devices": .array(monitor.devices.map { device in
                .object([
                    "id": .string(device.id),
                    "name": .string(device.name),
                    "kind": .string(String(describing: device.kind)),
                    "batteryPercent": ControlJSON.optionalNumber(device.battery.map { $0 * 100 }),
                    "detail": .string(device.detail),
                    "ejectable": .bool(device.ejectable),
                    "path": ControlJSON.string(device.volumeURL?.path)
                ])
            }),
            "scanning": .bool(monitor.scanning)
        ])

        var lines = monitor.devices.map { device in
            var detail = "  \(device.name) — \(String(describing: device.kind))"
            if let battery = device.battery { detail += " · \(Fmt.percent(battery))" }
            if !device.detail.isEmpty { detail += " · \(device.detail)" }
            return detail
        }
        if monitor.devices.isEmpty {
            lines.append(monitor.scanning ? "Scanning for connected devices…" : "No external drives, iOS devices, or Bluetooth peripherals.")
        }
        if monitor.scanning { lines.append("A device scan is still running.") }
        return ControlResponse.success(for: request, text: lines, result: result)
    }

    private func permissions(_ request: ControlRequest) -> ControlResponse {
        let state = AppState.shared
        state.refreshPermissions()
        let fullDisk = state.hasFullDiskAccess
        let accessibility = state.hasAccessibility
        let screenRecording = Permissions.hasScreenRecordingAccess()
        let location = String(describing: state.network.nameAccess)

        let result = JSONValue.object([
            "fullDiskAccess": .bool(fullDisk),
            "accessibility": .bool(accessibility),
            "screenRecording": .bool(screenRecording),
            "location": .string(location),
            "requiredReady": .bool(fullDisk && accessibility)
        ])

        var lines = [
            "[\(fullDisk ? "OK" : "MISSING")] Full Disk Access — required for complete scans",
            "[\(accessibility ? "OK" : "MISSING")] Accessibility — required for Stay Active and Power Tools",
            "[\(screenRecording ? "OK" : "OFF")] Screen Recording — optional, Dock window previews",
            "Location — \(location) (optional, only reveals the Wi-Fi name)"
        ]
        if !fullDisk || !accessibility {
            lines.append("Grant access in System Settings > Privacy & Security, then rerun.")
        }
        return ControlResponse.success(for: request, text: lines, result: result)
    }

    // MARK: - Navigation and doctor

    private func open(_ request: ControlRequest) -> ControlResponse {
        let raw = request.arguments.first ?? Module.dashboard.rawValue
        guard let module = Module(rawValue: raw) else {
            return usageFailure(request, "Unknown page \"\(raw)\".")
        }
        AppState.shared.open(module)
        return ControlResponse.success(
            for: request,
            text: ["Opened \(module.title) in the main window."],
            result: .object(["page": .string(module.rawValue), "title": .string(module.title), "window": .string("shown")])
        )
    }

    /// Doctor is the authoritative check, so it always asks macOS for
    /// launch-at-login and assertions, off the main actor.
    private func doctor(_ request: ControlRequest) async -> ControlResponse {
        let launchAtLogin = await LaunchAtLogin.value(fresh: true)
        let assertions = await Task.detached(priority: .userInitiated) { PowerAssertionSnapshot.current() }.value
        let state = AppState.shared
        state.refreshPermissions()
        let build = BuildInfo.current
        let path = socketPath
        let helper = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/geraldine")
        let helperInstalled = FileManager.default.isExecutableFile(atPath: helper.path)

        var checks = [DoctorCheck(
            name: "Geraldine",
            status: "ok",
            detail: "Version \(build.version) (\(build.bundleVersion)), revision \(build.revisionLabel), \(build.configuration), built \(build.builtAt), pid \(getpid()), answering on the control socket."
        )]
        switch DoctorCheck.socketFile(at: path) {
        case let socket? where socket.owned:
            checks.append(DoctorCheck(name: "Control socket", status: "ok", detail: "Mode 600, owned by the current user at \(path)."))
        case let socket?:
            checks.append(DoctorCheck(name: "Control socket", status: "fail", detail: "Unexpected socket attributes (mode \(String(socket.mode, radix: 8))) at \(path)."))
        case nil:
            checks.append(DoctorCheck(name: "Control socket", status: "fail", detail: "The server is answering but \(path) is missing."))
        }
        checks.append(DoctorCheck(
            name: "Full Disk Access",
            status: state.hasFullDiskAccess ? "ok" : "warn",
            detail: state.hasFullDiskAccess ? "Granted." : "Missing; scans may skip protected folders."
        ))
        checks.append(DoctorCheck(
            name: "Accessibility",
            status: state.hasAccessibility ? "ok" : "warn",
            detail: state.hasAccessibility ? "Granted." : "Missing; Stay Active and Power Tools are limited."
        ))
        checks.append(DoctorCheck(name: "Launch at login", status: "ok", detail: launchAtLogin ? "Enabled." : "Disabled."))
        checks.append(keepAwakeInvariants(state.keepAwake, assertions: assertions))
        checks.append(DoctorCheck(
            name: "CLI on PATH",
            status: helperInstalled ? "ok" : "warn",
            detail: helperInstalled ? "Found \(helper.path)." : "Not installed. Run `geraldine install-cli`."
        ))

        let failed = checks.contains { $0.status == "fail" }
        var app = Self.appIdentityJSON(build: build)
        app["pid"] = .int(Int(getpid()))
        return ControlResponse(
            id: request.id,
            command: request.command,
            ok: !failed,
            text: checks.map(\.line),
            result: .object(["app": .object(app), "checks": .array(checks.map(\.json)), "socket": .string(path)]),
            error: failed
                ? ControlErrorPayload(
                    code: .failed,
                    message: "One or more doctor checks failed.",
                    hint: "Fix the [FAIL] checks and rerun `geraldine doctor`."
                )
                : nil
        )
    }

    /// An active, unpaused session must hold its assertions; otherwise none may
    /// be held.
    private func keepAwakeInvariants(_ keepAwake: KeepAwakeController, assertions: PowerAssertionSnapshot) -> DoctorCheck {
        let name = "Keep Awake invariants"
        guard assertions.available else {
            return DoctorCheck(name: name, status: "warn", detail: "macOS did not return this process's power assertions.")
        }
        guard keepAwake.isActive && !keepAwake.isPaused else {
            return assertions.count == 0
                ? DoctorCheck(name: name, status: "ok", detail: "No session is active and no assertions are held.")
                : DoctorCheck(name: name, status: "fail", detail: "\(assertions.count) assertion(s) are held while Keep Awake is off or paused.")
        }
        var problems: [String] = []
        if !assertions.idleSleep { problems.append("system-sleep assertion is missing") }
        if !keepAwake.allowDisplaySleep && !assertions.displaySleep { problems.append("display-sleep assertion is missing") }
        return problems.isEmpty
            ? DoctorCheck(name: name, status: "ok", detail: "The active session holds the expected assertions.")
            : DoctorCheck(name: name, status: "fail", detail: problems.joined(separator: "; ") + ".")
    }

    // MARK: - Read-only scans

    private func scan(_ request: ControlRequest) async -> ControlResponse {
        do {
            let output = try await ControlScans.run(request)
            return ControlResponse.success(for: request, text: output.text, result: output.result)
        } catch {
            // A storage failure is the volume itself; the others are a bad --path.
            return request.command == "storage"
                ? ControlResponse.failure(for: request, code: .failed, message: error.localizedDescription)
                : ControlResponse.failure(for: request, code: .usage, message: error.localizedDescription,
                                          hint: "Pass a readable folder with --path.")
        }
    }
}
