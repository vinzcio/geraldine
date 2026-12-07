import SwiftUI
import Darwin

struct LaunchItem: Identifiable, Hashable {
    let id: String
    /// The raw launchd Label — the technical identity, shown as the detail line.
    let label: String
    /// Owning app's display name when in an `.app` bundle, else the launchd label prettified.
    let displayName: String
    let program: String
    let appURL: URL?
    var plistURL: URL
    let scope: Scope
    var enabled: Bool

    enum Scope: String, CaseIterable {
        case user = "Starts When You Log In"
        case global = "Starts For All Users"
        case daemon = "System Services"
    }
    var editable: Bool { scope == .user }

    init(label: String, program: String, plistURL: URL, scope: Scope, enabled: Bool) {
        self.id = Self.stableID(for: plistURL, scope: scope)
        self.label = label
        self.program = program
        self.plistURL = plistURL
        self.scope = scope
        self.enabled = enabled
        let appURL = Self.owningApplication(forProgram: program)
        self.appURL = appURL
        self.displayName = Self.friendlyName(label: label, appURL: appURL)
    }

    private static let genericTails: Set<String> = [
        "agent", "updater", "update", "wake", "service", "xpcservice",
        "helper", "daemon", "launcher", "monitor", "login", "sync"
    ]
    private static let separatorRegex = try! NSRegularExpression(pattern: "[-_]+")
    private static let camelBoundaryRegex = try! NSRegularExpression(pattern: "(?<=[a-z0-9])(?=[A-Z])")
    private static let acronymBoundaryRegex = try! NSRegularExpression(pattern: "(?<=[A-Z])(?=[A-Z][a-z])")

    private static func stableID(for plistURL: URL, scope: Scope) -> String {
        let resourceID = try? plistURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let identity = resourceID.map(String.init(describing:)) ?? plistURL.standardizedFileURL.path
        return "\(scope.rawValue)|\(identity)"
    }

    private static func owningApplication(forProgram program: String) -> URL? {
        guard program.hasPrefix("/") else { return nil }
        let components = program.split(separator: "/")
        guard let appIndex = components.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        let path = "/" + components[...appIndex].joined(separator: "/")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// "com.dropbox.DropboxMacUpdate" → "Dropbox Mac Update"; generic tails keep their vendor segment.
    static func friendlyName(label: String, appURL: URL?) -> String {
        if let appURL {
            let bundle = Bundle(url: appURL)
            if let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String),
               !name.isEmpty {
                return name
            }
            return appURL.deletingPathExtension().lastPathComponent
        }

        let segments = label.split(separator: ".").map(String.init)
        guard let last = segments.last else { return label }
        let nameSegments = genericTails.contains(last.lowercased()) && segments.count >= 2
            ? Array(segments.suffix(2)) : [last]

        var spaced = nameSegments.joined(separator: " ")
        for regex in [separatorRegex, camelBoundaryRegex, acronymBoundaryRegex] {
            let range = NSRange(spaced.startIndex..., in: spaced)
            spaced = regex.stringByReplacingMatches(in: spaced, range: range, withTemplate: " ")
        }
        let titled = spaced.split(separator: " ").map { word -> String in
            let lower = word.lowercased()
            if lower == "xpcservice" { return "XPC Service" }
            if lower == "xpc" { return "XPC" }
            return word.first.map { String($0).uppercased() + word.dropFirst() } ?? String(word)
        }.joined(separator: " ")
        return titled.isEmpty ? label : titled
    }
}

enum LoginItemActionState: Hashable {
    case working
    case success(String)
    case failure(String)
    case cancelled(String)
}

struct LoginItemOutcome: Identifiable, Equatable {
    enum Kind: Hashable { case success, failure, cancelled }
    let id = UUID()
    let itemID: String
    let message: String
    let kind: Kind
}

protocol LoginItemToggleFileOperating {
    func itemExists(at url: URL) -> Bool
    func createDirectory(at url: URL) throws
    func moveItem(at source: URL, to destination: URL) throws
}

struct FileManagerLoginItemToggleFileOperator: LoginItemToggleFileOperating {
    private let fileManager: FileManager
    init(fileManager: FileManager = .default) { self.fileManager = fileManager }

    func itemExists(at url: URL) -> Bool { fileManager.fileExists(atPath: url.path) }
    func createDirectory(at url: URL) throws { try fileManager.createDirectory(at: url, withIntermediateDirectories: true) }
    func moveItem(at source: URL, to destination: URL) throws { try fileManager.moveItem(at: source, to: destination) }
}

private struct LoginItemToggleCollisionError: LocalizedError {
    let destination: URL
    var errorDescription: String? {
        "A launch item named \(destination.lastPathComponent) already exists there. Neither item was changed."
    }
}

