import XCTest
@testable import Postmark

final class MIMEParserTests: XCTestCase {
    func testExtractsBase64AttachmentsWithDecodedBytes() throws {
        let pdf = Data("%PDF-1.7 call sheet bytes".utf8)
        let source = MIME.message(attachments: [
            .init(filename: "Call Sheet Day 1.pdf", bytes: pdf),
            .init(filename: "map.png", contentType: "image/png", bytes: Data([0x89, 0x50, 0x4E, 0x47])),
        ])
        let atts = MIMEParser.parse(source: source)
        XCTAssertEqual(atts.map(\.name), ["Call Sheet Day 1.pdf", "map.png"])
        XCTAssertEqual(atts.first?.data, pdf)
        XCTAssertEqual(atts.first?.size, pdf.count, "size is the decoded length")
    }

    func testPlainAndHTMLBodiesAreExtracted() {
        let source = MIME.message(plain: "Plain text body", html: "<p>Caf=C3=A9 =\r\nsoft</p>")
        let body = MIMEParser.body(source: source)
        XCTAssertEqual(body.plain?.trimmingCharacters(in: .whitespacesAndNewlines), "Plain text body")
        XCTAssertEqual(body.html?.trimmingCharacters(in: .whitespacesAndNewlines), "<p>Café soft</p>", "quoted-printable decoded, soft break joined")
        XCTAssertFalse(body.isEmpty)
        XCTAssertTrue(MIMEParser.parse(source: source).isEmpty, "body parts are not attachments")
    }

    func testSinglePartMessageWithoutMultipart() {
        let source = "From: a@b.com\r\nSubject: hi\r\nContent-Type: text/plain\r\n\r\nJust text"
        XCTAssertEqual(MIMEParser.body(source: source).plain?.trimmingCharacters(in: .whitespacesAndNewlines), "Just text")
        XCTAssertTrue(MIMEParser.parse(source: source).isEmpty)
    }

