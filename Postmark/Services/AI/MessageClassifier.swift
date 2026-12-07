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
        let userMessage = prompt
            .replacingOccurrences(of: "{{subject}}", with: message.subject)
            .replacingOccurrences(of: "{{fromName}}", with: message.fromName)
            .replacingOccurrences(of: "{{fromEmail}}", with: message.fromEmail)
            .replacingOccurrences(of: "{{body}}", with: bodyExcerpt)

        let raw = try await client.complete(systemPrompt: "", userMessage: userMessage)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        for cat in matchOrder where raw.contains(cat.lowercased()) {
            return cat
        }
        return "other"
    }
}