struct LoginItemsScanSource {
    let directory: URL
    let scope: LaunchItem.Scope
    let enabled: Bool
}

enum LoginItemPlistReadError: LocalizedError, Equatable {
    case couldNotOpen
    case couldNotInspect
    case notRegularFile
    case invalidSize
    case exceedsMaximumSize
    case changedWhileReading
    case couldNotRead
    case invalidPropertyList
    case propertyListIsNotDictionary

    var errorDescription: String? {
        switch self {
        case .couldNotOpen: "Could not open this plist safely."
        case .couldNotInspect: "Could not inspect this plist safely."
        case .notRegularFile: "This plist is not a regular file."
        case .invalidSize: "This plist reported an invalid size."
        case .exceedsMaximumSize: "This plist exceeds the approved size limit."
        case .changedWhileReading: "This plist changed while it was being read."
        case .couldNotRead: "Could not read this plist safely."
        case .invalidPropertyList: "This file is not a valid property list."
        case .propertyListIsNotDictionary: "This property list is not a dictionary."
        }
    }
}

/// Shared non-following, non-blocking, size-capped POSIX reader for user-writable plist files.
enum SafePlistReader {
    static let defaultMaxBytes = 1_048_576

    static func readDictionary(
        at url: URL,
        maxBytes: Int = defaultMaxBytes,
        requireStableSize: Bool = true
    ) throws -> [String: Any] {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw LoginItemPlistReadError.couldNotOpen }
        defer { Darwin.close(descriptor) }

        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0 else { throw LoginItemPlistReadError.couldNotInspect }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw LoginItemPlistReadError.notRegularFile }
        guard info.st_size >= 0 else { throw LoginItemPlistReadError.invalidSize }
        guard info.st_size <= off_t(maxBytes) else { throw LoginItemPlistReadError.exceedsMaximumSize }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data: Data
        do {
            data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch {
            throw LoginItemPlistReadError.couldNotRead
        }
        guard data.count <= maxBytes else { throw LoginItemPlistReadError.exceedsMaximumSize }
        if requireStableSize, data.count != Int(info.st_size) {
            throw LoginItemPlistReadError.changedWhileReading
        }

        let propertyList: Any
        do {
            propertyList = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw LoginItemPlistReadError.invalidPropertyList
        }
        guard let dictionary = propertyList as? [String: Any] else {
            throw LoginItemPlistReadError.propertyListIsNotDictionary
        }
        return dictionary
    }
}

@MainActor
final class LoginItemsViewModel: ObservableObject {
    nonisolated static let maximumLoginItemPlistBytes = SafePlistReader.defaultMaxBytes

    @Published var items: [LaunchItem] = []
    @Published var loading = true
    @Published var diagnostics: ScanDiagnostics = .empty
    @Published var lastError: String?
    @Published private(set) var actionStates: [String: LoginItemActionState] = [:]
    @Published private(set) var latestOutcome: LoginItemOutcome?
    private var scanGeneration = 0

    private let disabledDir: URL
    private let userAgentsDir: URL
    private let toggleFileOperator: any LoginItemToggleFileOperating
    /// Test seam replacing the production rescan after a successful toggle.
    private let toggleRescan: (@MainActor () -> Void)?

    init(
        toggleFileOperator: any LoginItemToggleFileOperating = FileManagerLoginItemToggleFileOperator(),
        disabledDirectory: URL? = nil,
        userAgentsDirectory: URL? = nil,
        toggleRescan: (@MainActor () -> Void)? = nil
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.toggleFileOperator = toggleFileOperator
        self.disabledDir = disabledDirectory
            ?? home.appendingPathComponent("Library/Application Support/Geraldine/DisabledLaunchAgents")
        self.userAgentsDir = userAgentsDirectory ?? home.appendingPathComponent("Library/LaunchAgents")
        self.toggleRescan = toggleRescan
    }

