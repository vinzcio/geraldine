import AppKit
import Combine
import CoreLocation
import CoreWLAN
import Foundation
import Network

struct NetworkSpeedTestDisclosure: Equatable, Sendable {
    let destination: String
    let downloadByteCount: Int
    let uploadByteCount: Int

    static let current = NetworkSpeedTestDisclosure(
        destination: "Cloudflare",
        downloadByteCount: 25_000_000,
        uploadByteCount: 10_000_000
    )

    var text: String {
        "Runs a speed test with \(destination); each test transfers up to \(downloadByteCount / 1_000_000) MB down and \(uploadByteCount / 1_000_000) MB up."
    }
}

/// Live view of the Mac's own network connection and on-demand throughput test.
/// Live up/down byte rates live in `SystemMonitor`; SSID requires Location access on macOS 14+.
@MainActor
final class NetworkMonitor: NSObject, ObservableObject {
    enum Connection: Equatable {
        case wifi, ethernet, other, offline

        var label: String {
            switch self {
            case .wifi:     return "Wi-Fi"
            case .ethernet: return "Ethernet"
            case .other:    return "Connected"
            case .offline:  return "Offline"
            }
        }

        var icon: String {
            switch self {
            case .wifi:     return "wifi"
            case .ethernet: return "cable.connector"
            case .other:    return "network"
            case .offline:  return "wifi.slash"
            }
        }
    }

    struct Security: Equatable {
        var label: String
        var strong: Bool
        static let unknown = Security(label: "—", strong: true)
    }

    enum NameAccess: Equatable { case authorized, undetermined, denied }
    enum SpeedPhase: Equatable { case download, upload }
    enum SpeedTest: Equatable {
        case idle
        case running(SpeedPhase)
        case done(down: Double, up: Double)   // Mbps
        case failed
    }

    @Published private(set) var connection: Connection = .other
    @Published private(set) var online = true
    @Published private(set) var ssid: String?
    @Published private(set) var security = Security.unknown
    @Published private(set) var rssi: Int?            // dBm
    @Published private(set) var linkRateMbps: Double?
    @Published private(set) var locationAuthorized = false
    @Published private(set) var nameAccess: NameAccess = .undetermined
    @Published private(set) var speedTest: SpeedTest = .idle

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.vincent.geraldine.netpath")
    private lazy var wifiClient = CWWiFiClient.shared()
    private lazy var locationManager: CLLocationManager = {
        let m = CLLocationManager()
        m.delegate = self
        return m
    }()
    private var pathStarted = false
    private var timer: Timer?

    override init() {
        super.init()
    }

