import XCTest
@testable import Postmark

/// M5 (parser hardening and forwarding guardrails).
final class SenderParsingTests: XCTestCase {
    func testSpoofedDisplayNameCannotHijackAddress() {
        let s = MailPoller.parseSender(#""Victim <victim@corp.com>" <attacker@evil.com>"#)
        XCTAssertEqual(s.email, "attacker@evil.com")
        let n = MailPoller.parseSender("Jane Doe <jane@example.com>")
        XCTAssertEqual(n.name, "Jane Doe")
        XCTAssertEqual(n.email, "jane@example.com")
    }

    func testParenthesisedNames() {
        let simple = MailPoller.parseSender("jane@example.com (Jane Doe)")
        XCTAssertEqual(simple.email, "jane@example.com")
        XCTAssertEqual(simple.name, "Jane Doe")
        let nested = MailPoller.parseSender("a@corp.com (Name (Accounts))")
        XCTAssertEqual(nested.email, "a@corp.com")
        XCTAssertEqual(nested.name, "Name (Accounts)")
    }

    func testEmailValidation() {
        XCTAssertTrue(MailPoller.isValidEmailAddress("user+tag@example.co.uk"))
        for bad in ["a@b.com, victim@corp.com", "a@b.com\nBcc: evil@x.com", "<a@b.com>", "nodomain@localhost", "two@@at.com", ""] {
            XCTAssertFalse(MailPoller.isValidEmailAddress(bad), bad)
        }
    }
}

final class HeaderFlagTests: XCTestCase {
    func testAutoSubmittedAndJunkBlockBodyDocs() {
        XCTAssertTrue(MIMEParser.headerFlags(source: "From: a@b.com\r\nAuto-Submitted: auto-replied\r\n\r\nOOO").blocksBodyDocForward)
        XCTAssertTrue(MIMEParser.headerFlags(source: "From: a@b.com\r\nPrecedence: junk\r\n\r\nx").blocksBodyDocForward)
        XCTAssertTrue(MIMEParser.headerFlags(source: "From: a@b.com\r\nPrecedence: bulk\r\n\r\nx").blocksBodyDocForward)
    }

    func testListHeadersAloneDoNotBlock() {
        // A crew Google Group adds all three of these to genuine call sheets.
        let group = "From: ad@prod.com\r\nList-Id: <crew.prod.com>\r\nList-Unsubscribe: <mailto:x@prod.com>\r\nPrecedence: list\r\n\r\nCall sheet"
        let flags = MIMEParser.headerFlags(source: group)
        XCTAssertTrue(flags.hasListHeaders)
        XCTAssertFalse(flags.blocksBodyDocForward)
    }

    func testBodyLinesAreNotHeaders() {
        let msg = "From: a@b.com\r\nAuto-Submitted: no\r\n\r\nPrecedence: bulk\r\nAuto-Submitted: auto-generated"
        XCTAssertEqual(MIMEParser.headerFlags(source: msg), .none)
    }
}

final class AttachmentAndAddressTests: XCTestCase {
    func testFilenameSanitization() throws {
        for bad in ["..", ".", "...", "", "\0\n\r", "///"] {
            XCTAssertNil(SiloForwarder.sanitizeAttachmentFilename(bad), bad)
        }
        let traversal = try XCTUnwrap(SiloForwarder.sanitizeAttachmentFilename("../../etc/passwd"))
        XCTAssertFalse(traversal.contains("/"))
        XCTAssertFalse(traversal.hasPrefix("."))
        XCTAssertEqual(SiloForwarder.sanitizeAttachmentFilename(".hidden.pdf"), "hidden.pdf")
        XCTAssertEqual(SiloForwarder.sanitizeAttachmentFilename("invoice\u{202E}fdp.exe"), "invoicefdp.exe")
        XCTAssertEqual(SiloForwarder.sanitizeAttachmentFilename("call\u{200B}sheet\u{2066}.pdf"), "callsheet.pdf")
        let long = try XCTUnwrap(SiloForwarder.sanitizeAttachmentFilename(String(repeating: "a", count: 300) + ".pdf"))
        XCTAssertLessThanOrEqual(long.utf8.count, 200)
        XCTAssertTrue(long.hasSuffix(".pdf"))
    }

    func testSiloAddressValidation() {
        XCTAssertTrue(SiloForwarder.isValidSiloAddress("crew.123@mail.silo.day"))
        for bad in ["REPLACE_WITH_YOUR_Silo_INBOUND_ADDRESS", "attacker@evil.com", "crew@mail.silo.day.evil.com", ""] {
            XCTAssertFalse(SiloForwarder.isValidSiloAddress(bad), bad)
        }
    }
}

final class ForwardBudgetTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testPerRunCap() {
        var b = ForwardBudget(perRun: 2, perHour: 100, recentSends: [], now: t0)
        b.recordSend(now: t0)
        XCTAssertTrue(b.canSend(now: t0))
        b.recordSend(now: t0)
        XCTAssertEqual(b.blockingLimit(now: t0), .perRun(2))
    }

    func testHourlyCapCarriesAcrossRunsAndExpires() {
        let history = (0..<3).map { t0.addingTimeInterval(Double($0) * 60) }
        let next = ForwardBudget(perRun: 10, perHour: 3, recentSends: history, now: t0.addingTimeInterval(300))
        XCTAssertEqual(next.blockingLimit(now: t0.addingTimeInterval(300)), .perHour(3))
        // The first send ages out of the 60-minute window.
        XCTAssertTrue(next.canSend(now: t0.addingTimeInterval(3601)))
    }

    func testZeroDisablesForwarding() {
        XCTAssertFalse(ForwardBudget(perRun: 0, perHour: 30, recentSends: [], now: t0).canSend(now: t0))
        XCTAssertFalse(ForwardBudget(perRun: 10, perHour: 0, recentSends: [], now: t0).canSend(now: t0))
    }

    func testPersistenceRoundTrip() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ForwardBudgetTests-\(UUID())"))
        var b = ForwardBudget(perRun: 10, perHour: 30, recentSends: [], now: t0)
        b.recordSend(now: t0)
        b.saveRecentSends(to: defaults)
        XCTAssertEqual(ForwardBudget.loadRecentSends(from: defaults), [t0])
    }
}

final class RulesDecodingTests: XCTestCase {
    func testTemplateAndLegacyForwardConfigDecode() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Postmark/Resources/PostmarkRules.json.template")
        let data = try Data(contentsOf: url)
        let rules = try JSONDecoder().decode(PostmarkRules.self, from: data)
        XCTAssertEqual(rules.attachment.forward.maxForwardsPerRunOrDefault, 10)
        XCTAssertEqual(rules.attachment.forward.maxForwardsPerHourOrDefault, 30)

        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var att = try XCTUnwrap(obj["attachment"] as? [String: Any])
        var fwd = try XCTUnwrap(att["forward"] as? [String: Any])
        fwd.removeValue(forKey: "maxForwardsPerRun")
        fwd.removeValue(forKey: "maxForwardsPerHour")
        att["forward"] = fwd
        obj["attachment"] = att
        let legacy = try JSONDecoder().decode(PostmarkRules.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(legacy.attachment.forward.maxForwardsPerRunOrDefault, 10)

        fwd["maxForwardsPerRun"] = 0
        att["forward"] = fwd
        obj["attachment"] = att
        let disabled = try JSONDecoder().decode(PostmarkRules.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(disabled.attachment.forward.maxForwardsPerRunOrDefault, 0)
    }
}
