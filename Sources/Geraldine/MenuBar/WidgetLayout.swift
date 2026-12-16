import Foundation
import Combine

/// A metric that can appear as a resizable widget in the menu-bar popover.
/// The first item in the layout also drives the live menu-bar status item.
enum MetricKind: String, Codable, CaseIterable, Identifiable {
    case temperature, cpu, gpu, memory, storage, battery, network

    var id: String { rawValue }
    var isTimeSeries: Bool { self != .battery && self != .storage }
    func isAvailable(hasBattery: Bool) -> Bool { self != .battery || hasBattery }
    func title(hasBattery: Bool) -> String { self == .battery && !hasBattery ? "Power" : title }
    func icon(hasBattery: Bool) -> String { self == .battery && !hasBattery ? "powerplug" : icon }

    var title: String {
        switch self {
        case .temperature: "Temperature"
        case .cpu:         "CPU"
        case .gpu:         "GPU"
        case .memory:      "Memory"
        case .storage:     "Storage"
        case .battery:     "Battery"
        case .network:     "Network"
        }
    }

    var icon: String {
        switch self {
        case .temperature: "thermometer.medium"
        case .cpu, .gpu:   "cpu"
        case .memory:      "memorychip"
        case .storage:     "internaldrive"
        case .battery:     "battery.100"
        case .network:     "wifi"
        }
    }
}

/// What a widget tile holds. Only metrics can drive the live menu-bar status item.
enum WidgetKind: Hashable, Identifiable {
    case metric(MetricKind)
    case keepAwake
    case appearance
    case calendar
    case aiUsage(AIUsageIdentity)

    var id: String {
        switch self {
        case .metric(let metric):    metric.rawValue
        case .keepAwake:             "keepAwake"
        case .appearance:            "appearance"
        case .calendar:              "calendar"
        case .aiUsage(let identity): identity.widgetID
        }
    }

    init?(id: String) {
        switch id {
        case "keepAwake":  self = .keepAwake
        case "appearance": self = .appearance
        case "calendar":   self = .calendar
        default:
            if let identity = AIUsageIdentity.from(widgetID: id) {
                self = .aiUsage(identity)
            } else if let metric = MetricKind(rawValue: id) {
                self = .metric(metric)
            } else {
                return nil
            }
        }
    }

    static func aiUsage(_ provider: AICodingProvider) -> WidgetKind { .aiUsage(AIUsageIdentity(provider)) }
    /// The calendar (month grid + world clocks) is pinned full-width and cannot resize.
    var canResize: Bool { self != .calendar }
    var metric: MetricKind? {
        if case .metric(let metric) = self { return metric }
        return nil
    }

    var title: String {
        switch self {
        case .metric(let metric):    metric.title
        case .keepAwake:             "Keep Awake"
        case .appearance:            "Appearance"
        case .calendar:              "Calendar & Clocks"
        case .aiUsage(let identity):
            identity.folderName.map { "\(identity.provider.title) · \($0)" } ?? identity.provider.title
        }
    }

    func title(hasBattery: Bool) -> String {
        if case .metric(let metric) = self { return metric.title(hasBattery: hasBattery) }
        return title
    }
}

/// Encoded as a single string so legacy layouts storing bare `MetricKind` raw values still decode.
extension WidgetKind: Codable {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let kind = WidgetKind(id: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown widget kind \"\(raw)\""))
        }
        self = kind
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}

/// Uniform tile sizes on the popover's four-column grid (1, 2, or 4 tracks).
enum WidgetSize: String, Codable, CaseIterable {
    case small, medium, large

    var span: Int {
        switch self {
        case .small:  1
        case .medium: 2
        case .large:  4
        }
    }

    var label: String {
        switch self {
        case .small:  "Small"
        case .medium: "Medium"
        case .large:  "Large"
        }
    }

    var next: WidgetSize {
        switch self {
        case .small:  .medium
        case .medium: .large
        case .large:  .small
        }
    }
}

struct WidgetItem: Codable, Identifiable, Equatable {
    var kind: WidgetKind
    var size: WidgetSize
    var isShown: Bool
    var id: String { kind.id }

    init(_ kind: WidgetKind, _ size: WidgetSize, isShown: Bool = true) {
        self.kind = kind
        // Non-resizable tiles (calendar) stay pinned to full width at the model level.
        self.size = kind.canResize ? size : .large
        self.isShown = isShown
    }

    init(_ metric: MetricKind, _ size: WidgetSize, isShown: Bool = true) {
        self.init(.metric(metric), size, isShown: isShown)
    }

