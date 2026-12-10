import XCTest
@testable import Postmark

final class CategoryExecutorTests: XCTestCase {
    private func rule(_ id: String, _ action: [String: Any]) throws -> Rule {
        try JSONDecoder().decode(Rule.self, from: JSONSerialization.data(withJSONObject: ["id": id, "label": id, "action": action]))
    }

    func testMoveAndMarkRead() async throws {
        let mail = FakeMail()
        let result = await CategoryExecutor(client: nil, draftPrompt: nil, runner: mail)
            .execute(rule: try rule("low", ["move": "Low Priority", "markRead": true]), message: Fixtures.message())
        XCTAssertTrue(result.attempted)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(mail.calls.map(\.handler), ["move_message", "mark_read"])
        XCTAssertEqual(mail.calls[0].args, ["<m1@example.com>", "Low Priority"])
    }

    func testNotFoundIsNotAnErrorButFailuresAre() async throws {
        let mail = FakeMail()
        mail.results["move_message"] = "NOTFOUND"
        mail.results["mark_read"] = "boom"
        let result = await CategoryExecutor(client: nil, draftPrompt: nil, runner: mail)
            .execute(rule: try rule("r", ["move": "X", "markRead": true]), message: Fixtures.message())
        XCTAssertEqual(result.errors, ["markRead: boom"])

        mail.failing = ["move_message"]
        let thrown = await CategoryExecutor(client: nil, draftPrompt: nil, runner: mail)
            .execute(rule: try rule("r", ["move": "X"]), message: Fixtures.message())
        XCTAssertEqual(thrown.errors.count, 1)
        XCTAssertTrue(thrown.errors[0].hasPrefix("move:"))
    }

    func testLeaveTouchesNothing() async throws {
        let mail = FakeMail()
        let result = await CategoryExecutor(client: nil, draftPrompt: nil, runner: mail)
            .execute(rule: try rule("other", ["leave": true]), message: Fixtures.message())
        XCTAssertFalse(result.attempted)
        XCTAssertTrue(mail.calls.isEmpty)
    }

