import SwiftUI

struct ScanItem: Identifiable, Hashable {
    let url: URL
    var name: String
    var detail: String
    var size: UInt64
    /// Optional app bundle used to give browser/app rows their real identity (presentation-only).
    var identityURL: URL?

    /// URL identity keeps selection, contextual symbols, and row transitions attached across passes.
    var id: String { url.standardizedFileURL.path }

    init(url: URL, name: String? = nil, detail: String = "", size: UInt64, identityURL: URL? = nil) {
        self.url = url
        self.name = name ?? url.lastPathComponent
        self.detail = detail
        self.size = size
        self.identityURL = identityURL
    }
}

struct ScanGroup: Identifiable {
    var title: String
    var icon: String
    var tint: Color
    var items: [ScanItem]
    /// Whether cleaning these is "safe by default" (pre-checked for the user).
    var safeByDefault: Bool = true

    var id: String { title }
    var totalSize: UInt64 { items.reduce(0) { $0 + $1.size } }
}

/// Background scan payload: grouped results plus gathered diagnostics.
struct ScanReport {
    var groups: [ScanGroup]
    var diagnostics: ScanDiagnostics
}

extension Array where Element == ScanGroup {
    func items(in selection: Set<String>) -> [ScanItem] {
        flatMap(\.items).filter { selection.contains($0.id) }
    }
    func selectedSize(_ selection: Set<String>) -> UInt64 {
        items(in: selection).reduce(0) { $0 + $1.size }
    }
    var defaultSelection: Set<String> {
        Set(filter(\.safeByDefault).flatMap(\.items).map(\.id))
    }
}

/// Bounded, order-preserving concurrency for independent scan work.
enum ScanWork {
    /// Runs `transform` over `inputs` with at most `limit` in flight and returns outputs in input order.
    static func map<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        limit: Int = 4,
        awaiting: ((Int) async -> Void)? = nil,
        _ transform: @escaping @Sendable (Input) -> Output
    ) async -> [Output] {
        guard !inputs.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, Output).self) { group in
            var results = [Output?](repeating: nil, count: inputs.count)
            var launched = 0
            var delivered = 0
            func launchNext(into group: inout TaskGroup<(Int, Output)>) {
                guard launched < inputs.count else { return }
                let index = launched
                group.addTask { (index, transform(inputs[index])) }
                launched += 1
            }
            for _ in 0..<max(1, limit) { launchNext(into: &group) }
            await awaiting?(0)
            while let (index, output) = await group.next() {
                results[index] = output
                launchNext(into: &group)
                while delivered < inputs.count, results[delivered] != nil {
                    delivered += 1
                    if delivered < inputs.count { await awaiting?(delivered) }
                }
            }
            return results.compactMap { $0 }
        }
    }
}
