import Foundation

/// Applies a matched rule's action (move mailbox, mark read, optionally draft a
/// reply) via Mail AppleScript. Returns a list of error strings (empty if all
/// sub-actions succeeded) and whether any action was attempted.
final class CategoryExecutor {
    private let client: AIClient?
    private let draftPrompt: String?
    private let forwarder: SiloForwarder
    private let runner: MailScriptRunning

    init(
        client: AIClient?,
        draftPrompt: String?,
        forwarder: SiloForwarder = SiloForwarder(),
        runner: MailScriptRunning = LiveMailScriptRunner()
    ) {
        self.client = client
        self.draftPrompt = draftPrompt
        self.forwarder = forwarder
        self.runner = runner
    }

    struct Result {
        let attempted: Bool
        let didForward: Bool
        let errors: [String]
    }

    func execute(
        rule: Rule,
        message: MailMessage,
        includeBodyPDF: Bool = true,
        canForward: Bool = true
    ) async -> Result {
        var errors: [String] = []
        var attempted = false
        var didForward = false

        let action = rule.action

        if let move = action.move {
            attempted = true
            do {
                let r = try await runner.run(MailScripts.moveMessage(messageID: message.id, to: move))
                if r == "NOTFOUND" {
                    await ActivityLog.shared.record("Message not found — move skipped", kind: .action, level: .warn, messageID: message.id)
                } else if r != "OK" {
                    errors.append("move failed: \(r)")
                    await ActivityLog.shared.record("Move to \"\(move)\" failed: \(r)", kind: .action, level: .error, messageID: message.id)
                } else {
                    await ActivityLog.shared.record("Moved to \"\(move)\"", kind: .action, messageID: message.id)
                }
            } catch {
                errors.append("move: \(error.localizedDescription)")
                await ActivityLog.shared.record("Move error: \(error.localizedDescription)", kind: .action, level: .error, messageID: message.id)
            }
        }

        if action.markRead == true {
            attempted = true
            do {
                let r = try await runner.run(MailScripts.markRead(messageID: message.id))
                if r == "NOTFOUND" {
                    await ActivityLog.shared.record("Message not found — mark-read skipped", kind: .action, level: .warn, messageID: message.id)
                } else if r != "OK" {
                    errors.append("markRead: \(r)")
                    await ActivityLog.shared.record("Mark-read failed: \(r)", kind: .action, level: .error, messageID: message.id)
                } else {
                    await ActivityLog.shared.record("Marked read", kind: .action, messageID: message.id)
                }
            } catch {
                errors.append("markRead: \(error.localizedDescription)")
                await ActivityLog.shared.record("Mark-read error: \(error.localizedDescription)", kind: .action, level: .error, messageID: message.id)
            }
        }

        if action.leave == true {
            // No Mail mutation; still counts as "handled" (no action attempted,
            // so cooldown is NOT ticked by this branch alone — the caller ticks
            // based on classification success).
            await ActivityLog.shared.record("Left in inbox (leave rule)", kind: .action, messageID: message.id)
        }

        if action.draftReply == true, let prompt = draftPrompt, let client {
            attempted = true
            await draftReply(message: message, using: client, prompt: prompt, errors: &errors)
        }

        if let forwardTo = action.forwardTo?.trimmingCharacters(in: .whitespacesAndNewlines), !forwardTo.isEmpty {
            if canForward {
                attempted = true
                await ActivityLog.shared.record("Forwarding message + attachments to <\(forwardTo)>", kind: .silo, messageID: message.id)
                let outcome = await forwarder.forwardWholeMessage(message: message, to: forwardTo, includeBodyPDF: includeBodyPDF)
                didForward = outcome.sent
                outcome.errors.forEach { errors.append($0) }
            } else {
                errors.append("forward skipped — auto-forward cap (per-run or hourly) reached")
                await ActivityLog.shared.record(
                    "Rule forward to <\(forwardTo)> skipped — auto-forward cap (per-run or hourly) reached",
                    kind: .silo,
                    level: .warn,
                    messageID: message.id
                )
            }
        }

        return Result(attempted: attempted, didForward: didForward, errors: errors)
    }

    private func draftReply(message: MailMessage, using client: AIClient, prompt: String, errors: inout [String]) async {
        guard MailPoller.isValidEmailAddress(message.fromEmail) else {
            errors.append("draftReply: invalid sender address — draft skipped")
            await ActivityLog.shared.record(
                "Draft skipped — sender address is invalid: \(message.fromEmail)",
                kind: .action,
                level: .warn,
                messageID: message.id
            )
            return
        }
        let bodyExcerpt = String(message.body.prefix(500))
        let prepared = PromptGuard.prepare(
            instructions: prompt,
            taskHeader: "Draft a reply to the incoming email below.",
            untrustedFields: [
                ("Subject", message.subject),
                ("From Name", message.fromName),
                ("From Email", message.fromEmail),
                ("Body", bodyExcerpt),
            ]
        )
        do {
            let raw = try await client.complete(
                systemPrompt: prepared.systemPrompt,
                userMessage: prepared.userMessage,
                options: AICompletionOptions(maxTokens: 1024, temperature: nil)
            )
            guard let reply = Self.extractSuggestedReply(raw) else {
                errors.append("draftReply: model output did not match expected JSON format — draft skipped")
                await ActivityLog.shared.record(
                    "Draft skipped — model output was not valid JSON with suggested_reply",
                    kind: .action,
                    level: .warn,
                    messageID: message.id
                )
                return
            }
            let subject = message.subject.hasPrefix("Re: ") || message.subject.uppercased().hasPrefix("RE:")
                ? message.subject
                : "Re: \(message.subject)"
            _ = try await runner.run(
                MailScripts.createDraft(to: message.fromEmail, subject: subject, body: reply)
            )
            await ActivityLog.shared.record("Draft created to <\(message.fromEmail)>", kind: .action, messageID: message.id)
        } catch {
            errors.append("draftReply: \(error.localizedDescription)")
            await ActivityLog.shared.record("Draft failed: \(error.localizedDescription)", kind: .action, level: .error, messageID: message.id)
        }
    }

    /// Strict parser for `{"suggested_reply": "..."}`. Unwraps an optional
    /// fenced JSON block, requires a non-empty string within a sane length cap,
    /// and returns nil on any unexpected/free-form output so callers fail closed
    /// instead of drafting unparsed LLM text.
    static func extractSuggestedReply(_ text: String) -> String? {
        let cleaned = unwrapJSONCodeFence(text)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reply = json["suggested_reply"] as? String
        else { return nil }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 10_000 else { return nil }
        return trimmed
    }

    private static func unwrapJSONCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```"), trimmed.hasSuffix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: "\n")
        guard lines.count >= 2 else { return trimmed }
        lines.removeFirst()
        if lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