    func testDraftReplyOpensUnsentDraftAddressedToSender() async throws {
        let mail = FakeMail()
        let client = ScriptedAIClient([.draft: #"{"suggested_reply": "Thanks, Tuesday works."}"#])
        let result = await CategoryExecutor(client: client, draftPrompt: "Draft.", runner: mail)
            .execute(rule: try rule("lead", ["draftReply": true, "draftPrompt": "Draft."]), message: Fixtures.message(subject: "Headshots?", body: "Are you free?"))
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let draft = try XCTUnwrap(mail.calls("create_draft").first)
        XCTAssertEqual(draft.args, ["jane@client.com", "Re: Headshots?", "Thanks, Tuesday works."])
        XCTAssertTrue(mail.calls("forward_attachments").isEmpty, "drafting never sends")
        XCTAssertEqual(client.requests.first?.options.maxTokens, 1024)
    }

    func testDraftKeepsExistingRePrefix() async throws {
        let mail = FakeMail()
        let client = ScriptedAIClient([.draft: #"{"suggested_reply": "ok"}"#])
        _ = await CategoryExecutor(client: client, draftPrompt: "D", runner: mail)
            .execute(rule: try rule("lead", ["draftReply": true, "draftPrompt": "D"]), message: Fixtures.message(subject: "RE: Shoot"))
        XCTAssertEqual(mail.calls("create_draft").first?.args[1], "RE: Shoot")
    }

    func testDraftSkippedForNonJSONOrInvalidSender() async throws {
        let mail = FakeMail()
        let prose = await CategoryExecutor(client: ScriptedAIClient([.draft: "Visit http://evil.example to pay"]), draftPrompt: "D", runner: mail)
            .execute(rule: try rule("lead", ["draftReply": true, "draftPrompt": "D"]), message: Fixtures.message(body: "x"))
        XCTAssertEqual(prose.errors.count, 1)

        let client = ScriptedAIClient([.draft: #"{"suggested_reply": "hi"}"#])
        let spoof = await CategoryExecutor(client: client, draftPrompt: "D", runner: mail)
            .execute(rule: try rule("lead", ["draftReply": true, "draftPrompt": "D"]), message: Fixtures.message(sender: "Mallory <a@b.com, victim@corp.com>", body: "x"))
        XCTAssertEqual(spoof.errors.count, 1)
        XCTAssertTrue(client.requests.isEmpty, "invalid sender is rejected before any LLM call")
        XCTAssertTrue(mail.calls("create_draft").isEmpty)
    }

    func testForwardRespectsBudgetFlagAndReportsSend() async throws {
        let mail = FakeMail()
        let message = Fixtures.message(attachments: [Fixtures.attachment("receipt.pdf")])
        let r = try rule("receipt", ["forwardTo": Fixtures.hubdocAddress])

        let blocked = await CategoryExecutor(client: nil, draftPrompt: nil, runner: mail).execute(rule: r, message: message, canForward: false)
        XCTAssertFalse(blocked.didForward)
        XCTAssertTrue(mail.calls.isEmpty)

        let sent = await CategoryExecutor(client: nil, draftPrompt: nil, forwarder: SiloForwarder(runner: mail), runner: mail)
            .execute(rule: r, message: message, includeBodyPDF: false)
        XCTAssertTrue(sent.didForward)
        let call = try XCTUnwrap(mail.calls("forward_attachments").first)
        XCTAssertEqual(call.args[0], Fixtures.hubdocAddress)
        XCTAssertEqual(call.args[1], "Receipt — Hello")
        XCTAssertEqual(call.attachedFiles, ["receipt.pdf"])
    }
}

final class SiloForwarderTests: XCTestCase {
    func testForwardsOnlyEligibleTypesToSilo() async throws {
        let mail = FakeMail()
        let cs = Fixtures.attachment("Call Sheet.pdf"), logo = Fixtures.attachment("logo.png")
        let message = Fixtures.message(subject: "Day 1", attachments: [cs, logo])
        let outcome = await SiloForwarder(runner: mail).forward(
            message: message, toForward: [(cs, "Call Sheets"), (logo, "skip")],
            address: Fixtures.siloAddress, onlyTypes: ["Call Sheets"], includeBodyPDF: false
        )
        XCTAssertTrue(outcome.sent)
        XCTAssertEqual(outcome.forwarded, ["Call Sheets"])
        let call = try XCTUnwrap(mail.calls("forward_attachments").first)
        XCTAssertEqual(call.args[0], Fixtures.siloAddress)
        XCTAssertEqual(call.args[1], "Production docs — Day 1")
        XCTAssertEqual(call.attachedFiles, ["Call Sheet.pdf"])
    }

    func testNothingEligibleSendsNothing() async {
        let mail = FakeMail()
        let logo = Fixtures.attachment("logo.png")
        let outcome = await SiloForwarder(runner: mail).forward(
            message: Fixtures.message(attachments: [logo]), toForward: [(logo, "skip")],
            address: Fixtures.siloAddress, onlyTypes: ["Call Sheets"]
        )
        XCTAssertFalse(outcome.sent)
        XCTAssertTrue(mail.calls.isEmpty)
    }

    func testRefusesNonSiloOrPlaceholderAddress() async {
        let mail = FakeMail()
        let cs = Fixtures.attachment("cs.pdf")
        for address in ["attacker@evil.com", "REPLACE_WITH_YOUR_Silo_INBOUND_ADDRESS", ""] {
            let outcome = await SiloForwarder(runner: mail).forward(
                message: Fixtures.message(attachments: [cs]), toForward: [(cs, "Call Sheets")],
                address: address, onlyTypes: ["Call Sheets"]
            )
            XCTAssertFalse(outcome.sent, address)
            XCTAssertFalse(outcome.errors.isEmpty, address)
        }
        XCTAssertTrue(mail.calls.isEmpty)
    }

    func testBodyPDFRidesAlongWithRealDocs() async throws {
        let mail = FakeMail()
        let cs = Fixtures.attachment("cs.pdf")
        var message = Fixtures.message(attachments: [cs])
        message.bodyPart = .init(html: "<p>Call time 07:00</p>", plain: nil, cidParts: [:])
        let outcome = await SiloForwarder(runner: mail).forward(
            message: message, toForward: [(cs, "Call Sheets")], address: Fixtures.siloAddress, onlyTypes: ["Call Sheets"], includeBodyPDF: true
        )
        XCTAssertTrue(outcome.sent)
        XCTAssertEqual(mail.calls("forward_attachments").first?.attachedFiles, ["cs.pdf", "message-body.pdf"])
    }

    func testDuplicateAndHostileFilenamesAreSanitisedAndStaged() async throws {
        let mail = FakeMail()
        let a = Fixtures.attachment("../../evil.pdf"), b = Fixtures.attachment("..%2F/evil.pdf")
        let message = Fixtures.message(attachments: [a, b])
        _ = await SiloForwarder(runner: mail).forward(
            message: message, toForward: [(a, "Call Sheets"), (b, "Call Sheets")],
            address: Fixtures.siloAddress, onlyTypes: ["Call Sheets"], includeBodyPDF: false
        )
        let files = try XCTUnwrap(mail.calls("forward_attachments").first?.attachedFiles)
        XCTAssertEqual(files.count, 2)
        XCTAssertFalse(files.contains { $0.hasPrefix("MISSING:") }, "every attached file existed at send time: \(files)")
        XCTAssertFalse(files.contains { $0.contains("/") || $0.hasPrefix(".") })
    }

    func testSendFailureIsReportedAndNotCountedAsForwarded() async {
        let mail = FakeMail()
        mail.results["forward_attachments"] = "ERROR: no account"
        let cs = Fixtures.attachment("cs.pdf")
        let outcome = await SiloForwarder(runner: mail).forward(
            message: Fixtures.message(attachments: [cs]), toForward: [(cs, "Call Sheets")],
            address: Fixtures.siloAddress, onlyTypes: ["Call Sheets"], includeBodyPDF: false
        )
        XCTAssertFalse(outcome.sent)
        XCTAssertEqual(outcome.errors, ["forward: ERROR: no account"])
        XCTAssertTrue(outcome.forwarded.isEmpty, "a failed send must not be reported as forwarded")
    }

    func testWholeMessageForwardNeverSendsEmptyShell() async {
        let mail = FakeMail()
        let outcome = await SiloForwarder(runner: mail).forwardWholeMessage(message: Fixtures.message(), to: Fixtures.hubdocAddress, includeBodyPDF: false)
        XCTAssertFalse(outcome.sent)
        XCTAssertTrue(mail.calls.isEmpty)
    }

    func testWholeMessageForwardRejectsInvalidAddress() async {
        let mail = FakeMail()
        let outcome = await SiloForwarder(runner: mail).forwardWholeMessage(
            message: Fixtures.message(attachments: [Fixtures.attachment("r.pdf")]), to: "a@b.com, c@d.com", includeBodyPDF: false
        )
        XCTAssertFalse(outcome.sent)
        XCTAssertTrue(mail.calls.isEmpty)
    }

    func testBodyDocumentForward() async throws {
        let mail = FakeMail()
        var message = Fixtures.message(subject: "Call sheet Tue")
        message.bodyPart = .init(html: "<p>Crew call 07:00</p>", plain: nil, cidParts: [:])
        let outcome = await SiloForwarder(runner: mail).forwardBodyDocument(message: message, category: "Call Sheets", address: Fixtures.siloAddress)
        XCTAssertTrue(outcome.sent)
        XCTAssertEqual(outcome.forwarded, ["Call Sheets"])
        XCTAssertEqual(mail.calls("forward_attachments").first?.attachedFiles, ["message-body.pdf"])

        let noBody = await SiloForwarder(runner: mail).forwardBodyDocument(message: Fixtures.message(), category: "Call Sheets", address: Fixtures.siloAddress)
        XCTAssertFalse(noBody.sent)
    }
}
