import Foundation

/// Shared clean-up for structured model output.
enum LLMOutput {
    /// Strip one Markdown code fence wrapped around the whole reply
    /// (```` ```json … ``` ````, a bare ```` ``` ```` fence, a longer fence, or
    /// all on one line). Anything else is returned trimmed but unchanged.
    /// Prose around a fence is deliberately NOT stripped: callers parse
    /// strictly and fail closed, so JSON buried in free text never counts.
    static func unwrapJSONCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fenceLength = trimmed.prefix(while: { $0 == "`" }).count
        guard fenceLength >= 3,
              trimmed.count > fenceLength * 2,
              trimmed.suffix(fenceLength).allSatisfy({ $0 == "`" })
        else { return trimmed }

        var inner = String(trimmed.dropFirst(fenceLength).dropLast(fenceLength))
        // `isNewline` matches CRLF too: in Swift "\r\n" is one Character, which
        // `firstIndex(of: "\n")` would miss.
        if let newline = inner.firstIndex(where: \.isNewline) {
            // Drop an info string such as "json" on the opening line.
            let info = inner[..<newline].trimmingCharacters(in: .whitespacesAndNewlines)
            if info.allSatisfy({ $0.isLetter || $0.isNumber }) {
                inner = String(inner[inner.index(after: newline)...])
            }
        } else if inner.lowercased().hasPrefix("json") {
            inner = String(inner.dropFirst(4))
        }
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
