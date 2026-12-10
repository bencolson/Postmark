import Foundation
import UniformTypeIdentifiers

/// Mirrors n8n's `Build Classification Prompt` + parse: classifies every
/// attachment of a message in a single LLM call using the verbatim
/// `attachment.prompt` template, and parses the JSON array reply.
final class AttachmentClassifier {
    private let client: AIClient
    private let prompt: String

    init(client: AIClient, prompt: String) {
        self.client = client
        self.prompt = prompt
    }

    /// One call per message. Returns per-attachment (filename, category, date?).
    func classify(message: MailMessage) async throws -> [(filename: String, category: String, date: String?)] {
        let list = message.attachments.enumerated().map { idx, att in
            let type = Self.mimeType(for: att.name)
            return "\(idx + 1). filename: \"\(att.name)\", type: \(type)"
        }.joined(separator: "\n")

        let prepared = preparePrompt(
            for: message,
            bodyExcerpt: String(message.body.prefix(1000)),
            attachments: list,
            taskHeader: "Classify each attachment listed in the email below."
        )
        let maxTokens = min(2048, max(512, message.attachments.count * 64))
        let raw = try await client.complete(
            systemPrompt: prepared.systemPrompt,
            userMessage: prepared.userMessage,
            options: AICompletionOptions(maxTokens: maxTokens, temperature: 0)
        )

        let results = parseResponse(raw, attachments: message.attachments)
        // Any attachment not returned by the LLM defaults to "skip".
        return message.attachments.map { att in
            results.first { $0.filename == att.name }
                ?? (att.name, "skip", nil)
        }
    }

    /// Filename the body is presented under — the same name the forwarder
    /// gives the rendered body PDF.
    static let bodyDocFilename = "message-body.pdf"

    /// Classify the message *body* as if it were an attachment, using the same
    /// prompt (categories, skip-by-default, date extraction). For inline-HTML
    /// call sheets, which arrive with no attachment. A longer excerpt than the
    /// attachment pass, since the body is the document being judged.
    func classifyBody(message: MailMessage, text: String) async throws -> (category: String, date: String?) {
        let list = "1. filename: \"\(Self.bodyDocFilename)\", type: application/pdf "
            + "(this is the email body itself, rendered to PDF — the email has no separate document attached; "
            + "judge it from the email body excerpt above)"
        let prepared = preparePrompt(
            for: message,
            bodyExcerpt: String(text.prefix(4000)),
            attachments: list,
            taskHeader: "Classify whether the email body below is itself a production document."
        )
        let raw = try await client.complete(
            systemPrompt: prepared.systemPrompt,
            userMessage: prepared.userMessage,
            options: AICompletionOptions(maxTokens: 128, temperature: 0)
        )
        let entry = parseResponse(raw, attachments: []).first { $0.filename == Self.bodyDocFilename }
        return (entry?.category ?? "skip", entry?.date)
    }

    private func preparePrompt(
        for message: MailMessage,
        bodyExcerpt: String,
        attachments list: String,
        taskHeader: String
    ) -> PromptGuard.PreparedPrompt {
        PromptGuard.prepare(
            instructions: prompt,
            taskHeader: taskHeader,
            untrustedFields: [
                ("Email Received Date", ISO8601DateFormatter().string(from: message.date)),
                ("Subject", message.subject),
                ("From Name", message.fromName),
                ("From Email", message.fromEmail),
                ("Body Excerpt", bodyExcerpt),
                ("Attachments", list.isEmpty ? "(none)" : list),
            ]
        )
    }

    private func parseResponse(_ raw: String, attachments: [MailAttachment]) -> [(filename: String, category: String, date: String?)] {
        // Models often wrap the array in a ```json fence despite the prompt;
        // without unwrapping, every attachment silently fell back to "skip".
        guard let data = LLMOutput.unwrapJSONCodeFence(raw).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }

        let allowed = ["Call Sheets", "Movement Orders", "Risk Assessments", "Storyboards", "Treatments", "Specs", "Other", "skip"]

        return json.compactMap { entry in
            guard let filename = entry["filename"] as? String,
                  let category = entry["category"] as? String,
                  allowed.contains(category)
            else { return nil }
            let date = (entry["date"] as? String).flatMap { isValidDate($0) ? $0 : nil }
            return (filename, category, date)
        }
    }

    private func isValidDate(_ s: String) -> Bool {
        guard s.count == 10 else { return false }
        let parts = s.split(separator: "-", maxSplits: 2)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else { return false }
        return parts.allSatisfy { Int($0) != nil }
    }

    private static func mimeType(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension
        guard !ext.isEmpty,
              let type = UTType(tag: ext, tagClass: .filenameExtension, conformingTo: nil),
              let mime = type.preferredMIMEType, !mime.isEmpty
        else { return "application/octet-stream" }
        return mime
    }
}
