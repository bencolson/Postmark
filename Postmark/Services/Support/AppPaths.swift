import Foundation

/// Where Postmark keeps its files: rules, the analysis/cooldown database and
/// the activity log.
///
/// Under XCTest this resolves to a throwaway per-process temp directory, so no
/// test can ever read or write the real `~/Library/Application Support/Postmark`
/// (the user's rules, cooldown ledger or activity history), even through a
/// singleton that a test reaches by accident.
enum AppPaths {
    static let isRunningTests: Bool =
        NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    static let supportDirectory: URL = {
        let dir: URL
        if isRunningTests {
            dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PostmarkTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Postmark", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func file(_ name: String) -> URL {
        supportDirectory.appendingPathComponent(name)
    }
}
