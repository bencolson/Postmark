import Foundation

/// Forwards saved attachments to the Silo inbound address (per-user `<token>@mail.silo.day`),
/// resolved via Keychain and gated by build flag (dev vs prod). Refuses to ever
/// address a placeholder.
final class SiloForwarder {
    struct Outcome {
        var forwarded: [String] = []   // document-type categories actually sent
        var errors: [String] = []
        /// True once Mail confirmed the send (`SENDOK`). Non-fatal errors (a
        /// skipped attachment, a failed body-PDF render) can coexist with a
        /// successful send, so callers count forwards off this, not `errors`.
        var sent = false
    }

    private let runner: MailScriptRunning

    init(runner: MailScriptRunning = LiveMailScriptRunner()) {
        self.runner = runner
    }

    static let placeholderTokens = [
        "REPLACE_WITH_YOUR_Silo_INBOUND_ADDRESS",
        "REPLACE_WITH_YOUR_Silo_DEV_INBOUND_ADDRESS",
    ]

    private static let siloAddressRegex = try! NSRegularExpression(
        pattern: "^[A-Za-z0-9._%+-]+@mail\\.silo\\.day$",
        options: [.caseInsensitive]
    )

    static func isValidSiloAddress(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !placeholderTokens.contains(trimmed) else { return false }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return siloAddressRegex.firstMatch(in: trimmed, options: [], range: range) != nil
    }

    /// `toForward` maps attachment name → the doc category it was classified into.
    func forward(
        message: MailMessage,
        toForward: [(attachment: MailAttachment, category: String)],
        address: String,
        onlyTypes: [String],
        includeBodyPDF: Bool = true
    ) async -> Outcome {
        var outcome = Outcome()
        let eligible = toForward.filter { onlyTypes.contains($0.category) }

        // Only forward when at least one attachment was classified as an
        // eligible production doc. The body PDF rides along with real docs; it
        // never justifies a forward on its own. (A body-only path was tried in
        // 87c7a4d for inline-HTML call sheets, but this method is only reached
        // for messages that *have* attachments, so in practice it forwarded
        // every message whose attachments were all `skip` — signature images,
        // logos — to Silo as a stray body PDF.)
        guard !eligible.isEmpty else { return outcome }
        let bodyPDFWanted = includeBodyPDF && !(message.bodyPart?.isEmpty ?? true)

        // Runtime guard: never send to a placeholder, empty, or non-Silo address.
        let target = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidSiloAddress(target) else {
            outcome.errors.append("Silo inbound address not configured or invalid — check Settings → Silo. No forward sent.")
            await ActivityLog.shared.record(
                "Silo forward refused — inbound address invalid/placeholder/empty",
                kind: .silo,
                level: .warn,
                messageID: message.id
            )
            return outcome
        }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Postmark-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Save every attachment of the message once; pick the eligible ones.
        let savedPaths = await saveAttachments(of: message, into: folder, outcome: &outcome)

        var attachFiles: [(String, String)] = []
        for entry in eligible {
            if let path = savedPaths[entry.attachment.name] {
                attachFiles.append((path, entry.attachment.name))
                outcome.forwarded.append(entry.category)
            } else {
                outcome.errors.append("attachment not saved on disk: \(entry.attachment.name)")
            }
        }

        // The body PDF rides in as an extra attachment (best-effort — a render
        // failure never blocks the real attachments from going out). Only added
        // once a real doc made it to disk, so it can never go out alone.
        if bodyPDFWanted, !attachFiles.isEmpty {
            if let bodyPDF = await renderBodyPDF(of: message, into: folder, outcome: &outcome) {
                attachFiles.append((bodyPDF.path, bodyPDF.filename))
            }
        }

        guard !attachFiles.isEmpty else {
            await ActivityLog.shared.record(
                "Silo forward skipped — no eligible documents saved on disk",
                kind: .silo,
                level: .warn,
                messageID: message.id
            )
            try? FileManager.default.removeItem(at: folder)
            return outcome
        }

        let subject = "Production docs — \(message.subject)"
        let body = "Auto-forwarded by Postmark. Original sender: \(message.sender)."
        do {
            let r = try await runner.run(
                MailScripts.forwardAttachments(to: target, subject: subject, body: body, attachments: attachFiles)
            )
            outcome.sent = (r == "SENDOK")
            if r != "SENDOK" {
                outcome.errors.append("forward: \(r)")
                await ActivityLog.shared.record("Forward failed: \(r)", kind: .silo, level: .error, messageID: message.id)
            } else {
                // Mask the committed address: never log the raw inbound token.
                await ActivityLog.shared.record(
                    "Forwarded to Silo: \(outcome.forwarded.joined(separator: ", ")) — inbound configured",
                    kind: .silo,
                    messageID: message.id
                )
            }
        } catch {
            outcome.errors.append("forward: \(error.localizedDescription)")
            await ActivityLog.shared.record("Forward error: \(error.localizedDescription)", kind: .silo, level: .error, messageID: message.id)
        }
        // `forwarded` was filled while staging; only a confirmed send counts,
        // so a failed send never shows up as forwarded in the run digest.
        if !outcome.sent { outcome.forwarded = [] }

        try? FileManager.default.removeItem(at: folder)
        return outcome
    }

