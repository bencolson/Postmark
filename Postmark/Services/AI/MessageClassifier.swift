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
            userMessage: prepared.userMessage
        )
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        for cat in matchOrder where raw.contains(cat.lowercased()) {
            return cat
        }
        return "other"
    }
}
