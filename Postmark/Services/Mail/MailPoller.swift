import Foundation

/// Polls Apple Mail's Inbox for unread messages (optionally limited to the last
/// `daysWindow` days) and parses them into `MailMessage` values. All AppleScript
/// runs on MailBridge's background queue.
final class MailPoller {
    private let fsString = String(Character(UnicodeScalar(UInt8(31))))
    private let rsString = String(Character(UnicodeScalar(UInt8(30))))
    private let runner: MailScriptRunning

    init(runner: MailScriptRunning = LiveMailScriptRunner()) {
        self.runner = runner
    }

    func poll(daysWindow: Int, unreadOnly: Bool = true) async throws -> [MailMessage] {
        await ActivityLog.shared.record("Polling inbox (window \(daysWindow)d, \(unreadOnly ? "unread only" : "all messages")", kind: .poll, level: .debug)
        // Surface the real error (e.g. a denied Automation permission) rather
        // than collapsing it into "Mail is not running". In-process probe, not
        // AppleScript — the System Events check it replaced was flaky.
        guard runner.isMailRunning() else { throw MailBridgeError.mailNotRunning }
        let raw = try await runner.run(MailScripts.listInbox(daysWindow: daysWindow, unreadOnly: unreadOnly))
        let messages = parse(raw)
        await ActivityLog.shared.record("Polled \(messages.count) message\(messages.count == 1 ? "" : "s")", kind: .poll)
        return messages
    }

    func body(for messageID: String) async throws -> String {
        do {
            return try await runner.run(MailScripts.messageBody(messageID: messageID))
        } catch {
            await ActivityLog.shared.record("Body fetch failed: \(error.localizedDescription)", kind: .poll, level: .error, messageID: messageID)
            throw error
        }
    }

    // MARK: - Parsing

    func parse(_ raw: String) -> [MailMessage] {
        guard !raw.isEmpty else { return [] }
        let records = raw.split(separator: rsString, omittingEmptySubsequences: true)
        var messages: [MailMessage] = []
        for record in records {
            let fields = record.split(separator: fsString, maxSplits: 5, omittingEmptySubsequences: false)
            guard fields.count >= 5 else { continue }
            let id = String(fields[0])
            let sender = String(fields[1])
            let subject = String(fields[2])
            let epoch = Double(String(fields[3])).flatMap { Date(timeIntervalSince1970: $0) } ?? Date()
            let mailbox = String(fields[4])
            // The attachments field is optional: a 5-field record used to trap here.
            let attachments = fields.count > 5 ? parseAttachments(String(fields[5])) : []
            let (name, email) = Self.parseSender(sender)
            let msg = MailMessage(
                id: id,
                sender: sender,
                fromName: name,
                fromEmail: email,
                subject: subject,
                date: epoch,
                isUnread: true,
                mailbox: mailbox,
                attachments: attachments
            )
            messages.append(msg)
        }
        return messages
    }

    private func parseAttachments(_ raw: String) -> [MailAttachment] {
        guard !raw.isEmpty else { return [] }
        return raw.split(separator: ";", omittingEmptySubsequences: false).compactMap { part in
            let pieces = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            let name = String(pieces[0])
            guard !name.isEmpty, let size = Int(String(pieces[1])) else { return nil }
            return MailAttachment(name: name, size: size)
        }
    }

    /// Apple Mail's `sender` returns "Name <addr>" or "addr (Name)" or "addr".
    /// Uses the LAST `<...>` pair per RFC 5322 so a spoofed display name like
    /// `"Victim <victim@example.com>" <attacker@evil.com>` cannot hijack the
    /// extracted reply address.
    static func parseSender(_ raw: String) -> (name: String, email: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lt = s.lastIndex(of: "<"),
           let gt = s[lt...].firstIndex(of: ">"),
           lt < gt {
            let email = String(s[s.index(after: lt)..<gt]).trimmingCharacters(in: .whitespacesAndNewlines)
            var name = String(s[..<lt]).trimmingCharacters(in: .whitespacesAndNewlines)
            if name.count >= 2, name.first == "\"", name.last == "\"" {
                name = String(name.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
            return (name.isEmpty ? email : name, email)
        }
        // "addr (Name)": the address ends at the FIRST "(" and the comment
        // runs to the LAST ")", so nested parentheses in the name stay intact
        // (`a@corp.com (Name (Accounts))`). The spoofing concern behind the
        // last-`<` rule above doesn't apply: the address comes first here.
        if let lp = s.firstIndex(of: "("),
           let rp = s.lastIndex(of: ")"),
           lp < rp {
            let name = String(s[s.index(after: lp)..<rp]).trimmingCharacters(in: .whitespaces)
            let email = String(s[..<lp]).trimmingCharacters(in: .whitespaces)
            return (name.isEmpty ? email : name, email)
        }
        return (s, s)
    }

    /// Strict sanity check for a single email address before addressing drafts
    /// or forwards: rejects whitespace, control chars, angle brackets, commas,
    /// semicolons, and malformed local/domain parts.
    static func isValidEmailAddress(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 254 else { return false }
        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F { return false }
            if "<>,;\"\\".unicodeScalars.contains(scalar) { return false }
        }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0]
        let domain = parts[1]
        guard !local.isEmpty, local.count <= 64,
              !domain.isEmpty, domain.contains("."),
              !domain.hasPrefix("."), !domain.hasSuffix("."),
              !domain.contains("..")
        else { return false }
        return true
    }
}