    /// Forward the message body, rendered to PDF, as a production doc in its
    /// own right — for an inline-HTML call sheet that has no attachment. Only
    /// called once the body pass has classified the body into an eligible
    /// type; a render failure sends nothing (never an empty forward).
    func forwardBodyDocument(message: MailMessage, category: String, address: String) async -> Outcome {
        var outcome = Outcome()
        let target = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidSiloAddress(target) else {
            outcome.errors.append("Silo inbound address not configured or invalid — check Settings → Silo. No forward sent.")
            await ActivityLog.shared.record(
                "Silo body-doc forward refused — inbound address invalid/placeholder/empty",
                kind: .silo,
                level: .warn,
                messageID: message.id
            )
            return outcome
        }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Postmark-body-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        guard let bodyPDF = await renderBodyPDF(of: message, into: folder, outcome: &outcome) else {
            outcome.errors.append("body-doc forward skipped — body PDF did not render")
            return outcome
        }

        let subject = "Production docs — \(message.subject)"
        let body = "Auto-forwarded by Postmark (document in message body). Original sender: \(message.sender)."
        do {
            let r = try await runner.run(
                MailScripts.forwardAttachments(to: target, subject: subject, body: body, attachments: [(bodyPDF.path, bodyPDF.filename)])
            )
            outcome.sent = (r == "SENDOK")
            if r != "SENDOK" {
                outcome.errors.append("forward: \(r)")
                await ActivityLog.shared.record("Body-doc forward failed: \(r)", kind: .silo, level: .error, messageID: message.id)
            } else {
                outcome.forwarded.append(category)
                await ActivityLog.shared.record(
                    "Forwarded to Silo: \(category) (message body) — inbound configured",
                    kind: .silo,
                    messageID: message.id
                )
            }
        } catch {
            outcome.errors.append("forward: \(error.localizedDescription)")
            await ActivityLog.shared.record("Body-doc forward error: \(error.localizedDescription)", kind: .silo, level: .error, messageID: message.id)
        }
        return outcome
    }

