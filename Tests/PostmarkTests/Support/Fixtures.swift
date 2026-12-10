import Foundation
import XCTest
@testable import Postmark

enum Fixtures {
    static let siloAddress = "crew@mail.silo.day"
    static let hubdocAddress = "receipts@hubdoc.example.com"

    /// Rules shaped like the shipped template: lead drafts, receipt forwards to
    /// Hubdoc, low-priority files away, other stays put. `mutate` edits the raw
    /// JSON before decoding, so fixtures go through the real Codable path.
    static func rulesJSON(_ mutate: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
        var json: [String: Any] = [
            "version": 1,
            "dryRun": false,
            "polling": ["intervalMinutes": 5, "daysWindow": 7, "enabled": true],
            "provider": ["type": "openrouter", "model": "test-model"],
            "classifier": ["prompt": "Categorize as lead, receipt, low-priority or other. Reply with only the category word."],
            "rules": [
                ["id": "lead", "label": "Lead", "action": [
                    "markRead": true, "draftReply": true,
                    "draftPrompt": "Draft a reply. Output JSON {\"suggested_reply\": \"...\"}",
                ]],
                ["id": "receipt", "label": "Receipt", "action": [
                    "move": "Receipts", "markRead": true, "forwardTo": hubdocAddress,
                ]],
                ["id": "low-priority", "label": "Low Priority", "action": ["move": "Low Priority", "markRead": true]],
                ["id": "other", "label": "Other", "action": ["leave": true]],
            ],
            "fallback": ["action": ["leave": true]],
            "attachment": [
                "prompt": "Classify each attachment. Reply with ONLY a JSON array.",
                "forward": [
                    "to": siloAddress,
                    "onlyTypes": ["Call Sheets", "Movement Orders", "Risk Assessments"],
                    "includeBodyPDF": false,
                ],
                "bodyDocs": [
                    "mode": "live",
                    "keywords": ["call sheet", "call time", "crew call", "unit base"],
                    "minKeywordHits": 2,
                ],
            ],
        ]
        mutate(&json)
        return json
    }

    static func rules(_ mutate: (inout [String: Any]) -> Void = { _ in }) throws -> PostmarkRules {
        try JSONDecoder().decode(PostmarkRules.self, from: JSONSerialization.data(withJSONObject: rulesJSON(mutate)))
    }

    static func setForward(_ json: inout [String: Any], _ key: String, _ value: Any) {
        var att = json["attachment"] as! [String: Any]
        var fwd = att["forward"] as! [String: Any]
        fwd[key] = value
        att["forward"] = fwd
        json["attachment"] = att
    }

    static func setBodyDocs(_ json: inout [String: Any], _ key: String, _ value: Any) {
        var att = json["attachment"] as! [String: Any]
        var docs = att["bodyDocs"] as! [String: Any]
        docs[key] = value
        att["bodyDocs"] = docs
        json["attachment"] = att
    }

    static func message(
        id: String = "<m1@example.com>",
        sender: String = "Jane Client <jane@client.com>",
        subject: String = "Hello",
        body: String = "",
        attachments: [MailAttachment] = []
    ) -> MailMessage {
        let parsed = MailPoller.parseSender(sender)
        var m = MailMessage(
            id: id, sender: sender, fromName: parsed.name, fromEmail: parsed.email,
            subject: subject, date: Date(timeIntervalSince1970: 1_800_000_000),
            isUnread: true, mailbox: "INBOX", attachments: attachments
        )
        m.body = body
        return m
    }

    static func attachment(_ name: String, bytes: String = "%PDF-1.4 fake") -> MailAttachment {
        MailAttachment(name: name, size: bytes.utf8.count, data: Data(bytes.utf8))
    }
}

/// Builds raw RFC822 sources.
enum MIME {
    struct Attachment {
        var filename: String
        var contentType: String = "application/pdf"
        var bytes: Data = Data("%PDF-1.4 fake".utf8)
    }

