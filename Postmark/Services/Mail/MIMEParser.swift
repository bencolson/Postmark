import Foundation

/// Minimal RFC 2045/2046 MIME walker with no third-party dependencies.
///
/// Mail's AppleScript attachment element (`every attachment of m`) errors -1728
/// for every message on macOS 26.6.2 — verified via bare `osascript`, not
/// Postmark — so the poller's attachment list is always empty. `source of m`
/// returns the full raw RFC822 message instead; this parser recovers attachment
/// name/data/size from that source, one resolution point upstream of every
/// consumer (Silo doc forward, receipt→Hubdoc forward, attachment classifier).
///
/// Conservative by design: a part is an attachment only if it carries an
/// explicit filename (`Content-Disposition: attachment; filename="…"` or
/// `Content-Type: …; name="…"`), matching Mail's own "attachments" semantics
/// (inline images without a filename are excluded). Filename-less leaves and
/// zero-length parts are skipped.
enum MIMEParser {

    /// The message's textual body parts, extracted from the same MIME walk the
    /// attachment recovery uses. `html`/`plain` are the first leaf of each kind;
    /// `cidParts` maps every `Content-ID` (angle brackets stripped) to the
    /// part's decoded bytes and its MIME type so inline `cid:` images can be
    /// inlined as data URIs when rendering the body.
    struct MessageBody {
        var html: String?
        var plain: String?
        var cidParts: [String: (mime: String, data: Data)] = [:]

        var isEmpty: Bool {
            (html == nil || html?.isEmpty == true) && (plain == nil || plain?.isEmpty == true)
        }
    }

    /// Top-level RFC822 header signals identifying automated or bulk/list mail
    /// (RFC 3834 `Auto-Submitted`, `Precedence`, `List-Unsubscribe`, `List-Id`).
    struct MessageHeaderFlags: Equatable {
        /// `Auto-Submitted` other than "no", or `Precedence: junk` (OOO, bounces).
        var isAutoSubmitted: Bool = false
        /// `Precedence: bulk` — newsletters and marketing blasts.
        var isBulkPrecedence: Bool = false
        /// `List-Id` / `List-Unsubscribe` / `Precedence: list`. Informational
        /// only: Google Groups crew distros and call-sheet platforms set these
        /// on genuine call sheets, so they must not block forwarding.
        var hasListHeaders: Bool = false

        /// Whether the body-document pass should skip this message.
        var blocksBodyDocForward: Bool { isAutoSubmitted || isBulkPrecedence }

        static let none = MessageHeaderFlags()
    }

    fileprivate struct Part {
        var contentType = "text/plain"
        var boundary: String?
        var encoding: String?
        var dispositionFilename: String?
        var contentTypeName: String?
        var contentID: String?
        /// `charset` parameter of Content-Type, lowercased.
        var charset: String?
        /// Disposition type (`attachment` / `inline`), lowercased.
        var disposition: String?
        var body = ""

        var filename: String? { dispositionFilename ?? contentTypeName }

        /// A text part that is a file rather than the message body: explicitly
        /// `attachment`, or carrying a filename without being marked `inline`.
        var isAttachedFile: Bool {
            if disposition == "attachment" { return true }
            return !(filename?.isEmpty ?? true) && disposition != "inline"
        }

        /// Base64 and quoted-printable bodies decode to raw bytes in the
        /// declared charset. Other encodings reach us as already-decoded text
        /// (Mail returns the source as a string), so their charset must not be
        /// applied a second time.
        var isTransferEncoded: Bool {
            let e = (encoding ?? "").lowercased()
            return e == "base64" || e == "quoted-printable"
        }
    }

    /// Parse a raw RFC822 message and return its attachment parts.
    static func parse(source: String) -> [MailAttachment] {
        // CRLF → LF keeps line-based boundary and soft-break logic single-track.
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        var attachments: [MailAttachment] = []
        collectAttachments(from: Part(parsing: normalized), into: &attachments)
        return attachments
    }

    /// Extract the textual body parts (and `Content-ID` → bytes map) from a raw
    /// RFC822 message. Pairs with `parse`: both walk the same source, so a
    /// single `source of m` fetch services attachment recovery and body
    /// rendering alike.
    static func body(source: String) -> MessageBody {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        var result = MessageBody()
        collectBody(from: Part(parsing: normalized), into: &result)
        return result
    }

