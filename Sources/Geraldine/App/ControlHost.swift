import AppKit
import Foundation
import GeraldineControl

/// App-side endpoint for `geraldine`. Owns one Unix-domain socket, dispatches
/// validated requests on MainActor, and runs slow read-only work off-actor.
@MainActor
final class ControlHost {
    static let shared = ControlHost()
    private static let metricOrder = ["cpu", "memory", "gpu", "network", "battery", "thermal", "storage"]

    private var server: ControlServer?
    private var activationObserver: NSObjectProtocol?
    private(set) var startupError: String?
    private let keepAwakeProvider: @MainActor () -> KeepAwakeController
    private let monitorProvider: @MainActor () -> SystemMonitor
    private let usageProvider: @MainActor () -> AIUsageMonitor
    private let assertionOverride: (() -> PowerAssertionSnapshot)?
    private let sampleProcesses: (Int) async -> [ProcUsage]
    private let defaults: UserDefaults
    private let controlSettings: ControlSettings
    var scanCache = ControlScanCache()

    /// Lazy providers let tests hit production dispatch without initializing `AppState.shared`.
    init(
        defaults: UserDefaults = .standard,
        keepAwake: @escaping @MainActor () -> KeepAwakeController = { AppState.shared.keepAwake },
        appearance: @escaping @MainActor () -> SystemAppearanceController = { AppState.shared.appearance },
        monitor: @escaping @MainActor () -> SystemMonitor = { AppState.shared.monitor },
        usage: @escaping @MainActor () -> AIUsageMonitor = { AppState.shared.aiUsage },
        assertions: (() -> PowerAssertionSnapshot)? = nil,
        sampleProcesses: @escaping (Int) async -> [ProcUsage] = { limit in
            await Task.detached(priority: .userInitiated) { ProcessSampler.sample(limit: limit) }.value
        }
    ) {
        self.defaults = defaults; keepAwakeProvider = keepAwake; monitorProvider = monitor
        usageProvider = usage; assertionOverride = assertions; self.sampleProcesses = sampleProcesses
        controlSettings = ControlSettings(defaults: defaults, keepAwake: keepAwake, appearance: appearance)
    }

    var socketPath: String { server?.socketURL.path ?? Self.socketURL.path }
    var isRunning: Bool { server?.isRunning == true }
    private static var socketURL: URL { ControlEndpoint.socketURL(supportFolderName: SupportDirectory.folderName) }
    private var networkRateUnit: NetworkRateUnit {
        defaults.string(forKey: "networkRateUnit").flatMap(NetworkRateUnit.init(rawValue:)) ?? .bytesPerSecond
    }

    // MARK: - Lifecycle