    /// Forward the whole message — subject, body and every attachment — to an
    /// arbitrary address (the per-rule `forwardTo` action, e.g. a bookkeeping
    /// or Hubdoc-style inbox). Unlike `forward`, there is no category gate: the
    /// entire message goes, attachments or not.
    func forwardWholeMessage(message: MailMessage, to address: String, includeBodyPDF: Bool = true) async -> Outcome {
        var outcome = Outcome()
        let target = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !Self.placeholderTokens.contains(target), MailPoller.isValidEmailAddress(target) else {
            outcome.errors.append("Forward address not configured or invalid — check Settings → Rules. No forward sent.")
            await ActivityLog.shared.record(
                "Rule forward refused — address invalid/placeholder/empty",
                kind: .silo,
                level: .warn,
                messageID: message.id
            )
            return outcome
        }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Postmark-forward-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let savedPaths = await saveAttachments(of: message, into: folder, outcome: &outcome)

        var attachFiles: [(String, String)] = []
        for att in message.attachments {
            if let path = savedPaths[att.name] {
                attachFiles.append((path, att.name))
            } else {
                outcome.errors.append("attachment not saved on disk: \(att.name)")
            }
        }

        // Best-effort body PDF — receipts that are HTML-in-body now forward
        // usefully instead of arriving at the destination as a bare stub.
        if includeBodyPDF, !(message.bodyPart?.isEmpty ?? true) {
            if let bodyPDF = await renderBodyPDF(of: message, into: folder, outcome: &outcome) {
                attachFiles.append((bodyPDF.path, bodyPDF.filename))
            }
        }

        // Never send an empty shell. A receipt forward with zero attachments is
        // a useless body-only stub (the reported "no content / no attachments"
        // spam). Skip whenever nothing was saved to disk — attachments, or the
        // rendered body PDF — regardless of whether the message reported
        // attachments, since attachment data can fail to resolve even when the
        // MIME source listed filenames.
        guard !attachFiles.isEmpty else {
            outcome.errors.append("0 attachment(s) and no body PDF saved on disk — receipt forward skipped, no empty message sent")
            await ActivityLog.shared.record(
                "Forward skipped — 0 attachment(s) saved (no empty message sent)",
                kind: .silo,
                level: .warn,
                messageID: message.id
            )
            try? FileManager.default.removeItem(at: folder)
            return outcome
        }

        let subject = "Receipt — \(message.subject)"
        let body = "Auto-forwarded by Postmark. Original sender: \(message.sender)."
        do {
            let r = try await runner.run(
                MailScripts.forwardAttachments(to: target, subject: subject, body: body, attachments: attachFiles)
            )
            outcome.sent = (r == "SENDOK")
            if r != "SENDOK" {
                outcome.errors.append("forward: \(r)")
                await ActivityLog.shared.record("Forward failed: \(r)", kind: .silo, level: .error, messageID: message.id)
            } else {
                await ActivityLog.shared.record(
                    "Forwarded message + \(attachFiles.count) attachment(s) to \(target)",
                    kind: .silo,
                    messageID: message.id
                )
            }
        } catch {
            outcome.errors.append("forward: \(error.localizedDescription)")
            await ActivityLog.shared.record("Forward error: \(error.localizedDescription)", kind: .silo, level: .error, messageID: message.id)
        }

        try? FileManager.default.removeItem(at: folder)
        return outcome
    }