    /// Extract top-level bulk/auto-submitted flags from a raw RFC822 message.
    /// Inspects ONLY the top-level message headers (never MIME subparts).
    static func headerFlags(source: String) -> MessageHeaderFlags {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let (headerRows, _) = headersAndBody(normalized)
        var flags = MessageHeaderFlags()
        for line in logicalLines(headerRows) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            switch key {
            case "auto-submitted":
                // RFC 3834: "no" explicitly indicates human-generated mail;
                // anything else (auto-generated, auto-replied, auto-notified) is automated.
                if value.lowercased() != "no" {
                    flags.isAutoSubmitted = true
                }
            case "precedence":
                let lowered = value.lowercased()
                if lowered == "junk" {
                    flags.isAutoSubmitted = true
                } else if lowered == "bulk" {
                    flags.isBulkPrecedence = true
                } else if lowered == "list" {
                    flags.hasListHeaders = true
                }
            case "list-unsubscribe", "list-id":
                flags.hasListHeaders = true
            default:
                break
            }
        }
        return flags
    }

    // MARK: - Tree walk

    private static func collectAttachments(from part: Part, into out: inout [MailAttachment]) {
        if part.contentType.hasPrefix("multipart/") {
            guard let boundary = part.boundary, !boundary.isEmpty else { return }
            for child in splitMultipart(body: part.body, boundary: boundary) {
                collectAttachments(from: child, into: &out)
            }
            return
        }
        guard let name = part.filename, !name.isEmpty else { return }
        guard let data = decodedBody(of: part) else { return }
        guard !data.isEmpty else { return }
        out.append(MailAttachment(name: name, size: data.count, data: data))
    }

    private static func collectBody(from part: Part, into out: inout MessageBody) {
        if part.contentType.hasPrefix("multipart/") {
            guard let boundary = part.boundary, !boundary.isEmpty else { return }
            for child in splitMultipart(body: part.body, boundary: boundary) {
                collectBody(from: child, into: &out)
            }
            return
        }
        guard let data = decodedBody(of: part), !data.isEmpty else { return }
        // A named .txt/.html file is an attachment, not the body.
        if !part.isAttachedFile {
            let charset = part.isTransferEncoded ? part.charset : nil
            switch part.contentType.lowercased() {
            case "text/html":
                if out.html == nil { out.html = textString(from: data, charset: charset) }
            case "text/plain":
                if out.plain == nil { out.plain = textString(from: data, charset: charset) }
            default:
                break
            }
        }
        if let cid = part.contentID, !cid.isEmpty {
            out.cidParts[cid] = (mime: part.contentType, data: data)
        }
    }

    /// Decode a text leaf: the declared charset first, then UTF-8, then
    /// Windows-1252 and Latin-1 for legacy 8-bit mail that doesn't declare one.
    static func textString(from data: Data, charset: String?) -> String {
        if let charset, let encoding = stringEncoding(forCharset: charset),
           let s = String(data: data, encoding: encoding) {
            return s
        }
        for encoding in [String.Encoding.utf8, .windowsCP1252, .isoLatin1] {
            if let s = String(data: data, encoding: encoding) { return s }
        }
        return ""
    }

    /// IANA charset name → Foundation encoding, or nil when unknown.
    static func stringEncoding(forCharset name: String) -> String.Encoding? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cf = CFStringConvertIANACharSetNameToEncoding(trimmed as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    // MARK: - Part construction

    private static func splitMultipart(body: String, boundary: String) -> [Part] {
        let delimiter = "--\(boundary)"
        let terminator = "--\(boundary)--"
        var parts: [Part] = []
        var current: [String]?
        var inEpilogue = false
        for line in body.components(separatedBy: "\n") {
            if inEpilogue { continue }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == delimiter || trimmed == terminator {
                if let buffer = current {
                    parts.append(Part(parsing: buffer.joined(separator: "\n")))
                }
                current = []
                if trimmed == terminator { inEpilogue = true }
                continue
            }
            current?.append(line)
        }
        if let buffer = current { parts.append(Part(parsing: buffer.joined(separator: "\n"))) }
        return parts
    }

    // MARK: - Header parsing

    private static func headersAndBody(_ text: String) -> (headers: [String], body: String) {
        guard let range = text.range(of: "\n\n") else { return (text.components(separatedBy: "\n"), "") }
        let headerText = String(text[..<range.lowerBound])
        let bodyText = String(text[range.upperBound...])
        return (headerText.components(separatedBy: "\n"), bodyText)
    }

    /// Unfold folded header line continuations so each logical header is one line.
    private static func logicalLines(_ raw: [String]) -> [String] {
        var out: [String] = []
        for line in raw {
            if line.isEmpty { continue }
            if line.first == " " || line.first == "\t" {
                if !out.isEmpty {
                    out[out.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
                }
            } else {
                out.append(line)
            }
        }
        return out
    }

    // MARK: - Body decoding

    private static func decodedBody(of part: Part) -> Data? {
        switch (part.encoding ?? "").lowercased() {
        case "base64":
            return Data(base64Encoded: part.body, options: [.ignoreUnknownCharacters])
        case "quoted-printable":
            return quotedPrintableDecoded(part.body)
        default:
            // 7bit, 8bit, binary, or absent → raw bytes.
            return Data(part.body.utf8)
        }
    }

    private static func quotedPrintableDecoded(_ body: String) -> Data {
        let bytes = Array(body.utf8)
        var out = Data()
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x3D { // '='
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A {
                    // Soft line break ("=\n", CRLF already normalized) — drop both.
                    i += 2
                    continue
                }
                if i + 2 < bytes.count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) {
                    out.append((hi << 4) | lo)
                    i += 3
                    continue
                }
                out.append(0x3D) // literal '=' (unknown escape)
                i += 1
                continue
            }
            out.append(b)
            i += 1
        }
        return out
    }

    private static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }

    // MARK: - Parameter parsing

    /// Split `;`-separated parameters honoring quoted strings (filenames may
    /// legitimately contain `;`).
    private static func splitParameters(_ value: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        for ch in value {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == ";" && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2, s.first == "\"", s.last == "\"" else { return s }
        return String(s.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    // MARK: - Filename decoding (RFC 2231, RFC 2047)

    /// The value of parameter `name`, honouring RFC 2231 extended syntax
    /// (`filename*=utf-8''Call%20Sheet.pdf`) and continuations
    /// (`filename*0*=…; filename*1*=…`) before the plain form, then decoding
    /// any RFC 2047 encoded-words (`=?utf-8?B?…?=`) left in the result.
    static func decodedParameter(_ name: String, in params: [String: String]) -> String? {
        if let extended = rfc2231Value(name, in: params) { return extended }
        guard let plain = params[name] else { return nil }
        return decodeEncodedWords(plain)
    }

    private static func rfc2231Value(_ name: String, in params: [String: String]) -> String? {
        // Single extended value: name*=charset'lang'pct-encoded
        if let single = params[name + "*"] {
            return decodeExtendedValue(single, isFirstSegment: true, charset: nil).text
        }
        // Continuations: name*0, name*0*, name*1, name*1*, …
        var segments: [(index: Int, value: String, encoded: Bool)] = []
        for (key, value) in params where key.hasPrefix(name + "*") {
            var rest = key.dropFirst(name.count + 1)
            let encoded = rest.hasSuffix("*")
            if encoded { rest = rest.dropLast() }
            guard let index = Int(rest) else { continue }
            segments.append((index, value, encoded))
        }
        guard !segments.isEmpty else { return nil }
        segments.sort { $0.index < $1.index }

        var bytes = Data()
        var charset: String?
        for (position, segment) in segments.enumerated() {
            if segment.encoded {
                let decoded = decodeExtendedValue(segment.value, isFirstSegment: position == 0, charset: charset)
                charset = decoded.charset
                bytes.append(decoded.bytes)
            } else {
                bytes.append(Data(segment.value.utf8))
            }
        }
        return textString(from: bytes, charset: charset)
    }

    /// `charset'lang'%XX…` (first segment) or `%XX…` (later segments).
    private static func decodeExtendedValue(_ raw: String, isFirstSegment: Bool, charset: String?) -> (text: String, bytes: Data, charset: String?) {
        var charset = charset
        var payload = Substring(raw)
        if isFirstSegment {
            let parts = raw.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3 {
                charset = parts[0].isEmpty ? nil : parts[0].lowercased()
                payload = parts[2]
            }
        }
        let bytes = percentDecoded(payload)
        return (textString(from: bytes, charset: charset), bytes, charset)
    }

    private static func percentDecoded(_ s: Substring) -> Data {
        let bytes = Array(s.utf8)
        var out = Data()
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    /// Decode RFC 2047 encoded-words. Whitespace between two adjacent
    /// encoded-words is dropped, as the RFC requires; undecodable words are
    /// left exactly as they were.
    static func decodeEncodedWords(_ s: String) -> String {
        guard s.contains("=?") else { return s }
        let pattern = #"=\?([^?\s]+)\?([bBqQ])\?([^?\s]*)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }

        var result = ""
        var cursor = 0
        var previousWasEncodedWord = false
        for match in matches {
            let gap = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            if !(previousWasEncodedWord && gap.allSatisfy(\.isWhitespace)) {
                result += gap
            }
            let charset = ns.substring(with: match.range(at: 1)).split(separator: "*").first.map(String.init) ?? ""
            let mode = ns.substring(with: match.range(at: 2)).uppercased()
            let text = ns.substring(with: match.range(at: 3))
            let bytes: Data? = mode == "B" ? bEncodedWordDecoded(text) : qEncodedWordDecoded(text)
            if let bytes, let encoding = stringEncoding(forCharset: charset), let decoded = String(data: bytes, encoding: encoding) {
                result += decoded
                previousWasEncodedWord = true
            } else {
                result += ns.substring(with: match.range)
                previousWasEncodedWord = false
            }
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    /// Strict "B" encoding: base64 alphabet only, padding optional. Any other
    /// character makes the word undecodable (nil), so it is kept verbatim
    /// rather than silently dropped.
    private static func bEncodedWordDecoded(_ text: String) -> Data? {
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        let unpadded = text.hasSuffix("==") ? text.dropLast(2) : text.hasSuffix("=") ? text.dropLast() : Substring(text)
        guard unpadded.allSatisfy({ alphabet.contains($0) }) else { return nil }
        let remainder = unpadded.count % 4
        guard remainder != 1 else { return nil }
        let padded = String(unpadded) + String(repeating: "=", count: remainder == 0 ? 0 : 4 - remainder)
        return Data(base64Encoded: padded)
    }

    /// Strict "Q" encoding: quoted-printable with `_` meaning space. Every `=`
    /// must start a valid `=XX` escape, or the word is undecodable (nil).
    private static func qEncodedWordDecoded(_ text: String) -> Data? {
        let bytes = Array(text.utf8)
        var out = Data()
        var i = 0
        while i < bytes.count {
            switch bytes[i] {
            case 0x3D: // '='
                guard i + 2 < bytes.count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) else { return nil }
                out.append((hi << 4) | lo)
                i += 3
            case 0x5F: // '_'
                out.append(0x20)
                i += 1
            case 0x21...0x7E:
                out.append(bytes[i])
                i += 1
            default:
                return nil
            }
        }
        return out
    }

    /// Extract parameters from a `;`-separated header value.
    private static func parameters(of value: String) -> [String: String] {
        var params: [String: String] = [:]
        for segment in splitParameters(value) {
            let seg = segment.trimmingCharacters(in: .whitespaces)
            guard let eq = seg.firstIndex(of: "=") else { continue }
            let key = String(seg[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
            if key.isEmpty { continue }
            let raw = String(seg[seg.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            params[key] = unquote(raw)
        }
        return params
    }
}

// MARK: - Part init from a raw header+body block

private extension MIMEParser.Part {
    init(parsing text: String) {
        let (headerRows, bodyText) = MIMEParser.headersAndBody(text)
        body = bodyText

        for line in MIMEParser.logicalLines(headerRows) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let params = MIMEParser.parameters(of: value)

            switch key {
            case "content-type":
                let typeToken = value.split(separator: ";", maxSplits: 1).first.map(String.init) ?? value
                contentType = typeToken.trimmingCharacters(in: .whitespaces).lowercased()
                boundary = params["boundary"]
                contentTypeName = MIMEParser.decodedParameter("name", in: params)
                charset = params["charset"]?.lowercased()
            case "content-disposition":
                let typeToken = value.split(separator: ";", maxSplits: 1).first.map(String.init) ?? value
                disposition = typeToken.trimmingCharacters(in: .whitespaces).lowercased()
                dispositionFilename = MIMEParser.decodedParameter("filename", in: params)
            case "content-transfer-encoding":
                encoding = value
            case "content-id":
                let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
                contentID = (v.hasPrefix("<") && v.hasSuffix(">"))
                    ? String(v.dropFirst().dropLast())
                    : v
            default:
                break
            }
        }
    }
}