    func start() {
        guard server == nil else { return }
        let server = ControlServer(socketURL: Self.socketURL) { [weak self] request in
            guard let self else {
                return ControlResponse.localFailure(command: request.command, code: .failed,
                                                    message: "Geraldine's control host is unavailable.", hint: "Reopen Geraldine.")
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
        LaunchAtLogin.invalidate()
        activationObserver = activationObserver ?? NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { _ in LaunchAtLogin.invalidate() }
    }

    func stop() {
        server?.stop(); server = nil
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    // MARK: - Dispatch

    func handle(_ request: ControlRequest) async -> ControlResponse {
        if let error = ControlRequestValidation.error(for: request) { return usageFailure(request, error) }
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

    static func appIdentityJSON(build: BuildInfo = .current) -> [String: JSONValue] {
        [
            "name": .string("Geraldine"), "version": .string(build.version), "build": .string(build.bundleVersion),
            "configuration": .string(build.configuration), "commit": .string(build.commit),
            "shortCommit": .string(build.shortCommit), "isDirty": .bool(build.isDirty), "builtAt": .string(build.builtAt)
        ]
    }

    private func status(_ request: ControlRequest) async -> ControlResponse {
        let fresh = request.options["fresh"] == "true"
        let assertions: PowerAssertionSnapshot
        let launchAtLogin: Bool
        if !fresh, LaunchAtLogin.checkedAt != nil {
            launchAtLogin = await LaunchAtLogin.value(fresh: false)
            assertions = await currentAssertions()
        } else {
            async let fetchedAssertions = currentAssertions()
            async let fetchedLaunch = LaunchAtLogin.value(fresh: fresh)
            (assertions, launchAtLogin) = await (fetchedAssertions, fetchedLaunch)
        }
        let state = AppState.shared, keepAwake = keepAwakeProvider(), monitor = monitorProvider(), build = BuildInfo.current
        let vitals = allVitals(monitor: monitor)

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

        var text = ["Geraldine \(build.version) (running, pid \(getpid())) — \(state.appShape.label)", "Keep Awake: \(keepAwake.statusLine)"]
        if keepAwake.isActive { text.append("            \(keepAwake.endTimeLine)") }
        text += ["Stay Active: \(keepAwake.idleActivityStatusLine)", assertions.humanLine, vitals.lines.joined(separator: " · ")]
        let result = JSONValue.object(["app": .object(app), "keepAwake": .object(keepAwakeObject),
                                       "stayActive": stayActiveJSON(keepAwake), "vitals": vitals.json])
        return ControlResponse.success(for: request, text: text, result: result, warnings: vitalsWarnings(monitor: monitor))
    }

    private func stayActiveJSON(_ keepAwake: KeepAwakeController) -> JSONValue {
        .object([
            "enabled": .bool(keepAwake.simulateIdleActivity), "delayMinutes": .int(keepAwake.idleActivityDelayMinutes),
            "phase": .string(String(describing: keepAwake.idleActivityPhase)),
            "needsAccessibility": .bool(keepAwake.idleActivityNeedsAccessibility),
            "statusLine": .string(keepAwake.idleActivityStatusLine), "lastPulse": ControlJSON.date(keepAwake.idleActivityLastPulse),
            "lastUserInput": ControlJSON.date(keepAwake.idleActivityLastUserInput), "error": ControlJSON.string(keepAwake.idleActivityError)
        ])
    }

    private func keepAwakeJSON(_ keepAwake: KeepAwakeController, assertions: PowerAssertionSnapshot) -> [String: JSONValue] {
        [
            "active": .bool(keepAwake.isActive), "paused": .bool(keepAwake.isPaused),
            "statusLine": .string(keepAwake.statusLine), "endTimeLine": .string(keepAwake.endTimeLine),
            "remainingSeconds": ControlJSON.optionalNumber(keepAwake.remaining), "activeUntil": ControlJSON.date(keepAwake.activeUntil),
            "defaultDuration": .string(keepAwake.defaultDuration.rawValue), "assertions": assertions.json,
            "pauseReason": ControlJSON.string(keepAwake.pauseReason), "lastError": ControlJSON.string(keepAwake.lastError)
        ]
    }

    // MARK: - Keep Awake

    private func awake(_ request: ControlRequest) async -> ControlResponse {
        let keepAwake = keepAwakeProvider()
        let requestedDuration: TimeInterval?
        switch request.options["duration"] {
        case nil: requestedDuration = keepAwake.defaultDuration.seconds
        case "indefinitely": requestedDuration = nil
        case let raw?:
            guard let seconds = ControlRequestValidation.durationSeconds(raw) else {
                return usageFailure(request, "The duration must be seconds or \"indefinitely\".")
            }
            requestedDuration = seconds
        }
        switch request.arguments.first {
        case "off": keepAwake.deactivate()
        case "toggle" where keepAwake.isActive: keepAwake.deactivate()
        default: keepAwake.activate(duration: requestedDuration)
        }
        if let error = keepAwake.lastError, !keepAwake.isActive {
            return ControlResponse.failure(for: request, code: .failed, message: error,
                                           hint: "Run `geraldine status` for the current policy state.",
                                           text: ["Keep Awake stayed off: \(error)"])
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
            guard let minutes = Int(request.arguments[1]), KeepAwakeController.idleActivityDelayOptions.contains(minutes) else {
                return usageFailure(request, "stay-active delay needs 1, 2, or 5 minutes.")
            }
            keepAwake.idleActivityDelayMinutes = minutes
        }
        let result = stayActiveJSON(keepAwake)
        if subcommand == "on", keepAwake.idleActivityNeedsAccessibility {
            return ControlResponse(
                id: request.id, command: request.command, ok: false,
                text: ["Stay Active is enabled, but macOS is blocking synthetic input.",
                       "Grant Accessibility access, then run `geraldine stay-active on` again."],
                result: result,
                error: ControlErrorPayload(code: .permission, message: "Accessibility access is missing, so Stay Active cannot pulse.",
                                           hint: "Open System Settings > Privacy & Security > Accessibility and allow Geraldine.")
            )
        }
        var text = ["Stay Active: \(keepAwake.idleActivityStatusLine)"]
        if keepAwake.simulateIdleActivity {
            let m = keepAwake.idleActivityDelayMinutes
            text.append("Delay: \(m) minute\(m == 1 ? "" : "s") of idle time.")
        }
        return ControlResponse.success(for: request, text: text, result: result)
    }

    // MARK: - Settings and widgets

    private func settings(_ request: ControlRequest) async -> ControlResponse {
        let arguments = request.arguments
        if arguments.count > 1, arguments[1] == "launchAtLogin" { _ = await LaunchAtLogin.value(fresh: true) }
        else if arguments[0] == "list" { _ = await LaunchAtLogin.value(fresh: false) }

        switch arguments[0] {
        case "list":
            let values = controlSettings.snapshot()
            let text = ["Live settings from the running app."] + SettingsCatalog.definitions.map {
                "\($0.key) = \(values[$0.key]?.displayString ?? "null")"
            }
            return ControlResponse.success(for: request, text: text, result: .object([
                "appRunning": .bool(true), "settings": .object(values), "definitions": controlSettings.definitionsValue()
            ]))
        case "get":
            guard let definition = SettingsCatalog.definition(for: arguments[1]) else {
                return usageFailure(request, "settings get needs a known key; run `geraldine settings list`.")
            }
            let value = controlSettings.value(for: definition)
            return ControlResponse.success(for: request, text: ["\(definition.key) = \(value.displayString)"], result: .object([
                "key": .string(definition.key), "value": value, "kind": .string(definition.kind.rawValue),
                "options": .array(definition.options.map(JSONValue.string)),
                "requiresRunningApp": .bool(definition.requiresRunningApp), "readOnly": .bool(definition.readOnly)
            ]))
        default:
            let key = arguments[1]
            do {
                let change = try controlSettings.set(key: key, rawValue: arguments[2])
                return ControlResponse.success(
                    for: request,
                    text: ["\(key): \(change.previous.displayString) → \(change.current.displayString)", "Applied live and saved."],
                    result: .object(["key": .string(key), "previousValue": change.previous,
                                     "value": change.current, "changed": .bool(change.previous != change.current)])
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
            let outcome = try controlSettings.widgetsAction(subcommand: request.arguments[0], arguments: request.arguments, options: request.options)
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
        let monitor = monitorProvider()
        if metric == "all" {
            let vitals = allVitals(monitor: monitor)
            return ControlResponse.success(for: request, text: vitals.lines, result: vitals.json, warnings: vitalsWarnings(monitor: monitor))
        }
        let unit: NetworkRateUnit = metric == "network" ? networkRateUnit : .bytesPerSecond
        let entry = metricEntry(metric, monitor: monitor, unit: unit)
        return ControlResponse.success(for: request, text: [entry.line], result: .object([metric: entry.json]),
                                       warnings: vitalsWarnings(metric: metric, monitor: monitor))
    }

    private func allVitals(monitor: SystemMonitor) -> (json: JSONValue, lines: [String]) {
        let unit = networkRateUnit
        var object: [String: JSONValue] = [
            "sampledAt": ControlJSON.date(monitor.lastRefreshAt),
            "samplingPaused": .bool(!monitor.isRunning || monitor.displaysAsleep),
            "uptimeSeconds": ControlJSON.number(monitor.uptime)
        ]
        var lines: [String] = []
        lines.reserveCapacity(Self.metricOrder.count + 1)
        for key in Self.metricOrder {
            let entry = metricEntry(key, monitor: monitor, unit: unit)
            object[key] = entry.json
            lines.append(entry.line)
        }
        lines.append("Uptime: \(SystemMonitor.uptimeString(monitor.uptime))")
        return (.object(object), lines)
    }

    private func metricEntry(_ key: String, monitor: SystemMonitor, unit: NetworkRateUnit) -> (json: JSONValue, line: String) {
        switch key {
        case "cpu":
            return (.object(["percent": ControlJSON.number(monitor.cpuUsage * 100),
                             "loadAverage1m": ControlJSON.number(monitor.loadAverage)]),
                    "CPU: \(Fmt.percent(monitor.cpuUsage))")
        case "memory":
            return (.object(["usedBytes": ControlJSON.bytes(monitor.memoryUsed),
                             "totalBytes": ControlJSON.bytes(monitor.memoryTotal),
                             "usedPercent": ControlJSON.number(monitor.memoryFraction * 100)]),
                    "Memory: \(Fmt.percent(monitor.memoryFraction)) used · \(Fmt.size(monitor.memoryUsed)) of \(Fmt.size(monitor.memoryTotal))")
        case "gpu":
            let devices = monitor.gpuHistory.devices.map {
                JSONValue.object(["id": .string(String($0.id)), "name": .string($0.displayName),
                                  "state": .string($0.state.rawValue),
                                  "activityPercent": ControlJSON.optionalNumber($0.activity.map { $0 * 100 })])
            }
            var gpu: [String: JSONValue] = [
                "devices": .array(devices), "available": .bool(!devices.isEmpty),
                "selectedID": ControlJSON.string(monitor.gpuHistory.selectedDeviceID.map(String.init))
            ]
            addSampleState(to: &gpu, sampledAt: monitor.lastGPUSampleAt, isDisplayed: monitor.demand.showsGPU, monitor: monitor)
            let line: String = if monitor.lastGPUSampleAt == nil {
                "GPU: not sampled"
            } else if let device = monitor.gpuHistory.selectedDevice {
                device.activity.map { "GPU: \(Fmt.percent($0)) · \(device.displayName)" } ?? "GPU: \(device.displayName) · \(device.state.rawValue)"
            } else {
                "GPU: no accelerated device reported"
            }
            return (.object(gpu), line)
        case "network":
            let down = Fmt.rate(monitor.netDown, unit: unit), up = Fmt.rate(monitor.netUp, unit: unit)
            return (.object(["downBytesPerSecond": ControlJSON.number(monitor.netDown),
                             "upBytesPerSecond": ControlJSON.number(monitor.netUp),
                             "unit": .string(unit.rawValue), "down": .string(down), "up": .string(up)]),
                    "Network: ↓ \(down) · ↑ \(up)")
        case "battery":
            let json = JSONValue.object([
                "hasBattery": .bool(monitor.hasBattery), "charging": .bool(monitor.batteryCharging),
                "onAC": .bool(monitor.batteryOnAC), "draining": .bool(monitor.batteryDraining), "full": .bool(monitor.batteryFull),
                "levelPercent": ControlJSON.optionalNumber(monitor.batteryLevel.map { $0 * 100 }),
                "healthPercent": ControlJSON.optionalNumber(monitor.batteryHealth.map { $0 * 100 }),
                "cycles": monitor.batteryCycles.map(JSONValue.int) ?? .null,
                "minutesToEmpty": monitor.batteryMinutesToEmpty.map(JSONValue.int) ?? .null,
                "minutesToFull": monitor.batteryMinutesToFull.map(JSONValue.int) ?? .null
            ])
            let line: String
            if monitor.hasBattery, let level = monitor.batteryLevel {
                var text = "Battery: \(Fmt.percent(level))"
                if monitor.batteryCharging { text += " · charging" }
                else if monitor.batteryOnAC { text += " · on AC" }
                if let minutes = monitor.batteryMinutesToEmpty, !monitor.batteryCharging { text += " · \(minutes)m remaining" }
                if let minutes = monitor.batteryMinutesToFull, monitor.batteryCharging { text += " · \(minutes)m to full" }
                line = text
            } else {
                line = "Battery: no internal battery"
            }
            return (json, line)
        case "thermal":
            let thermal = monitor.thermal
            var object: [String: JSONValue] = [
                "available": .bool(thermal.available), "sensorCount": .int(thermal.sensors.count),
                "cpuCelsius": thermal.available ? ControlJSON.number(thermal.cpu) : .null,
                "peakCelsius": thermal.available ? ControlJSON.number(thermal.peak) : .null,
                "cpuSource": thermal.available ? .string(thermal.cpuSource) : .null,
                "batteryCelsius": ControlJSON.optionalNumber(thermal.battery),
                "storageCelsius": ControlJSON.optionalNumber(thermal.storage)
            ]
            addSampleState(to: &object, sampledAt: monitor.lastThermalSampleAt, isDisplayed: monitor.demand.showsThermal, monitor: monitor)
            let line: String = if monitor.lastThermalSampleAt == nil {
                "Temperature: not sampled"
            } else if thermal.available {
                "Temperature: \(String(format: "%.1f", thermal.cpu))°C · peak \(String(format: "%.1f", thermal.peak))°C"
            } else {
                "Temperature: unavailable"
            }
            return (.object(object), line)
        case "storage":
            let total = monitor.diskTotal, used = monitor.diskUsed, free = max(0, total - used)
            return (.object(["totalBytes": ControlJSON.bytes(total), "usedBytes": ControlJSON.bytes(used),
                             "freeBytes": ControlJSON.bytes(free), "usedPercent": ControlJSON.number(monitor.diskFraction * 100)]),
                    "Storage: \(Fmt.size(free)) free of \(Fmt.size(total)) · \(Fmt.percent(monitor.diskFraction)) used")
        default:
            return (.null, "")
        }
    }

    private func samplePauseReason(isDisplayed: Bool, monitor: SystemMonitor) -> String? {
        if monitor.displaysAsleep { return "displaysAsleep" }
        if !monitor.isRunning { return "monitorStopped" }
        return isDisplayed ? nil : "hidden"
    }

    private func addSampleState(to object: inout [String: JSONValue], sampledAt: Date?, isDisplayed: Bool, monitor: SystemMonitor) {
        let pause = samplePauseReason(isDisplayed: isDisplayed, monitor: monitor)
        object["sampledAt"] = ControlJSON.date(sampledAt)
        object["samplingState"] = .string(sampledAt == nil ? "neverSampled" : (pause == nil ? "observed" : "paused"))
        object["samplingPaused"] = .bool(pause != nil)
        object["pauseReason"] = ControlJSON.string(pause)
    }

    private func vitalsWarnings(metric: String = "all", monitor: SystemMonitor) -> [String] {
        var warnings: [String] = []
        if let pause = samplePauseReason(isDisplayed: true, monitor: monitor) {
            let when = monitor.lastRefreshAt.map { "cached vitals from \(ControlFormat.iso($0))" } ?? "no live sample yet"
            warnings.append("Vitals sampling paused (\(pause)); \(when).")
        }
        for (key, name, sampledAt, displayed) in [
            ("gpu", "GPU", monitor.lastGPUSampleAt, monitor.demand.showsGPU),
            ("thermal", "Temperature", monitor.lastThermalSampleAt, monitor.demand.showsThermal)
        ] where metric == "all" || metric == key {
            let state = samplePauseReason(isDisplayed: displayed, monitor: monitor).map { "sampling paused (\($0))" } ?? "sampling enabled"
            warnings.append(sampledAt.map { "\(name): cached sample from \(ControlFormat.iso($0)); \(state)." }
                            ?? "\(name): never sampled; \(state).")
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
        let rows = (await sampleProcesses(sampleLimit)).sorted {
            let (l, r) = byMemory ? ($0.mem, $1.mem) : ($0.cpu, $1.cpu)
            return l == r ? $0.id < $1.id : l > r
        }.prefix(top)
        let result = JSONValue.object([
            "sort": .string(byMemory ? "memory" : "cpu"), "top": .int(top),
            "processes": .array(rows.map {
                .object(["pid": .int(Int($0.id)), "name": .string($0.name), "cpuPercent": ControlJSON.number($0.cpu),
                         "memoryPercent": ControlJSON.number($0.mem), "path": ControlJSON.string($0.executablePath)])
            })
        ])
        let lines = ["Top \(rows.count) processes by \(byMemory ? "memory" : "CPU"):"]
            + rows.map { String(format: "  %-6d %5.1f%% CPU  %5.1f%% MEM  %@", $0.id, $0.cpu, $0.mem, $0.name) }
        return ControlResponse.success(for: request, text: lines, result: result)
    }

    // MARK: - Coding usage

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
        let now = Date()
        let identities = Set(usage.accounts.map(\.identity)).union(usage.snapshots.keys).sorted { $0.id < $1.id }
        var accounts: [JSONValue] = []
        var lines: [String] = identities.isEmpty ? ["No coding-assistant logins were discovered on this Mac."] : []
        var ageLines: [String] = []
        for identity in identities {
            let snapshot = usage.snapshot(for: identity), name = usage.displayName(for: identity)
            let windows = snapshot.displayWindows.map { "\($0.title) \(Int($0.remainingPercent.rounded()))% left" }
            let status: String
            var error: String?
            switch snapshot.status {
            case .disconnected: status = "disconnected"; lines.append("\(name): not connected")
            case .needsSignIn: status = "needsSignIn"; lines.append("\(name): sign in with its own CLI to read usage")
            case .loading: status = "loading"; lines.append("\(name): reading…")
            case .ready: status = "ready"; lines.append("\(name): " + (windows.isEmpty ? "no quota windows reported" : windows.joined(separator: " · ")))
            case .error(let message): status = "error"; error = message; lines.append("\(name): " + windows.joined(separator: " · ") + " · Couldn't refresh: \(message)")
            }
            if let fetchedAt = snapshot.fetchedAt { ageLines.append("\(name): \(UsageAge.text(fetchedAt, now: now))") }
            accounts.append(.object([
                "id": .string(identity.id), "provider": .string(identity.provider.rawValue),
                "account": .string(identity.accountKey), "displayName": .string(name), "status": .string(status),
                "windows": .array(snapshot.displayWindows.map {
                    .object(["id": .string($0.id), "title": .string($0.title), "usedPercent": ControlJSON.number($0.usedPercent),
                             "remainingPercent": ControlJSON.number($0.remainingPercent), "resetsAt": ControlJSON.date($0.resetsAt),
                             "durationSeconds": ControlJSON.optionalNumber($0.durationSeconds)])
                }),
                "plan": ControlJSON.string(snapshot.plan), "fetchedAt": ControlJSON.date(snapshot.fetchedAt),
                "sourceLabel": ControlJSON.string(snapshot.sourceLabel), "accountEmail": ControlJSON.string(snapshot.accountEmail),
                "error": ControlJSON.string(error)
            ]))
        }
        lines += ageLines
        if let last = usage.lastRefresh { lines.append("Last refreshed \(last.formatted(date: .omitted, time: .shortened)).") }
        return ControlResponse.success(for: request, text: lines, result: .object(["accounts": .array(accounts), "refreshed": .bool(false)]), warnings: warnings)
    }

    // MARK: - Devices and permissions

    private func devices(_ request: ControlRequest) -> ControlResponse {
        let monitor = AppState.shared.devices
        let result = JSONValue.object([
            "devices": .array(monitor.devices.map {
                .object(["id": .string($0.id), "name": .string($0.name), "kind": .string(String(describing: $0.kind)),
                         "batteryPercent": ControlJSON.optionalNumber($0.battery.map { $0 * 100 }),
                         "detail": .string($0.detail), "ejectable": .bool($0.ejectable), "path": ControlJSON.string($0.volumeURL?.path)])
            }),
            "scanning": .bool(monitor.scanning)
        ])
        var lines = monitor.devices.map {
            "  \($0.name) — \(String(describing: $0.kind))"
                + ($0.battery.map { " · \(Fmt.percent($0))" } ?? "")
                + ($0.detail.isEmpty ? "" : " · \($0.detail)")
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
        let fullDisk = state.hasFullDiskAccess, accessibility = state.hasAccessibility
        let screenRecording = Permissions.hasScreenRecordingAccess(), location = String(describing: state.network.nameAccess)
        var lines = [
            "[\(fullDisk ? "OK" : "MISSING")] Full Disk Access — required for complete scans",
            "[\(accessibility ? "OK" : "MISSING")] Accessibility — required for Stay Active and Power Tools",
            "[\(screenRecording ? "OK" : "OFF")] Screen Recording — optional, Dock window previews",
            "Location — \(location) (optional, only reveals the Wi-Fi name)"
        ]
        if !fullDisk || !accessibility { lines.append("Grant access in System Settings > Privacy & Security, then rerun.") }
        return ControlResponse.success(for: request, text: lines, result: .object([
            "fullDiskAccess": .bool(fullDisk), "accessibility": .bool(accessibility),
            "screenRecording": .bool(screenRecording), "location": .string(location), "requiredReady": .bool(fullDisk && accessibility)
        ]))
    }

    // MARK: - Navigation and doctor

    private func open(_ request: ControlRequest) -> ControlResponse {
        let raw = request.arguments.first ?? Module.dashboard.rawValue
        guard let module = Module(rawValue: raw) else { return usageFailure(request, "Unknown page \"\(raw)\".") }
        AppState.shared.open(module)
        return ControlResponse.success(for: request, text: ["Opened \(module.title) in the main window."],
                                       result: .object(["page": .string(module.rawValue), "title": .string(module.title), "window": .string("shown")]))
    }

    private func doctor(_ request: ControlRequest) async -> ControlResponse {
        async let fetchedLaunch = LaunchAtLogin.value(fresh: true)
        async let fetchedAssertions = Task.detached(priority: .userInitiated) { PowerAssertionSnapshot.current() }.value
        let (launchAtLogin, assertions) = await (fetchedLaunch, fetchedAssertions)
        let state = AppState.shared
        state.refreshPermissions()
        let build = BuildInfo.current, path = socketPath
        let helper = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/geraldine")
        let helperInstalled = FileManager.default.isExecutableFile(atPath: helper.path)
        let socketCheck = switch DoctorCheck.socketFile(at: path) {
        case let s? where s.owned: DoctorCheck(name: "Control socket", status: "ok", detail: "Mode 600, owned by the current user at \(path).")
        case let s?: DoctorCheck(name: "Control socket", status: "fail", detail: "Unexpected socket attributes (mode \(String(s.mode, radix: 8))) at \(path).")
        case nil: DoctorCheck(name: "Control socket", status: "fail", detail: "The server is answering but \(path) is missing.")
        }
        let checks = [
            DoctorCheck(name: "Geraldine", status: "ok", detail: "Version \(build.version) (\(build.bundleVersion)), revision \(build.revisionLabel), \(build.configuration), built \(build.builtAt), pid \(getpid()), answering on the control socket."),
            socketCheck,
            DoctorCheck(name: "Full Disk Access", status: state.hasFullDiskAccess ? "ok" : "warn",
                        detail: state.hasFullDiskAccess ? "Granted." : "Missing; scans may skip protected folders."),
            DoctorCheck(name: "Accessibility", status: state.hasAccessibility ? "ok" : "warn",
                        detail: state.hasAccessibility ? "Granted." : "Missing; Stay Active and Power Tools are limited."),
            DoctorCheck(name: "Launch at login", status: "ok", detail: launchAtLogin ? "Enabled." : "Disabled."),
            keepAwakeInvariants(state.keepAwake, assertions: assertions),
            DoctorCheck(name: "CLI on PATH", status: helperInstalled ? "ok" : "warn",
                        detail: helperInstalled ? "Found \(helper.path)." : "Not installed. Run `geraldine install-cli`.")
        ]
        let failed = checks.contains { $0.status == "fail" }
        var app = Self.appIdentityJSON(build: build)
        app["pid"] = .int(Int(getpid()))
        return ControlResponse(
            id: request.id, command: request.command, ok: !failed, text: checks.map(\.line),
            result: .object(["app": .object(app), "checks": .array(checks.map(\.json)), "socket": .string(path)]),
            error: failed ? ControlErrorPayload(code: .failed, message: "One or more doctor checks failed.",
                                                hint: "Fix the [FAIL] checks and rerun `geraldine doctor`.") : nil
        )
    }

    private func keepAwakeInvariants(_ keepAwake: KeepAwakeController, assertions: PowerAssertionSnapshot) -> DoctorCheck {
        let name = "Keep Awake invariants"
        guard assertions.available else { return DoctorCheck(name: name, status: "warn", detail: "macOS did not return this process's power assertions.") }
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
            let output = try await ControlScans.run(request, cache: scanCache)
            return ControlResponse.success(for: request, text: output.text, result: output.result)
        } catch is CancellationError {
            return ControlResponse.failure(for: request, code: .failed, message: "The scan was cancelled.")
        } catch {
            return request.command == "storage"
                ? ControlResponse.failure(for: request, code: .failed, message: error.localizedDescription)
                : ControlResponse.failure(for: request, code: .usage, message: error.localizedDescription,
                                          hint: "Pass a readable folder with --path.")
        }
    }
}