    func items(in scope: LaunchItem.Scope) -> [LaunchItem] {
        items.filter { $0.scope == scope }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func load() {
        loading = true
        diagnostics = .empty
        try? FileManager.default.createDirectory(at: disabledDir, withIntermediateDirectories: true)
        scanGeneration += 1
        let generation = scanGeneration
        let userDir = userAgentsDir, disDir = disabledDir
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                Self.scan(sources: [
                    LoginItemsScanSource(directory: userDir, scope: .user, enabled: true),
                    LoginItemsScanSource(directory: disDir, scope: .user, enabled: false),
                    LoginItemsScanSource(directory: URL(fileURLWithPath: "/Library/LaunchAgents"), scope: .global, enabled: true),
                    LoginItemsScanSource(directory: URL(fileURLWithPath: "/Library/LaunchDaemons"), scope: .daemon, enabled: true)
                ])
            }.value
            guard generation == self.scanGeneration else { return }
            self.items = report.items
            self.diagnostics = report.diagnostics
            self.loading = false
        }
    }

    func toggle(_ item: LaunchItem) { runItemAction(for: item) { self.performToggle(item) } }
    func remove(_ item: LaunchItem) { runItemAction(for: item) { self.performRemoval(item) } }

    func noteRemovalCancelled(_ item: LaunchItem) {
        let message = "Kept \(item.displayName) unchanged."
        let state = LoginItemActionState.cancelled(message)
        actionStates[item.id] = state
        publishOutcome(itemID: item.id, message: message, kind: .cancelled)
        clearStateLater(state, for: item.id)
    }

    func actionState(for item: LaunchItem) -> LoginItemActionState? { actionStates[item.id] }

    private func runItemAction(for item: LaunchItem, work: @escaping @MainActor () -> Void) {
        guard item.editable, actionStates[item.id] != .working else { return }
        actionStates[item.id] = .working
        Task { @MainActor in
            await Task.yield()
            work()
        }
    }

    private func performToggle(_ item: LaunchItem) {
        let dest = (item.enabled ? disabledDir : userAgentsDir).appendingPathComponent(item.plistURL.lastPathComponent)
        do {
            if toggleFileOperator.itemExists(at: dest) { throw LoginItemToggleCollisionError(destination: dest) }
            try toggleFileOperator.createDirectory(at: dest.deletingLastPathComponent())
            try toggleFileOperator.moveItem(at: item.plistURL, to: dest)
            lastError = nil
            let message = "\(item.enabled ? "Disabled" : "Enabled") \(item.displayName)."
            let state = LoginItemActionState.success(message)
            actionStates[item.id] = state
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index].plistURL = dest
                items[index].enabled.toggle()
            }
            publishOutcome(itemID: item.id, message: message, kind: .success)
            clearStateLater(state, for: item.id)
            if let toggleRescan { toggleRescan() } else { load() }
        } catch {
            let message = "Could not \(item.enabled ? "disable" : "enable") \(item.displayName): \((error as NSError).localizedDescription)"
            lastError = message
            actionStates[item.id] = .failure(message)
            publishOutcome(itemID: item.id, message: message, kind: .failure)
        }
    }

    private func performRemoval(_ item: LaunchItem) {
        let result = TrashService.clean([ScanItem(url: item.plistURL, size: 0)])
        if let failure = result.failures.first {
            let message = "Could not remove \(item.displayName): \(failure.message)"
            lastError = message
            actionStates[item.id] = .failure(message)
            publishOutcome(itemID: item.id, message: message, kind: .failure)
        } else {
            lastError = nil
            let message = "Moved \(item.displayName) to the Trash."
            let state = LoginItemActionState.success(message)
            actionStates[item.id] = state
            items.removeAll { $0.id == item.id }
            publishOutcome(itemID: item.id, message: message, kind: .success)
            clearStateLater(state, for: item.id)
        }
        load()
    }

    private func publishOutcome(itemID: String, message: String, kind: LoginItemOutcome.Kind) {
        let outcome = LoginItemOutcome(itemID: itemID, message: message, kind: kind)
        latestOutcome = outcome
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2400))
            if latestOutcome == outcome { latestOutcome = nil }
        }
    }

    private func clearStateLater(_ state: LoginItemActionState, for id: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if actionStates[id] == state { actionStates[id] = nil }
        }
    }

    nonisolated static func scan(sources: [LoginItemsScanSource]) -> LoginItemsScanResult {
        var out: [LaunchItem] = []
        var diagnostics = ScanDiagnostics()
        let fm = FileManager.default
        for source in sources {
            guard fm.fileExists(atPath: source.directory.path) else { continue }
            do {
                let files = try fm.contentsOfDirectory(at: source.directory, includingPropertiesForKeys: nil)
                for url in files where url.pathExtension == "plist" {
                    diagnostics.noteScanned()
                    do {
                        let dictionary = try SafePlistReader.readDictionary(at: url, maxBytes: maximumLoginItemPlistBytes)
                        let label = (dictionary["Label"] as? String) ?? url.deletingPathExtension().lastPathComponent
                        let program = (dictionary["Program"] as? String)
                            ?? (dictionary["ProgramArguments"] as? [String])?.first ?? ""
                        out.append(LaunchItem(label: label, program: program, plistURL: url,
                                              scope: source.scope, enabled: source.enabled))
                    } catch {
                        diagnostics.noteSkipped(url, error)
                    }
                }
            } catch {
                diagnostics.noteSkipped(source.directory, error)
            }
        }
        diagnostics.finish()
        return LoginItemsScanResult(items: out, diagnostics: diagnostics)
    }
}

struct LoginItemsScanResult {
    var items: [LaunchItem]
    var diagnostics: ScanDiagnostics
}
