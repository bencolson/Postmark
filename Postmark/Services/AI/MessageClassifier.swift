import Foundation

/// Runs `classifier.prompt` against a message and returns the matched rule id,
/// or `"other"` when nothing matches.
final class MessageClassifier {
    private let client: AIClient
    private let prompt: String
    private let poller: MailPoller
    private let matchOrder: [String]

    init(client: AIClient, prompt: String, poller: MailPoller, ruleIDs: [String] = ["low-priority", "lead", "receipt", "other"]) {
        self.client = client
        self.prompt = prompt
        self.poller = poller
        // Keep `"other"` last so more specific category names match first;
        // preserve `low-priority` before `lead`/`receipt` when present.
        let nonOther = ruleIDs.filter { $0.lowercased() != "other" }
        let preferred = ["low-priority", "lead", "receipt"].filter { nonOther.contains($0) }
        let remaining = nonOther.filter { !preferred.contains($0) }
        let hasOther = ruleIDs.contains { $0.lowercased() == "other" }
        self.matchOrder = preferred + remaining + (hasOther ? ["other"] : [])
    }

    func classify(message: inout MailMessage) async throws -> String {
        if message.body.isEmpty {
            message.body = try await poller.body(for: message.id)
        }
        let bodyExcerpt = String(message.body.prefix(500))
        let prepared = PromptGuard.prepare(
            instructions: prompt,
            taskHeader: "Classify the email below into a single category ID.",
            untrustedFields: [
                ("Subject", message.subject),
                ("From Name", message.fromName),
                ("From Email", message.fromEmail),
                ("Body", bodyExcerpt),
            ]
        )

        let raw = try await client.complete(
            systemPrompt: prepared.systemPrompt,
            userMessage: prepared.userMessage,
            options: AICompletionOptions(maxTokens: 32, temperature: 0)
        )

        if let matched = Self.parseCategory(raw, allowedIDs: matchOrder) {
            return matched
        }

        await ActivityLog.shared.record(
            "Classifier returned unrecognized output — failing closed to \"other\"",
            kind: .classify,
            level: .warn,
            messageID: message.id
        )
        return "other"
    }

    /// Strict exact-match parser for classifier output. Accepts either:
    /// - A single token matching a configured rule ID (ignoring surrounding
    ///   whitespace, quotes/backticks, or a single trailing period), OR
    /// - A strict JSON object `{"category": "<id>"}`.
    /// Never scans free-form prose for substrings (so responses like
    /// "I cannot classify this as lead; it is other" fail closed to nil).
    static func parseCategory(_ raw: String, allowedIDs: [String]) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let byLower = Dictionary(
            allowedIDs.map { ($0.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = json["category"] as? String {
            return byLower[value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
        }

        var token = trimmed
        let wrappers: Set<Character> = ["\"", "'", "`"]
        while token.count >= 2, let first = token.first, let last = token.last, first == last, wrappers.contains(first) {
            token = String(token.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if token.hasSuffix(".") {
            token = String(token.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return byLower[token.lowercased()]
    }
}
