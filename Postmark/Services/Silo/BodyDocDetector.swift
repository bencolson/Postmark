import Foundation

/// Cheap, LLM-free pre-filter for production documents sent as the email body
/// itself (an inline-HTML call sheet with no attachment). Only messages that
/// pass it are sent to the attachment classifier, so ordinary mail costs no
/// extra LLM call. Biased towards false negatives, like the classifier.
enum BodyDocDetector {
    /// The distinct keywords (as configured) found in subject + body text.
    /// Matching is case-insensitive, whole-word, and tolerant of any run of
    /// whitespace between words ("call\n time" matches "call time").
    static func matches(subject: String, text: String, keywords: [String]) -> [String] {
        let haystack = subject + "\n" + text
        var seen = Set<String>()
        return keywords.filter { keyword in
            let words = keyword.lowercased().split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty, seen.insert(words.joined(separator: " ")).inserted else { return false }
            let phrase = words.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
            let pattern = "(?<![\\p{L}\\p{N}])" + phrase + "(?![\\p{L}\\p{N}])"
            return haystack.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    /// Plain text of the body: Mail's rendered `content` when the classifier
    /// already fetched it, else the MIME plain part, else the HTML part with
    /// tags stripped.
    static func plainText(of message: MailMessage) -> String {
        if !message.body.isEmpty { return message.body }
        if let plain = message.bodyPart?.plain, !plain.isEmpty { return plain }
        guard let html = message.bodyPart?.html, !html.isEmpty else { return "" }
        return stripHTML(html)
    }

    static func stripHTML(_ html: String) -> String {
        var text = html
        for (pattern, replacement) in [
            ("(?is)<(style|script|head)\\b.*?</\\1\\s*>", " "),
            ("(?i)<br\\s*/?>|</(p|div|tr|li|h[1-6])\\s*>", "\n"),
            ("<[^>]+>", " "),
        ] {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        for (entity, char) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: char, options: .caseInsensitive)
        }
        text = text.replacingOccurrences(of: "[ \\t\\u{00A0}]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\s*\\n\\s*", with: "\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