    /// Sanitize an untrusted MIME attachment filename before writing to disk:
    /// strips NUL/control bytes, replaces path separators, drops leading dots
    /// (neutralizing `.`, `..`, and dotfiles), rejects empty names, and caps
    /// length to 200 UTF-8 bytes while preserving the extension.
    static func sanitizeAttachmentFilename(_ raw: String) -> String? {
        // Drop C0/C1 controls, plus bidi overrides/isolates and zero-width
        // marks that can disguise an extension (`invoice<U+202E>fdp.exe`).
        let stripped = String(raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v < 0x20 || (0x7F...0x9F).contains(v) { return false }
            if (0x200B...0x200F).contains(v) || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
            if v == 0xFEFF || v == 0x061C { return false }
            return true
        })
        let noSeps = String(stripped.map { $0 == "/" || $0 == ":" || $0 == "\\" ? "_" : $0 })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let noLeadingDots = String(noSeps.drop(while: { $0 == "." }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !noLeadingDots.isEmpty,
              noLeadingDots != ".",
              noLeadingDots != "..",
              noLeadingDots.contains(where: { $0 != "_" && $0 != "." })
        else { return nil }

        let maxBytes = 200
        if noLeadingDots.utf8.count <= maxBytes {
            return noLeadingDots
        }
        let ns = noLeadingDots as NSString
        let ext = ns.pathExtension
        let suffix = (!ext.isEmpty && ext.utf8.count <= 20) ? ".\(ext)" : ""
        let stemBudget = max(1, maxBytes - suffix.utf8.count)
        let stem = ns.deletingPathExtension
        var truncated = ""
        for ch in stem {
            let next = truncated + String(ch)
            if next.utf8.count > stemBudget { break }
            truncated = next
        }
        let result = (truncated.isEmpty ? "attachment" : truncated) + suffix
        return result
    }

    /// Write every attachment's decoded bytes into `folder`; returns a map of
    /// filename → saved path for the ones that landed on disk. Attachments
    /// whose bytes were never resolved (missing data) append an error, which
    /// preserves the skip-guard semantics in the callers: an unresolvable
    /// attachment still prevents an empty forward.
    private func saveAttachments(of message: MailMessage, into folder: URL, outcome: inout Outcome) async -> [String: String] {
        var savedPaths: [String: String] = [:]
        let canonicalFolderPrefix = folder.standardizedFileURL.path + "/"

        for att in message.attachments {
            guard let data = att.data, !data.isEmpty else {
                outcome.errors.append("attachment data missing: \(att.name)")
                continue
            }
            guard let baseSafeName = Self.sanitizeAttachmentFilename(att.name) else {
                outcome.errors.append("attachment filename rejected: \(att.name)")
                continue
            }

            // Deduplicate colliding sanitized filenames inside `folder`.
            var candidate = baseSafeName
            var dest = folder.appendingPathComponent(candidate)
            var suffix = 2
            while FileManager.default.fileExists(atPath: dest.path) {
                let ns = baseSafeName as NSString
                let ext = ns.pathExtension
                let stem = ns.deletingPathExtension
                candidate = ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
                dest = folder.appendingPathComponent(candidate)
                suffix += 1
            }

            guard dest.standardizedFileURL.path.hasPrefix(canonicalFolderPrefix) else {
                outcome.errors.append("attachment path escaped staging folder: \(att.name)")
                continue
            }

            do {
                try data.write(to: dest)
                savedPaths[att.name] = dest.path
            } catch {
                outcome.errors.append("attachment write failed: \(att.name): \(error.localizedDescription)")
            }
        }
        await ActivityLog.shared.record("Saved \(savedPaths.count) attachment\(savedPaths.count == 1 ? "" : "s") for forward", kind: .silo, messageID: message.id)
        return savedPaths
    }

    /// Render the message's original body to a PDF in `folder` (best-effort, see
    /// `BodyPDFRenderer` for the reliability policy). Returns the saved path and
    /// the filename used; on failure appends a non-fatal error to `outcome` and
    /// returns nil so the real attachments still go out.
    ///
    /// The filename is `message-body.pdf` unless a real attachment already took
    /// that name (Silo files per-email shoot-date folders, so a plain txt or
    /// other doc could collide) — then it is `message-body-N.pdf`. Silo's
    /// content-hash dedup means re-indexing the same body always converges on
    /// one row regardless of which suffix was used.
    private func renderBodyPDF(of message: MailMessage, into folder: URL, outcome: inout Outcome) async -> (path: String, filename: String)? {
        do {
            guard let bodyPart = message.bodyPart, !bodyPart.isEmpty else { return nil }
            let pdfData = try await BodyPDFRenderer.render(body: bodyPart)
            var name = "message-body.pdf"
            var dest = folder.appendingPathComponent(name)
            var suffix = 2
            while FileManager.default.fileExists(atPath: dest.path) {
                name = "message-body-\(suffix).pdf"
                dest = folder.appendingPathComponent(name)
                suffix += 1
            }
            try pdfData.write(to: dest)
            let kib = pdfData.count / 1024
            await ActivityLog.shared.record("Attached body PDF (\(kib) KiB)", kind: .silo, messageID: message.id)
            return (dest.path, name)
        } catch {
            outcome.errors.append("body PDF render failed (\(error.localizedDescription)) — forwarded attachments only")
            await ActivityLog.shared.record(
                "Body PDF render failed (\(error.localizedDescription)) — forwarded attachments only",
                kind: .silo,
                level: .warn,
                messageID: message.id
            )
            return nil
        }
    }
}
