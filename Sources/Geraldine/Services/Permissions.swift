import AppKit
import ApplicationServices
import CoreGraphics

enum Permissions {
    /// Best-effort Full Disk Access check: try directly opening a TCC-protected location.
    static func hasFullDiskAccess() -> Bool {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let probes = [
            "Library/Safari/History.db",
            "Library/Application Support/com.apple.TCC/TCC.db",
            "Library/Mail"
        ].map { home.appendingPathComponent($0) }

        var foundProbe = false
        for probe in probes {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: probe.path, isDirectory: &isDirectory) else { continue }
            foundProbe = true
            if isDirectory.boolValue {
                if (try? fm.contentsOfDirectory(at: probe, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) != nil {
                    return true
                }
            } else if let handle = try? FileHandle(forReadingFrom: probe) {
                try? handle.close()
                return true
            }
        }
        return !foundProbe
    }

    static func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openFullDiskAccessSettings() { openPrivacyPane("Privacy_AllFiles") }
    static func hasAccessibilityAccess() -> Bool { AXIsProcessTrusted() }

    @discardableResult
    static func requestAccessibilityAccess() -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    static func openAccessibilitySettings() { openPrivacyPane("Privacy_Accessibility") }
    static func hasScreenRecordingAccess() -> Bool { CGPreflightScreenCaptureAccess() }
    @discardableResult static func requestScreenRecordingAccess() -> Bool { CGRequestScreenCaptureAccess() }
    static func openScreenRecordingSettings() { openPrivacyPane("Privacy_ScreenCapture") }
}
