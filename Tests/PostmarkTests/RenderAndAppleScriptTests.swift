import PDFKit
import XCTest
@testable import Postmark

/// M1 (offline body-PDF rendering) and M2 (parameterised AppleScript).
final class BodyPDFRendererTests: XCTestCase {
    func testCIDInliningOnlyAllowsRasterImages() {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let html = #"<img src="cid:ok"><img src="cid:svg"><img src="cid:html"><img src="cid:evil">"#
        let out = BodyPDFRenderer.withResolvedCIDReferences(html, cidParts: [
            "ok": (mime: "image/png", data: png),
            "svg": (mime: "image/svg+xml", data: Data("<svg/>".utf8)),
            "html": (mime: "text/html", data: Data("<script>alert(1)</script>".utf8)),
            "evil": (mime: #"image/png" onerror="alert(1)"#, data: png),
        ])
        XCTAssertTrue(out.contains("data:image/png;base64,"))
        XCTAssertFalse(out.contains("svg+xml"))
        XCTAssertFalse(out.contains("text/html"))
        XCTAssertFalse(out.contains("onerror"))
    }

    func testCSPInjectedForEveryDocumentShape() throws {
        func doc(_ html: String) throws -> String {
            try XCTUnwrap(BodyPDFRenderer.htmlDocument(for: .init(html: html, plain: nil, cidParts: [:])))
        }
        XCTAssertTrue(try doc("<html><head><title>x</title></head><body>x</body></html>")
            .contains("<head><meta http-equiv=\"Content-Security-Policy\""))
        XCTAssertTrue(try doc("<html lang=en><body>x</body></html>")
            .hasPrefix("<html lang=en><head><meta http-equiv=\"Content-Security-Policy\""))
        XCTAssertTrue(try doc("<p>fragment</p>")
            .hasPrefix("<html><head><meta http-equiv=\"Content-Security-Policy\""))
        XCTAssertTrue(try doc("<header>not a head</header>").hasPrefix("<html><head>"))
        let plain = try XCTUnwrap(BodyPDFRenderer.htmlDocument(for: .init(html: nil, plain: "<b>x</b>", cidParts: [:])))
        XCTAssertTrue(plain.contains("Content-Security-Policy"))
        XCTAssertTrue(plain.contains("&lt;b&gt;"))
    }

    /// A meta refresh can only be stopped by the navigation delegate (the
    /// content blocker and CSP don't govern navigations), so the rendered PDF
    /// still showing the original page proves the delegate was alive.
    @MainActor
    func testRenderStaysOnOriginalPageAndProducesPDF() async throws {
        let body = MIMEParser.MessageBody(
            html: """
            <html><head><meta http-equiv="refresh" content="0;url=about:blank?away"></head>
            <body><p>ORIGINAL-MARKER</p><img src="http://127.0.0.1:9/pixel.png">
            <iframe src="data:text/html,<p>FRAME</p>"></iframe></body></html>
            """,
            plain: nil,
            cidParts: [:]
        )
        for _ in 1...3 {
            let pdf = try await BodyPDFRenderer.render(body: body)
            XCTAssertTrue(pdf.starts(with: Data("%PDF-".utf8)))
            XCTAssertTrue(PDFDocument(data: pdf)?.string?.contains("ORIGINAL-MARKER") ?? false)
        }
    }
}

final class MailScriptsTests: XCTestCase {
    func testHostileValuesNeverReachScriptSource() {
        let hostile = "\" & (do shell script \"touch /tmp/pwned\") & \""
        let invocations = [
            MailScripts.moveMessage(messageID: hostile, to: hostile),
            MailScripts.createDraft(to: hostile, subject: hostile, body: hostile),
            MailScripts.forwardAttachments(to: hostile, subject: hostile, body: hostile, attachments: [(hostile, "x")]),
            MailScripts.markRead(messageID: hostile),
            MailScripts.messageSource(messageID: hostile),
            MailScripts.messageBody(messageID: hostile),
        ]
        for invocation in invocations {
            XCTAssertFalse(invocation.source.contains("pwned"), invocation.handler)
            XCTAssertFalse(invocation.arguments.isEmpty)
        }
    }

    func testSanitizers() {
        XCTAssertEqual(MailScripts.sanitizeSingleLine("a\u{0}b\nc\u{2028}d\u{1E}e"), "ab c de")
        XCTAssertEqual(MailScripts.sanitizeMultiline("line1\nline2\u{0}\u{7}\tend"), "line1\nline2\tend")
    }

    func testDraftDoesNotStealFocus() {
        XCTAssertFalse(MailScripts.createDraft(to: "a@b.com", subject: "s", body: "b").source.contains("activate"))
    }
}
