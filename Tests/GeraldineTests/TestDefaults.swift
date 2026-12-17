import XCTest

/// `UserDefaults` for tests, kept in a temporary folder that is deleted when the test process exits.
///
/// macOS saves a suite with a plain name in ~/Library/Preferences. `removePersistentDomain` empties
/// that file but never deletes it, so every run left hundreds of files in the home folder. A suite
/// named by a path is saved at that path instead and otherwise behaves the same.
enum TestDefaults {
    /// New, empty defaults for one test.
    static func make() -> UserDefaults { open(newSuite()) }

    /// For a test that also needs the suite's name, to open it again or read all it stores.
    static func newSuite() -> String { folder.appendingPathComponent(UUID().uuidString).path }

    static func open(_ suite: String) -> UserDefaults { UserDefaults(suiteName: suite)! }

    private static let folder: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("GeraldineTestDefaults-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(at: folder) }
        return url
    }()
}

final class TestDefaultsTests: XCTestCase {
    func testSettingsAreSavedInTheTemporaryFolder() {
        let suite = TestDefaults.newSuite()
        TestDefaults.open(suite).set(true, forKey: "saved")

        XCTAssertTrue(suite.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertTrue(TestDefaults.open(suite).bool(forKey: "saved"))
        let saved = NSPredicate { _, _ in FileManager.default.fileExists(atPath: suite + ".plist") }
        wait(for: [expectation(for: saved, evaluatedWith: nil)], timeout: 10)
    }

    func testNoOtherTestOpensASuiteItself() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let offenders = try FileManager.default.contentsOfDirectory(at: tests, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "TestDefaults.swift" }
            .filter { try String(contentsOf: $0, encoding: .utf8).contains("UserDefaults(suiteName:") }
            .map(\.lastPathComponent)
        XCTAssertEqual(offenders, [], "Use TestDefaults, or every run leaves a file in ~/Library/Preferences")
    }
}
