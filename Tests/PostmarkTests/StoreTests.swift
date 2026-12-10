import XCTest
@testable import Postmark

@MainActor
final class TestIsolationTests: XCTestCase {
    /// Guard rail: if this ever fails, tests would be writing into the user's
    /// real Application Support folder.
    func testAppSupportIsRedirectedUnderTests() {
        XCTAssertTrue(AppPaths.isRunningTests)
        XCTAssertFalse(AppPaths.supportDirectory.path.contains("/Library/Application Support"))
        XCTAssertTrue(AppPaths.supportDirectory.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertEqual(ActivityLog.shared.fileURL.deletingLastPathComponent().standardizedFileURL, AppPaths.supportDirectory.standardizedFileURL)
    }

    func testActivityLogRecordsInMemoryAndOnDisk() async throws {
        let marker = "isolation-check-\(UUID().uuidString)"
        ActivityLog.shared.record(marker, kind: .app)
        XCTAssertEqual(ActivityLog.shared.entries.last?.message, marker)
        // The append is asynchronous on a utility queue.
        for _ in 0..<40 {
            if let text = try? String(contentsOf: ActivityLog.shared.fileURL, encoding: .utf8), text.contains(marker) { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("entry never reached the temp activity log")
    }
}

@MainActor
final class AnalysisStoreTests: XCTestCase {
    func testCooldownRecordAndClear() {
        let temp = TempDir()
        let store = AnalysisStore(dbURL: temp.file("a.sqlite"), legacyCooldownURL: temp.file("cooldown.json"))
        XCTAssertFalse(store.isOnCooldown(messageID: "<x@y>"))
        store.recordProcessed(messageID: "<x@y>", subject: "s", sender: "a", category: "lead", forwarded: [], errors: [], tookAction: true)
        XCTAssertTrue(store.isOnCooldown(messageID: "<x@y>"))
        XCTAssertFalse(store.isOnCooldown(messageID: "<other@y>"))
        store.clearAll()
        XCTAssertFalse(store.isOnCooldown(messageID: "<x@y>"))
    }

    func testHostileMessageIDIsJustData() {
        let temp = TempDir()
        let store = AnalysisStore(dbURL: temp.file("a.sqlite"), legacyCooldownURL: temp.file("c.json"))
        let evil = "x'); DROP TABLE processed_message; --"
        store.recordProcessed(messageID: evil, subject: "s", sender: "a", category: "c", forwarded: [], errors: [], tookAction: true)
        XCTAssertTrue(store.isOnCooldown(messageID: evil))
        store.recordProcessed(messageID: "<after@y>", subject: "s", sender: "a", category: "c", forwarded: [], errors: [], tookAction: true)
        XCTAssertTrue(store.isOnCooldown(messageID: "<after@y>"), "table still exists")
    }

    func testPersistsAcrossReopenAndImportsLegacyLedger() throws {
        let temp = TempDir()
        let legacy = temp.file("cooldown.json")
        try JSONEncoder().encode(["<old@y>": Date()]).write(to: legacy)
        let first = AnalysisStore(dbURL: temp.file("a.sqlite"), legacyCooldownURL: legacy)
        XCTAssertTrue(first.isOnCooldown(messageID: "<old@y>"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "legacy ledger removed after import")
        first.recordProcessed(messageID: "<new@y>", subject: "", sender: "", category: "c", forwarded: [], errors: [], tookAction: true)

        let reopened = AnalysisStore(dbURL: temp.file("a.sqlite"), legacyCooldownURL: legacy)
        XCTAssertTrue(reopened.isOnCooldown(messageID: "<new@y>"))
    }

    func testExpiredLegacyEntriesAreNotOnCooldown() throws {
        let temp = TempDir()
        let legacy = temp.file("cooldown.json")
        try JSONEncoder().encode(["<ancient@y>": Date(timeIntervalSinceNow: -60 * 24 * 3600)]).write(to: legacy)
        let store = AnalysisStore(dbURL: temp.file("a.sqlite"), legacyCooldownURL: legacy)
        XCTAssertFalse(store.isOnCooldown(messageID: "<ancient@y>"))
    }
}

@MainActor
final class RulesStoreTests: XCTestCase {
    private func store(_ temp: TempDir, template: URL? = nil, keys: InMemoryKeyStore = InMemoryKeyStore()) -> RulesStore {
        RulesStore(
            fileURL: temp.file("PostmarkRules.json"),
            templateURL: template,
            analysis: AnalysisStore(dbURL: temp.file("a.sqlite"), legacyCooldownURL: temp.file("c.json")),
            keyStore: keys
        )
    }

    private var templateURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Postmark/Resources/PostmarkRules.json.template")
    }

    func testSeedsFromTemplateOnFirstLoad() throws {
        let temp = TempDir()
        let rules = try XCTUnwrap(store(temp, template: templateURL).load())
        XCTAssertEqual(rules.rules.map(\.id).sorted(), ["lead", "low-priority", "other", "receipt"].sorted())
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.file("PostmarkRules.json").path))
    }

    func testFallsBackToBuiltInRulesWithoutTemplate() throws {
        let temp = TempDir()
        XCTAssertNotNil(store(temp, template: temp.file("missing.template")).load())
    }

    func testSaveRoundTrip() throws {
        let temp = TempDir()
        let s = store(temp)
        let rules = try Fixtures.rules()
        try s.save(rules: rules)
        XCTAssertEqual(s.load(), rules)
    }

    func testValidationRejectsMisconfigurations() throws {
        let cases: [(String, (inout [String: Any]) -> Void)] = [
            ("wrong version", { $0["version"] = 2 }),
            ("duplicate ids", { j in
                var r = j["rules"] as! [[String: Any]]; r[1]["id"] = "lead"; j["rules"] = r }),
            ("no rules", { $0["rules"] = [] }),
            ("draft without prompt", { j in
                var r = j["rules"] as! [[String: Any]]; r[0]["action"] = ["draftReply": true]; j["rules"] = r }),
            ("forward without @", { j in
                var r = j["rules"] as! [[String: Any]]; r[1]["action"] = ["forwardTo": "hubdoc"]; j["rules"] = r }),
            ("blank move", { j in
                var r = j["rules"] as! [[String: Any]]; r[2]["action"] = ["move": "  "]; j["rules"] = r }),
            ("empty classifier prompt", { $0["classifier"] = ["prompt": "  "] }),
        ]
        for (name, mutate) in cases {
            let temp = TempDir()
            let s = store(temp)
            try JSONSerialization.data(withJSONObject: Fixtures.rulesJSON(mutate)).write(to: temp.file("PostmarkRules.json"))
            XCTAssertNil(s.load(), name)
        }
    }

    func testUndecodableFileFailsClosed() throws {
        let temp = TempDir()
        try Data("{ not json".utf8).write(to: temp.file("PostmarkRules.json"))
        XCTAssertNil(store(temp).load())
    }

    func testSiloAddressComesFromKeyStoreAndCooldownFromAnalysis() {
        let temp = TempDir()
        let s = store(temp, keys: InMemoryKeyStore(labels: [KeychainService.siloInboundLabel: "abc@mail.silo.day"]))
        XCTAssertEqual(s.siloAddress, "abc@mail.silo.day")
        XCTAssertEqual(store(TempDir()).siloAddress, "")

        s.recordProcessed(result: TriageResult(messageID: "<c@d>", subject: "", sender: "", category: "other", forwarded: [], errors: [], tookAction: true))
        XCTAssertTrue(s.isOnCooldown(messageID: "<c@d>"))
        s.clearAnalysis()
        XCTAssertFalse(s.isOnCooldown(messageID: "<c@d>"))
    }
}