    private enum CodingKeys: String, CodingKey { case kind, size, isShown }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try container.decode(WidgetKind.self, forKey: .kind),
                  try container.decode(WidgetSize.self, forKey: .size),
                  isShown: try container.decodeIfPresent(Bool.self, forKey: .isShown) ?? true)
    }
}

/// Ordered, persisted list of menu-bar widgets. Index 0 metric drives the live status item.
@MainActor
final class WidgetLayoutStore: ObservableObject {
    @Published private(set) var items: [WidgetItem]
    /// Staged moves publish `items` immediately; drops notify consumers when committed metric changes.
    let committedItemsDidChange = PassthroughSubject<Void, Never>()
    private let defaults: UserDefaults
    /// Last persisted order, read by the status item so live reorder drags never flicker the bar.
    private var committedItems: [WidgetItem]

    private static let key = "geraldine.widgetLayout.v3"
    private static let previousKey = "geraldine.widgetLayout.v2"
    private static let legacyKey = "geraldine.widgetLayout.v1"
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()
    private static let knownKinds: [WidgetKind] = MetricKind.allCases.map(WidgetKind.metric)
        + [.keepAwake, .appearance, .calendar]
        + AICodingProvider.allCases.map { WidgetKind.aiUsage($0) }

    /// Keep Awake defaults to the full-width watch panel so all controls show without resizing.
    static let defaults: [WidgetItem] = [
        WidgetItem(.temperature, .medium),
        WidgetItem(.appearance, .medium),
        WidgetItem(.keepAwake, .large),
        WidgetItem(.cpu, .small),
        WidgetItem(.memory, .small),
        WidgetItem(.gpu, .medium, isShown: false),
        WidgetItem(.network, .medium),
        WidgetItem(.storage, .small, isShown: false),
        WidgetItem(.battery, .small, isShown: false),
        WidgetItem(.calendar, .large, isShown: false)
    ] + ([.codex, .claude, .cursor, .grok, .antigravity, .opencode, .pi, .muse] as [AICodingProvider])
        .map { WidgetItem(.aiUsage($0), .small, isShown: false) }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let current = Self.load(key: Self.key, legacySizes: false, defaults: defaults)
        let migrated = current == nil
            ? (Self.load(key: Self.previousKey, legacySizes: false, defaults: defaults)
               ?? Self.load(key: Self.legacyKey, legacySizes: true, defaults: defaults))
            : nil
        let loaded = current ?? migrated.map(Self.upgradingKeepAwakeToWatchPanel) ?? Self.defaults
        items = loaded
        committedItems = loaded
        if migrated != nil { Self.save(loaded, key: Self.key, defaults: defaults) }
    }

    /// First eligible metric in `committedItems` (preferring visible items); skips non-metrics.
    func menuBarKind(hasBattery: Bool) -> MetricKind {
        var fallback: MetricKind?
        for item in committedItems {
            guard let metric = item.kind.metric, metric.isAvailable(hasBattery: hasBattery) else { continue }
            if item.isShown { return metric }
            if fallback == nil { fallback = metric }
        }
        return fallback ?? .temperature
    }

    /// Single source of truth for grid rendering and drag hit-testing eligibility.
    nonisolated static func isEligible(_ kind: WidgetKind, hasBattery: Bool, calendarInPopover: Bool) -> Bool {
        switch kind {
        case .metric(let metric):  metric.isAvailable(hasBattery: hasBattery)
        case .calendar:            calendarInPopover
        case .keepAwake, .appearance, .aiUsage: true
        }
    }

    func visibleItems(hasBattery: Bool, calendarInPopover: Bool) -> [WidgetItem] {
        items.filter { $0.isShown && Self.isEligible($0.kind, hasBattery: hasBattery, calendarInPopover: calendarInPopover) }
    }

    func cycleSize(_ kind: WidgetKind) {
        guard kind.canResize, let idx = index(of: kind) else { return }
        items[idx].size = items[idx].size.next
        persist()
    }

    func setSize(_ kind: WidgetKind, _ size: WidgetSize) {
        guard kind.canResize, let idx = index(of: kind), items[idx].size != size else { return }
        items[idx].size = size
        persist()
    }

    func moveToFront(_ kind: WidgetKind) {
        guard let first = items.first?.kind, first != kind else { return }
        move(kind, before: first)
    }

    func setShown(_ kind: WidgetKind, _ isShown: Bool) {
        if let idx = index(of: kind) { items[idx].isShown = isShown }
        else { items.append(WidgetItem(kind, .small, isShown: isShown)) }
        persist()
    }

    /// Inserts newly discovered logins right after their provider's existing tiles,
    /// mirroring the default tile's size and visibility for sibling accounts.
    func ensureAIUsageIdentities(_ identities: [AIUsageIdentity]) {
        var next = items
        for identity in identities where !next.contains(where: { $0.kind == .aiUsage(identity) }) {
            let defaultTile = next.first { $0.kind == .aiUsage(identity.provider) }
            let item = WidgetItem(.aiUsage(identity), defaultTile?.size ?? .small,
                                  isShown: !identity.accountKey.isEmpty && defaultTile?.isShown == true)
            let lastOfProvider = next.lastIndex {
                if case .aiUsage(let other) = $0.kind { return other.provider == identity.provider }
                return false
            }
            next.insert(item, at: lastOfProvider.map { $0 + 1 } ?? next.endIndex)
        }
        guard next != items else { return }
        items = next
        persist()
    }

    /// Live reorder during drag — intentionally skips persistence until `persistNow()` on drop.
    func stageMove(_ dragged: WidgetKind, toIndexOf target: WidgetKind) {
        guard dragged != target, let from = index(of: dragged), let to = index(of: target), from != to else { return }
        items.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }

    func stageMoveToEnd(_ kind: WidgetKind) {
        guard let from = index(of: kind), from != items.count - 1 else { return }
        var updated = items
        updated.append(updated.remove(at: from))
        items = updated
    }

    func persistNow() { persist() }

    /// Escape-cancel path: restores the last persisted order without modifying `committedItems`.
    func revertStagedChanges() {
        if items != committedItems { items = committedItems }
    }

    func move(_ dragged: WidgetKind, before target: WidgetKind) {
        guard dragged != target, let from = index(of: dragged) else { return }
        var arr = items
        let moved = arr.remove(at: from)
        arr.insert(moved, at: arr.firstIndex { $0.kind == target } ?? arr.count)
        items = arr
        persist()
    }

    func reset() {
        items = Self.defaults
        persist()
    }

    func replaceItems(_ replacements: [WidgetItem]) {
        guard !replacements.isEmpty else { return }
        items = Self.completed(replacements)
        persist()
    }

    private func index(of kind: WidgetKind) -> Int? { items.firstIndex { $0.kind == kind } }

    private func persist() {
        let changed = committedItems != items
        committedItems = items
        Self.save(items, key: Self.key, defaults: defaults)
        if changed { committedItemsDidChange.send() }
    }

    private static func save(_ items: [WidgetItem], key: String, defaults: UserDefaults) {
        if let data = try? encoder.encode(items) { defaults.set(data, forKey: key) }
    }

    /// One-time v2/v1 upgrade: the approved design requires the full-width watch face.
    nonisolated static func upgradingKeepAwakeToWatchPanel(_ items: [WidgetItem]) -> [WidgetItem] {
        var upgraded = items
        if let index = upgraded.firstIndex(where: { $0.kind == .keepAwake }) {
            upgraded[index].size = .large
        }
        return upgraded
    }

    private struct StoredItem: Decodable {
        let kind: String
        let size: String
        let isShown: Bool?
    }

    /// `legacySizes` decodes the v1 two-size scheme where "large" meant `.medium` (except network).
    private static func load(key: String, legacySizes: Bool, defaults: UserDefaults) -> [WidgetItem]? {
        guard let data = defaults.data(forKey: key),
              let stored = try? decoder.decode([StoredItem].self, from: data) else { return nil }
        let decoded = stored.compactMap { item -> WidgetItem? in
            guard let kind = WidgetKind(id: item.kind) else { return nil }
            var size = WidgetSize(rawValue: item.size) ?? defaultItem(for: kind).size
            if legacySizes, size == .large { size = kind == .metric(.network) ? .large : .medium }
            return WidgetItem(kind, size, isShown: item.isShown ?? true)
        }
        return decoded.isEmpty ? nil : completed(decoded)
    }

    private static func completed(_ items: [WidgetItem]) -> [WidgetItem] {
        var seen = Set<WidgetKind>()
        var result = items.filter { seen.insert($0.kind).inserted }
        for kind in knownKinds where !seen.contains(kind) {
            // Saved layouts predate Appearance. Give it its default spot above Keep Awake, not the far end.
            let spot = kind == .appearance ? result.firstIndex { $0.kind == .keepAwake } : nil
            result.insert(defaultItem(for: kind), at: spot ?? result.endIndex)
        }
        return result
    }

    private static func defaultItem(for kind: WidgetKind) -> WidgetItem {
        defaults.first { $0.kind == kind } ?? WidgetItem(kind, kind.canResize ? .small : .large)
    }
}