    func testNestedMultipartRelatedCollectsCIDParts() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D])
        let source = """
        From: a@b.com\r
        Content-Type: multipart/mixed; boundary=outer\r
        \r
        --outer\r
        Content-Type: multipart/related; boundary="inner"\r
        \r
        --inner\r
        Content-Type: text/html\r
        \r
        <img src="cid:logo@x">\r
        --inner\r
        Content-Type: image/png\r
        Content-ID: <logo@x>\r
        Content-Transfer-Encoding: base64\r
        \r
        \(png.base64EncodedString())\r
        --inner--\r
        --outer\r
        Content-Type: application/pdf; name="Movement Order.pdf"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(Data("%PDF".utf8).base64EncodedString())\r
        --outer--\r
        """
        let body = MIMEParser.body(source: source)
        XCTAssertTrue(body.html?.contains("cid:logo@x") ?? false)
        XCTAssertEqual(body.cidParts["logo@x"]?.data, png, "angle brackets stripped from Content-ID")
        XCTAssertEqual(body.cidParts["logo@x"]?.mime, "image/png")
        XCTAssertEqual(MIMEParser.parse(source: source).map(\.name), ["Movement Order.pdf"], "Content-Type name is a filename fallback")
    }

    func testFoldedHeadersAndCaseInsensitiveNames() {
        let source = "From: a@b.com\r\nCONTENT-TYPE: multipart/mixed;\r\n boundary=\"b1\"\r\n\r\n--b1\r\ncontent-type: application/pdf\r\ncontent-disposition: attachment;\r\n\tfilename=\"folded.pdf\"\r\n\r\nraw\r\n--b1--\r\n"
        XCTAssertEqual(MIMEParser.parse(source: source).map(\.name), ["folded.pdf"])
    }

    func testPreambleAndEpilogueIgnored() {
        let source = "Content-Type: multipart/mixed; boundary=b\r\n\r\npreamble --b-- not a boundary\r\n--b\r\nContent-Type: text/plain\r\n\r\nreal\r\n--b--\r\nepilogue text\r\n"
        XCTAssertEqual(MIMEParser.body(source: source).plain?.trimmingCharacters(in: .whitespacesAndNewlines), "real")
    }

    func testEmptySourceYieldsNothing() {
        XCTAssertTrue(MIMEParser.parse(source: "").isEmpty)
        XCTAssertTrue(MIMEParser.body(source: "").isEmpty)
        XCTAssertEqual(MIMEParser.headerFlags(source: ""), .none)
    }

    // MARK: - Filenames (RFC 2047 encoded-words, RFC 2231 parameters)

    private func attachmentNames(disposition: String, contentType: String = "application/pdf") -> [String] {
        let source = "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: \(contentType)\r\nContent-Disposition: \(disposition)\r\n\r\nx\r\n--b--\r\n"
        return MIMEParser.parse(source: source).map(\.name)
    }

    func testEncodedWordFilenames() {
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?utf-8?B?Q2FsbCBTaGVldC5wZGY=?=""#), ["Call Sheet.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?UTF-8?Q?Fiche_d=C3=A9part.pdf?=""#), ["Fiche départ.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?iso-8859-1?Q?R=E9sum=E9.pdf?=""#), ["Résumé.pdf"])
        // Outlook splits long names into adjacent words; the space between them is dropped.
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?utf-8?B?Q2FsbCBT?= =?utf-8?B?aGVldC5wZGY=?=""#), ["Call Sheet.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="Day 1 =?utf-8?Q?=E2=80=94?= Call.pdf""#), ["Day 1 — Call.pdf"])
    }

    func testEncodedWordInContentTypeName() {
        let names = attachmentNames(disposition: "attachment", contentType: #"application/pdf; name="=?utf-8?B?TW92ZW1lbnQgT3JkZXIucGRm?=""#)
        XCTAssertEqual(names, ["Movement Order.pdf"])
    }

    func testMalformedEncodedWordsAreLeftAlone() {
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?x-unknown?B?Zm9v?=.pdf""#), ["=?x-unknown?B?Zm9v?=.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="a =? b.pdf""#), ["a =? b.pdf"])
        // Invalid payloads are kept verbatim, never deleted or half-decoded.
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="x=?utf-8?B?@@@?=.pdf""#), ["x=?utf-8?B?@@@?=.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?utf-8?B?Q2Fs#bA==?=.pdf""#), ["=?utf-8?B?Q2Fs#bA==?=.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?utf-8?Q?bad=ZZname?=.pdf""#), ["=?utf-8?Q?bad=ZZname?=.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?utf-8?Q?trail=?=.pdf""#), ["=?utf-8?Q?trail=?=.pdf"])
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?utf-8?B?/w==?=.pdf""#), ["=?utf-8?B?/w==?=.pdf"], "bytes invalid in the charset")
        // Unpadded base64 is common and still accepted.
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename="=?utf-8?B?Q2FsbA?=.pdf""#), ["Call.pdf"])
    }

    func testRFC2231Filenames() {
        XCTAssertEqual(attachmentNames(disposition: "attachment; filename*=utf-8''Call%20Sheet%20%E2%80%94%20Day%201.pdf"), ["Call Sheet — Day 1.pdf"])
        XCTAssertEqual(attachmentNames(disposition: "attachment; filename*=iso-8859-1'fr'R%E9sum%E9.pdf"), ["Résumé.pdf"])
        // Encoded continuations: the charset is declared once, on segment 0.
        XCTAssertEqual(attachmentNames(disposition: "attachment;\r\n filename*0*=utf-8''Fiche%20d%C3;\r\n filename*1*=%A9part.pdf"), ["Fiche départ.pdf"])
        // Plain continuations, given out of order.
        XCTAssertEqual(attachmentNames(disposition: #"attachment; filename*1="Sheet.pdf"; filename*0="Call ""#), ["Call Sheet.pdf"])
        // The extended form wins over a plain fallback.
        XCTAssertEqual(attachmentNames(disposition: "attachment; filename=\"fallback.pdf\"; filename*=utf-8''real%20name.pdf"), ["real name.pdf"])
    }

    // MARK: - Charsets

    func testDeclaredCharsetAppliesToTransferEncodedText() {
        // "Café €" in windows-1252 is 43 61 66 E9 20 80.
        let qp = "Content-Type: text/plain; charset=windows-1252\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nCaf=E9 =80"
        XCTAssertEqual(MIMEParser.body(source: qp).plain, "Café €")

        let latin1 = Data([0x53, 0x63, 0x68, 0xF6, 0x6E]).base64EncodedString() // "Schön"
        let b64 = "Content-Type: text/plain; charset=\"ISO-8859-1\"\r\nContent-Transfer-Encoding: base64\r\n\r\n\(latin1)"
        XCTAssertEqual(MIMEParser.body(source: b64).plain, "Schön")

        let sjis = "Content-Type: text/html; charset=shift_jis\r\nContent-Transfer-Encoding: base64\r\n\r\n\(Data([0x93, 0xFA, 0x96, 0x7B]).base64EncodedString())"
        XCTAssertEqual(MIMEParser.body(source: sjis).html, "日本")
    }

    func testEightBitTextIsNotDecodedTwice() {
        // Mail hands us the source as already-decoded text, so an 8bit part's
        // declared charset must not be applied again.
        let source = "Content-Type: text/plain; charset=iso-8859-1\r\nContent-Transfer-Encoding: 8bit\r\n\r\nSchön — ok"
        XCTAssertEqual(MIMEParser.body(source: source).plain, "Schön — ok")
    }

    func testUnknownOrWrongCharsetFallsBack() {
        let unknown = "Content-Type: text/plain; charset=x-made-up\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nCaf=C3=A9"
        XCTAssertEqual(MIMEParser.body(source: unknown).plain, "Café", "unknown charset falls back to UTF-8")
        let undeclared = "Content-Type: text/plain\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nPrice =80 5"
        XCTAssertEqual(MIMEParser.body(source: undeclared).plain, "Price € 5", "undeclared legacy bytes decode as Windows-1252")
    }

    // MARK: - Attached text files

    func testNamedTextAttachmentIsNotTheBody() {
        let source = "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain; name=\"notes.txt\"\r\nContent-Disposition: attachment; filename=\"notes.txt\"\r\n\r\nATTACHMENT TEXT\r\n--b\r\nContent-Type: text/plain\r\n\r\nREAL BODY\r\n--b--\r\n"
        XCTAssertEqual(MIMEParser.body(source: source).plain?.trimmingCharacters(in: .whitespacesAndNewlines), "REAL BODY")
        XCTAssertEqual(MIMEParser.parse(source: source).map(\.name), ["notes.txt"], "still forwarded as an attachment")
    }

    func testAttachmentDispositionWithoutFilenameIsNotTheBody() {
        let source = "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/html\r\nContent-Disposition: attachment\r\n\r\n<p>file</p>\r\n--b\r\nContent-Type: text/html\r\n\r\n<p>body</p>\r\n--b--\r\n"
        XCTAssertEqual(MIMEParser.body(source: source).html?.trimmingCharacters(in: .whitespacesAndNewlines), "<p>body</p>")
    }

    func testInlineTextWithFilenameStaysTheBody() {
        let source = "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\nContent-Disposition: inline; filename=\"message.txt\"\r\n\r\nInline body\r\n--b--\r\n"
        XCTAssertEqual(MIMEParser.body(source: source).plain?.trimmingCharacters(in: .whitespacesAndNewlines), "Inline body")
    }
}

final class MailPollerParseTests: XCTestCase {
    func testParsesInboxRecords() {
        let raw = FakeMail.inbox(
            FakeMail.record(id: "<a@x>", sender: "Jane <jane@x.com>", subject: "One", date: Date(timeIntervalSince1970: 1_700_000_000), attachments: "a.pdf=120;b.png=7"),
            FakeMail.record(id: "<b@x>", sender: "bob@x.com (Bob)", subject: "Two")
        )
        let msgs = MailPoller(runner: FakeMail()).parse(raw)
        XCTAssertEqual(msgs.map(\.id), ["<a@x>", "<b@x>"])
        XCTAssertEqual(msgs[0].fromEmail, "jane@x.com")
        XCTAssertEqual(msgs[0].date, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(msgs[0].attachments.map(\.name), ["a.pdf", "b.png"])
        XCTAssertEqual(msgs[0].attachments.map(\.size), [120, 7])
        XCTAssertEqual(msgs[1].fromName, "Bob")
    }

    func testSkipsMalformedRecordsAndAttachmentEntries() {
        let fs = FakeMail.fs
        let raw = "too\(fs)few" + FakeMail.rs + FakeMail.record(id: "<ok@x>", sender: "a@b.com", subject: "s", attachments: "good.pdf=1;bad;=3;x.pdf=notanumber")
        let msgs = MailPoller(runner: FakeMail()).parse(raw)
        XCTAssertEqual(msgs.map(\.id), ["<ok@x>"])
        XCTAssertEqual(msgs[0].attachments.map(\.name), ["good.pdf"])
    }

    func testFiveFieldRecordDoesNotCrash() {
        let fs = FakeMail.fs
        let msgs = MailPoller(runner: FakeMail()).parse(["<id@x>", "a@b.com", "subj", "1700000000", "INBOX"].joined(separator: fs))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertTrue(msgs[0].attachments.isEmpty)
    }

    func testPollFailsWhenMailNotRunning() async {
        let mail = FakeMail()
        mail.mailRunning = false
        do {
            _ = try await MailPoller(runner: mail).poll(daysWindow: 7)
            XCTFail("expected mailNotRunning")
        } catch {
            XCTAssertTrue(mail.calls.isEmpty, "no AppleScript runs when Mail is down")
        }
    }

    func testPollPassesWindowAndUnreadFlag() async throws {
        let mail = FakeMail()
        mail.inbox = FakeMail.inbox(FakeMail.record(id: "<a@x>", sender: "a@b.com", subject: "s"))
        let msgs = try await MailPoller(runner: mail).poll(daysWindow: 14, unreadOnly: false)
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(mail.calls("list_inbox").first?.args, ["14", "false"])
    }
}

final class BodyDocDetectorTests: XCTestCase {
    func testWholeWordCaseInsensitiveWhitespaceTolerantMatching() {
        let hits = BodyDocDetector.matches(
            subject: "CALL SHEET for Tuesday",
            text: "Crew\n   call 07:00. Unit base at the car park. recall time is not a hit",
            keywords: ["call sheet", "crew call", "unit base", "call time", "Call Sheet"]
        )
        XCTAssertEqual(hits, ["call sheet", "crew call", "unit base"], "dedupes and requires word boundaries")
    }

    func testPlainTextPrefersRenderedBodyThenPlainThenStrippedHTML() {
        var m = Fixtures.message(body: "rendered")
        m.bodyPart = .init(html: "<p>html</p>", plain: "plain", cidParts: [:])
        XCTAssertEqual(BodyDocDetector.plainText(of: m), "rendered")
        m.body = ""
        XCTAssertEqual(BodyDocDetector.plainText(of: m), "plain")
        m.bodyPart = .init(html: "<style>x{}</style><p>Call&nbsp;time</p><br>Unit &amp; base", plain: nil, cidParts: [:])
        XCTAssertEqual(BodyDocDetector.plainText(of: m), "Call time\nUnit & base")
    }
}

final class ModelTests: XCTestCase {
    private func date(_ hh: Int, _ mm: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: hh, minute: mm))!
    }

    func testQuietHoursSameDayAndOvernight() {
        let day = QuietHours(start: "09:00", end: "17:00")
        XCTAssertTrue(day.isActive(at: date(9, 0)))
        XCTAssertFalse(day.isActive(at: date(17, 0)), "end is exclusive")
        let night = QuietHours(start: "22:00", end: "07:00")
        XCTAssertTrue(night.isActive(at: date(23, 30)))
        XCTAssertTrue(night.isActive(at: date(6, 59)))
        XCTAssertFalse(night.isActive(at: date(12, 0)))
    }

    func testQuietHoursDisabledOrMalformed() {
        var qh = QuietHours(start: "00:00", end: "23:59")
        qh.enabled = false
        XCTAssertFalse(qh.isActive(at: date(12, 0)))
        XCTAssertFalse(QuietHours(start: "25:00", end: "07:00").isActive(at: date(1, 0)))
        XCTAssertFalse(QuietHours(start: "nope", end: "07:00").isActive(at: date(1, 0)))
    }

    func testBodyDocsModeParsing() {
        XCTAssertEqual(BodyDocsConfig(mode: "LIVE", keywords: [], minKeywordHits: 1).modeValue, .live)
        XCTAssertEqual(BodyDocsConfig(mode: "shadow", keywords: [], minKeywordHits: 1).modeValue, .shadow)
        XCTAssertEqual(BodyDocsConfig(mode: "typo", keywords: [], minKeywordHits: 1).modeValue, .off)
    }

    func testProviderSpecResolution() {
        XCTAssertEqual(ProviderSpec(type: "bogus", model: "m").provider, .openrouter, "unknown provider falls back")
        XCTAssertEqual(ProviderSpec(type: "openai", model: "m").resolvedBaseURL, "https://api.openai.com/v1")
        XCTAssertEqual(ProviderSpec(type: "anthropic", model: "m").resolvedBaseURL, "https://api.anthropic.com/v1")
    }

    func testRuleDefaults() throws {
        let rules = try Fixtures.rules { $0.removeValue(forKey: "dryRun") }
        XCTAssertFalse(rules.isDryRun)
        XCTAssertFalse(rules.polling.includeReadOrDefault)
        XCTAssertTrue(ForwardConfig(to: "x", onlyTypes: []).includeBodyPDFOrDefault)
    }
}
