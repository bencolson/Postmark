import WebKit
import Foundation

/// Renders a message's original body to a PDF so Silo's inbound webhook (which
/// only ingests attachments) can file the body of inline-HTML call sheets.
///
/// Mail's outgoing-message `content` is plain text only, so there is no way to
/// forward the HTML body as an email body; attaching a WKWebView-rendered PDF
/// preserves the formatting instead. The PDF rides in as a regular attachment
/// (filename `message-body.pdf`) and Silo files/dedups it like any other PDF.
///
/// Reliability policy (this runs between classification and forward on the
/// triage sweep, so it must never stall or crash the run):
/// - `render` runs on the main actor (WKWebView is MainActor-isolated) but
///   yields between polls, so the event loop keeps turning.
/// - A ~20 s ceiling covers load + render; a render that breaks the ceiling is
///   a thrown error the caller treats as non-fatal.
/// - Bodies over ~2 MB (usually multi-MB inlined images) are skipped rather
///   than rendered — the sweep must not block on a giant page.
enum BodyPDFRenderer {

    /// Ceiling on the HTML source handed to WebKit, in bytes.
    static let maxHTMLBytes = 2 * 1024 * 1024
    /// Ceiling on page load + PDF generation combined, in seconds. Covers both
    /// phases so a wedged pagination cannot hang the main actor (the caller
    /// treats any throw as non-fatal).
    static let renderTimeout: TimeInterval = 20

    /// Render viewport in points. Wide enough for call-sheet tables to fit
    /// without horizontal clipping; the captured PDF page is exactly these
    /// bounds, at an ~A4 aspect ratio.
    static let viewportWidth = 1024
    static let viewportHeight = 1448

    enum Error: LocalizedError {
        case emptyBody
        case tooLarge(Int)
        case timeout
        case generation(String)

        var errorDescription: String? {
            switch self {
            case .emptyBody:
                return "message has no body to render"
            case .tooLarge(let bytes):
                return "body too large to render (\(bytes) bytes, cap \(BodyPDFRenderer.maxHTMLBytes))"
            case .timeout:
                return "body render timed out after \(Int(BodyPDFRenderer.renderTimeout))s"
            case .generation(let detail):
                return detail
            }
        }
    }

    /// Render the message body to PDF bytes. Throws `Error` on any failure —
    /// the caller decides how to degrade (forwards the real attachments either
    /// way).
    @MainActor
    static func render(body: MIMEParser.MessageBody) async throws -> Data {
        if body.isEmpty { throw Error.emptyBody }
        guard let document = htmlDocument(for: body) else { throw Error.emptyBody }
        if document.utf8.count > maxHTMLBytes { throw Error.tooLarge(document.utf8.count) }

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()

        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: viewportWidth, height: viewportHeight),
            configuration: configuration
        )
        webView.loadHTMLString(document, baseURL: nil)

        // One budget covers the whole render, load and generation alike, so a
        // wedged pagination cannot run forever on the main actor.
        let deadline = Date().addingTimeInterval(renderTimeout)

        // Poll until the main-frame load settles rather than hooking
        // WKNavigationDelegate: property polling is the documented Swift-facing
        // surface, immune to C++ interop naming drift. Yields between polls so
        // the main actor keeps servicing the WebKit callbacks that advance the
        // load state.
        while webView.isLoading {
            if Date() > deadline {
                throw Error.timeout
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        do {
            // Race `createPDF` against the remaining budget instead of awaiting
            // it unchecked: the completion handler either delivers the PDF or
            // the deadline fires first, and exactly one resume path wins.
            let pdfData = try await withCheckedThrowingContinuation { continuation in
                var finished = false
                let lock = NSLock()
                let finish: (Result<Data, Swift.Error>) -> Void = { result in
                    lock.lock()
                    if finished { lock.unlock(); return }
                    finished = true
                    lock.unlock()
                    continuation.resume(with: result)
                }

                let remaining = deadline.timeIntervalSince(Date())
                let grace: TimeInterval = remaining > 0 ? remaining : 0.001
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + grace) {
                    finish(.failure(BodyPDFRenderer.Error.timeout))
                }

                webView.createPDF(configuration: WKPDFConfiguration()) { result in
                    finish(result)
                }
            }
            return pdfData
        } catch {
            throw Error.generation("PDF generation failed: \(error.localizedDescription)")
        }
    }

    // MARK: - HTML assembly

    /// The HTML to hand to WebKit: the message's own HTML when present (with
    /// `cid:` image references inlined as data URIs), else the plain-text body
    /// wrapped in a minimal template.
    private static func htmlDocument(for body: MIMEParser.MessageBody) -> String? {
        if let html = body.html, !html.isEmpty {
            return withResolvedCIDReferences(html, cidParts: body.cidParts)
        }
        guard let plain = body.plain, !plain.isEmpty else { return nil }
        return """
        <html><head><meta charset="utf-8"></head><body>\
        <pre style="font-family:-apple-system,system-ui,sans-serif; white-space:pre-wrap; word-wrap:break-word">\
        \(htmlEscape(plain))\
        </pre></body></html>
        """
    }

    /// Resolve `cid:` URLs (`src="cid:x"`, `url('cid:x')`, bare `cid:x`) to
    /// inline `data:` URIs from the parts carried in the source. Unknown IDs
    /// are left untouched — the reference degrades to a broken-image icon,
    /// never a crash.
    private static func withResolvedCIDReferences(_ html: String, cidParts: [String: (mime: String, data: Data)]) -> String {
        var result = ""
        var searchStart = html.startIndex
        while let found = html.range(of: "cid:", options: .caseInsensitive, range: searchStart..<html.endIndex, locale: nil) {
            result += html[searchStart..<found.lowerBound]

            var tokenStart = found.upperBound
            var tokenEnd = tokenStart
            while tokenEnd < html.endIndex {
                let ch = html[tokenEnd]
                if ch.isWhitespace || "\"'()<>;".contains(ch) { break }
                tokenEnd = html.index(after: tokenEnd)
            }

            let cid = String(html[tokenStart..<tokenEnd])
            if cid.isEmpty {
                // No reference after the scheme (e.g. "cid:" at end of string):
                // emit the literal text and advance past the match so the next
                // scan cannot re-find it.
                result += "cid:"
                searchStart = found.upperBound
            } else if let part = cidParts[cid] ?? cidParts[cid.lowercased()] {
                result += "data:\(part.mime);base64," + part.data.base64EncodedString()
                searchStart = tokenEnd
            } else {
                result += "cid:" + cid
                searchStart = tokenEnd
            }
        }
        result += html[searchStart...]
        return result
    }

    private static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}