    static func message(
        from: String = "Jane Client <jane@client.com>",
        subject: String = "Hello",
        extraHeaders: [String] = [],
        plain: String? = "Hello there",
        html: String? = nil,
        attachments: [Attachment] = []
    ) -> String {
        var headers = ["From: \(from)", "Subject: \(subject)", "MIME-Version: 1.0"] + extraHeaders
        var bodyParts: [String] = []
        if let plain {
            bodyParts.append("Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 7bit\r\n\r\n\(plain)")
        }
        if let html {
            bodyParts.append("Content-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n\(html)")
        }
        for a in attachments {
            bodyParts.append(
                "Content-Type: \(a.contentType); name=\"\(a.filename)\"\r\n" +
                "Content-Disposition: attachment; filename=\"\(a.filename)\"\r\n" +
                "Content-Transfer-Encoding: base64\r\n\r\n" +
                a.bytes.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
            )
        }
        let boundary = "BOUNDARY-\(UUID().uuidString.prefix(8))"
        headers.append("Content-Type: multipart/mixed; boundary=\"\(boundary)\"")
        let body = bodyParts.map { "--\(boundary)\r\n\($0)\r\n" }.joined() + "--\(boundary)--\r\n"
        return headers.joined(separator: "\r\n") + "\r\n\r\nThis is a multi-part message.\r\n" + body
    }
}

/// A TriageCoordinator wired to a fake Mail, a scripted model and temp-file
/// stores. Nothing touches the real Mail, Keychain, network or ~/Library.
@MainActor
final class TriageHarness {
    let temp = TempDir()
    let mail = FakeMail()
    let notifier = FakeNotifier()
    let keyStore = InMemoryKeyStore(labels: [KeychainService.siloInboundLabel: Fixtures.siloAddress])
    let analysis: AnalysisStore
    let rulesStore: RulesStore
    let history: UserDefaults
    var client: AIClient
    var clientError: Error?
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var runs: [TriageRun] = []
    private(set) var fatalErrors: [String] = []

    init(rules: PostmarkRules, client: AIClient) throws {
        self.client = client
        analysis = AnalysisStore(dbURL: temp.file("analysis.sqlite"), legacyCooldownURL: temp.file("cooldown.json"))
        rulesStore = RulesStore(fileURL: temp.file("PostmarkRules.json"), templateURL: nil, analysis: analysis, keyStore: keyStore)
        try rulesStore.save(rules: rules)
        history = UserDefaults(suiteName: "PostmarkTests-\(UUID().uuidString)")!
    }

    func makeCoordinator() -> TriageCoordinator {
        let coordinator = TriageCoordinator(dependencies: .init(
            rulesStore: rulesStore,
            mail: mail,
            makeClient: { [unowned self] _ in
                if let clientError { throw clientError }
                return client
            },
            notifier: notifier,
            forwardHistory: history,
            now: { [unowned self] in now }
        ))
        coordinator.onRun = { [unowned self] in runs.append($0) }
        coordinator.onFatalError = { [unowned self] in fatalErrors.append($0) }
        return coordinator
    }

    @discardableResult
    func run(scheduled: Bool = false) async -> TriageRun? {
        let before = runs.count
        await makeCoordinator().run(scheduled: scheduled)
        return runs.count > before ? runs.last : nil
    }

    func requireRun(scheduled: Bool = false, file: StaticString = #filePath, line: UInt = #line) async throws -> TriageRun {
        let result = await run(scheduled: scheduled)
        return try XCTUnwrap(result, "run produced no summary", file: file, line: line)
    }

    /// Adds a message to the fake inbox along with its MIME source.
    func deliver(id: String, sender: String = "Jane Client <jane@client.com>", subject: String, body: String = "", source: String? = nil) {
        let record = FakeMail.record(id: id, sender: sender, subject: subject)
        mail.inbox += record + FakeMail.rs
        mail.bodies[id] = body
        mail.sources[id] = source ?? MIME.message(from: sender, subject: subject, plain: body.isEmpty ? "x" : body)
    }
}