    func start(interval: TimeInterval = 3) {
        if !pathStarted {
            pathStarted = true
            refreshNameAccess()
            pathMonitor.pathUpdateHandler = { [weak self] path in
                let connection = Self.classify(path)
                let online = path.status == .satisfied
                Task { @MainActor in self?.apply(connection: connection, online: online) }
            }
            pathMonitor.start(queue: pathQueue)
        }
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshWiFi() }
        }
        t.tolerance = 1
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// 0…1 signal strength derived from RSSI (-100 dBm → 0, -50 dBm → 1).
    var signalFraction: Double? { rssi.map { max(0, min(1, Double($0 + 100) / 50)) } }
    var displayName: String { ssid ?? connection.label }
    var canShowName: Bool { locationAuthorized }

    private func apply(connection: Connection, online: Bool) {
        self.connection = connection
        self.online = online
        refreshWiFi()
    }

    func refreshWiFi() {
        guard let iface = wifiClient.interface() else {
            setIfChanged(nil, nil, nil, .unknown)
            return
        }
        let isWiFi = connection == .wifi
        let r = iface.rssiValue()
        let rate = iface.transmitRate()
        setIfChanged(
            (isWiFi && locationAuthorized) ? iface.ssid() : nil,
            (isWiFi && r != 0) ? r : nil,
            (isWiFi && rate > 0) ? rate : nil,
            isWiFi ? Self.security(from: iface.security()) : .unknown
        )
    }

    private func setIfChanged(_ newSSID: String?, _ newRSSI: Int?, _ newRate: Double?, _ newSecurity: Security) {
        if ssid != newSSID { ssid = newSSID }
        if rssi != newRSSI { rssi = newRSSI }
        if linkRateMbps != newRate { linkRateMbps = newRate }
        if security != newSecurity { security = newSecurity }
    }

    // MARK: - Wi-Fi name access (Location)

    func refreshNameAccess() {
        let status = locationManager.authorizationStatus
        nameAccess = Self.nameAccess(for: status)
        locationAuthorized = Self.isAuthorized(status)
        refreshWiFi()
    }

    func requestNameAccess() {
        refreshNameAccess()
        switch nameAccess {
        case .undetermined:
            NSApp.activate(ignoringOtherApps: true)
            locationManager.requestWhenInUseAuthorization()
            locationManager.requestLocation()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                refreshNameAccess()
            }
        case .denied:
            Self.openLocationSettings()
        case .authorized:
            break
        }
    }

    func requestNameAccessAndOpenSettings() {
        requestNameAccess()
        Self.openLocationSettings()
    }

    static func openLocationSettings() {
        Permissions.openPrivacyPane("Privacy_LocationServices")
    }

    private static func isAuthorized(_ status: CLAuthorizationStatus) -> Bool {
        nameAccess(for: status) == .authorized
    }

    private static func nameAccess(for status: CLAuthorizationStatus) -> NameAccess {
        switch status {
        case .authorizedAlways, .authorizedWhenInUse: return .authorized
        case .notDetermined:                          return .undetermined
        default:                                      return .denied
        }
    }

    // MARK: - Classification

    private nonisolated static func classify(_ path: NWPath) -> Connection {
        guard path.status == .satisfied else { return .offline }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.wiredEthernet) { return .ethernet }
        return .other
    }

    private static func security(from security: CWSecurity) -> Security {
        switch security {
        case .none: return Security(label: "Open", strong: false)
        case .WEP, .dynamicWEP: return Security(label: "WEP", strong: false)
        case .wpaPersonal, .wpaPersonalMixed, .wpaEnterprise, .wpaEnterpriseMixed: return Security(label: "WPA", strong: false)
        case .wpa2Personal, .wpa2Enterprise, .personal, .enterprise: return Security(label: "WPA2", strong: true)
        case .wpa3Personal, .wpa3Enterprise, .wpa3Transition: return Security(label: "WPA3", strong: true)
        case .OWE, .oweTransition: return Security(label: "Enhanced Open", strong: true)
        default: return .unknown
        }
    }

    // MARK: - Speed test

    func runSpeedTest() {
        if case .running = speedTest { return }
        speedTest = .running(.download)
        Task {
            do {
                let down = try await Self.measureDownload()
                self.speedTest = .running(.upload)
                let up = (try? await Self.measureUpload()) ?? 0
                self.speedTest = .done(down: down, up: up)
            } catch {
                self.speedTest = .failed
            }
        }
    }

    func resetSpeedTest() { speedTest = .idle }

    nonisolated private static func measureThroughput(
        urlString: String,
        configure: (inout URLRequest) -> Void,
        transfer: (URLRequest) async throws -> Int
    ) async throws -> Double {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        configure(&request)
        let start = Date()
        let byteCount = try await transfer(request)
        let seconds = max(Date().timeIntervalSince(start), 0.001)
        return Double(byteCount) * 8 / seconds / 1_000_000
    }

    nonisolated private static func measureDownload() async throws -> Double {
        let bytes = NetworkSpeedTestDisclosure.current.downloadByteCount
        return try await measureThroughput(
            urlString: "https://speed.cloudflare.com/__down?bytes=\(bytes)",
            configure: { $0.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData },
            transfer: { request in
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
                    throw URLError(.badServerResponse)
                }
                return data.count
            }
        )
    }

    nonisolated private static func measureUpload() async throws -> Double {
        let payload = Data(count: NetworkSpeedTestDisclosure.current.uploadByteCount)
        return try await measureThroughput(
            urlString: "https://speed.cloudflare.com/__up",
            configure: {
                $0.httpMethod = "POST"
                $0.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            },
            transfer: { request in
                let (_, response) = try await URLSession.shared.upload(for: request, from: payload)
                guard ((response as? HTTPURLResponse)?.statusCode ?? 500) < 400 else {
                    throw URLError(.badServerResponse)
                }
                return payload.count
            }
        )
    }
}

extension NetworkMonitor: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.refreshNameAccess() }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in self.refreshNameAccess() }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.refreshNameAccess() }
    }
}
