import Darwin
import Foundation
import IOKit

/// Static hardware identity for the Mac running Geraldine.
struct HardwareInfo: Sendable {
    var modelName: String
    var modelIdentifier: String?

    var displayName: String { modelName.isEmpty ? "Mac" : modelName }
    var isPortable: Bool { modelName.localizedCaseInsensitiveContains("MacBook") }

    /// Read once per process from the IO registry and sysctl; no subprocess.
    static let current = HardwareInfo.detect()

    static func detect() -> HardwareInfo {
        let identifier = sysctlString("hw.model")
        let name = registryProductName().flatMap(marketingName) ?? fallbackModelName(for: identifier)
        return HardwareInfo(modelName: name, modelIdentifier: identifier)
    }

    /// Apple silicon publishes the marketing name in the device tree, for
    /// example "MacBook Air (M2, 2022)". Intel Macs have no such node.
    private static func registryProductName() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        let value = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        if let data = value as? Data {
            return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        }
        return value as? String
    }

    /// "MacBook Air (M2, 2022)" → "MacBook Air", matching System Information's Model Name.
    static func marketingName(_ productName: String) -> String? {
        let base = productName.split(separator: "(", maxSplits: 1).first.map(String.init) ?? productName
        let name = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func fallbackModelName(for identifier: String?) -> String {
        guard let identifier, !identifier.isEmpty else { return "Mac" }
        let families = [
            ("MacBookPro", "MacBook Pro"), ("MacBookAir", "MacBook Air"), ("MacBook", "MacBook"),
            ("iMacPro", "iMac Pro"), ("iMac", "iMac"), ("Macmini", "Mac mini"),
            ("MacPro", "Mac Pro"), ("MacStudio", "Mac Studio")
        ]
        return families.first { identifier.localizedCaseInsensitiveContains($0.0) }?.1 ?? "Mac"
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }

        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }

        let value = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
