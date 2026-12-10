import Foundation

/// Static AppleScript handlers for Mail operations. Every function returns an
/// `AppleScriptInvocation` whose source code is a compile-time constant; all
/// runtime values (email headers, subjects, bodies, file paths, etc.) are
/// delivered out-of-band as typed Apple Event descriptors, eliminating dynamic
/// script-source interpolation.
enum MailScripts {
    private static let fsString: String = String(Character(UnicodeScalar(UInt8(31))))
    private static let rsString: String = String(Character(UnicodeScalar(UInt8(30))))

    // MARK: - Static AppleScript sources

    private static let listInboxSource = """
    on list_inbox(daysWindow, unreadOnly)
        set fs to character id 31
        set rs to character id 30
        set cutoff to (current date) - (daysWindow * 86400)
        set out to ""
        tell application "Mail"
            set msgs to {}
            try
                if unreadOnly then
                    set msgs to (every message of inbox whose read status = false and date received >= cutoff)
                else
                    set msgs to (every message of inbox whose date received >= cutoff)
                end if
            end try
            repeat with i from 1 to length of msgs
                set m to item i of msgs
                set mid to ""
                try
                    set mid to message id of m
                end try
                set sm to ""
                try
                    set sm to sender of m
                end try
                set subj to ""
                try
                    set subj to subject of m
                end try
                set mb to ""
                try
                    set mb to name of mailbox of m
                end try
                set ep to 0
                try
                    set ep to (date received of m) - (date "1 January 1970")
                end try
                set atts to ""
                try
                    set attList to {}
                    tell m
                        repeat with a in (every attachment of m)
                            set an to ""
                            set asz to 0
                            try
                                set an to name of a
                                set asz to size of a
                            end try
                            set end of attList to (an & "=" & asz)
                        end repeat
                    end tell
                    set oldTID to AppleScript's text item delimiters
                    set AppleScript's text item delimiters to ";"
                    set atts to (attList as string)
                    set AppleScript's text item delimiters to oldTID
                on error
                    set atts to ""
                end try
                set out to out & my sanitize(mid) & fs & my sanitize(sm) & fs & my sanitize(subj) & fs & ep & fs & my sanitize(mb) & fs & atts & rs
            end repeat
        end tell
        return out
    end list_inbox

    on sanitize(s)
        set s to s as string
        set s to my replaceText(s, character id 30, " ")
        set s to my replaceText(s, character id 31, " ")
        set s to my replaceText(s, character id 10, " ")
        set s to my replaceText(s, character id 13, " ")
        return s
    end sanitize

    on replaceText(theText, oldItem, newItem)
        set {tempText, theOutput} to {"", ""}
        set {oldItem, newItem, theOutput} to {oldItem, newItem, theOutput}
        set curDelim to AppleScript's text item delimiters
        set AppleScript's text item delimiters to oldItem
        set theItems to every text item of theText
        set AppleScript's text item delimiters to newItem
        set theOutput to theItems as string
        set AppleScript's text item delimiters to curDelim
        return theOutput
    end replaceText
    """

    private static let messageBodySource = """
    on message_body(mid)
        tell application "Mail"
            try
                set m to first message of inbox whose message id = mid
                return (content of m) as string
            on error
                return ""
            end try
        end tell
    end message_body
    """

    private static let markReadSource = """
    on mark_read(mid)
        tell application "Mail"
            set foundMsg to missing value
            try
                set foundMsg to first message of inbox whose message id = mid
            end try
            if foundMsg is missing value then
                repeat with a in every account
                    repeat with mb in every mailbox of a
                        try
                            set foundMsg to first message of mb whose message id = mid
                            exit repeat
                        end try
                    end repeat
                    if foundMsg is not missing value then
                        exit repeat
                    end if
                end repeat
            end if
            if foundMsg is not missing value then
                set read status of foundMsg to true
                return "OK"
            end if
            return "NOTFOUND"
        end tell
    end mark_read
    """

    private static let moveMessageSource = """
    on move_message(mid, mbName)
        tell application "Mail"
            try
                set m to first message of inbox whose message id = mid
            on error
                return "NOTFOUND"
            end try
            try
                set targetAccount to account of mailbox of m
                move m to mailbox mbName of targetAccount
                return "OK"
            on error
                try
                    make new mailbox at end of mailboxes of targetAccount with properties {name: mbName}
                    move m to mailbox mbName of targetAccount
                    return "OK"
                on error
                    return "NOMB"
                end try
            end try
        end tell
    end move_message
    """

    private static let messageSourceScript = """
    on message_source(mid)
        tell application "Mail"
            set foundMsg to missing value
            try
                set foundMsg to first message of inbox whose message id = mid
            end try
            if foundMsg is missing value then
                repeat with a in every account
                    repeat with mb in every mailbox of a
                        try
                            set foundMsg to first message of mb whose message id = mid
                            exit repeat
                        end try
                    end repeat
                    if foundMsg is not missing value then
                        exit repeat
                    end if
                end repeat
            end if
            if foundMsg is not missing value then
                try
                    return (source of foundMsg) as string
                on error
                    return ""
                end try
            end if
            return ""
        end tell
    end message_source
    """

    private static let forwardAttachmentsSource = """
    on forward_attachments(recipientAddr, msgSubject, msgBody, attachmentPaths)
        tell application "Mail"
            set outMsg to make new outgoing message with properties {subject:msgSubject, content:msgBody, visible:false}
            tell outMsg
                make new to recipient with properties {address:recipientAddr}
                repeat with p in attachmentPaths
                    make new attachment with properties {file name:POSIX file (p as text)} at after the last paragraph of content
                end repeat
                send outMsg
                return "SENDOK"
            end tell
        end tell
    end forward_attachments
    """

    private static let createDraftSource = """
    on create_draft(recipientAddr, msgSubject, msgBody)
        tell application "Mail"
            set outMsg to make new outgoing message with properties {subject:msgSubject, content:msgBody, visible:true}
            tell outMsg
                make new to recipient with properties {address:recipientAddr}
                activate
            end tell
        end tell
        return "DRAFT_OPENED"
    end create_draft
    """

    // MARK: - Invocations

    /// List inbox messages received within the last `daysWindow` days. When
    /// `unreadOnly` is true (default), read messages are excluded.
    /// Returns records delimited by char(30); fields by char(31), in this order:
    /// messageID, sender, subject, unixEpoch, mailbox, attachments("name=size;...")
    /// No body is fetched here — `messageBody(id:)` does that lazily.
    static func listInbox(daysWindow: Int, unreadOnly: Bool = true) -> AppleScriptInvocation {
        AppleScriptInvocation(
            source: listInboxSource,
            handler: "list_inbox",
            arguments: [
                .int(Int32(clamping: max(0, daysWindow))),
                .bool(unreadOnly),
            ]
        )
    }

    /// Fetch the rendered body (`content`) of a message by Message-ID.
    static func messageBody(messageID: String) -> AppleScriptInvocation {
        AppleScriptInvocation(
            source: messageBodySource,
            handler: "message_body",
            arguments: [.string(sanitizeSingleLine(messageID))]
        )
    }

    /// Mark a message read by Message-ID.
    ///
    /// The inbox is consulted first, then every mailbox of every account. This
    /// matters because CategoryExecutor moves a message before marking it read —
    /// once filed (e.g. to "Receipts") it is no longer found via `inbox`, and a
    /// inbox-only lookup would return NOTFOUND, silently leaving the message
    /// unread in its destination mailbox.
    static func markRead(messageID: String) -> AppleScriptInvocation {
        AppleScriptInvocation(
            source: markReadSource,
            handler: "mark_read",
            arguments: [.string(sanitizeSingleLine(messageID))]
        )
    }

    /// Move a message to a mailbox (created if missing).
    ///
    /// Resolves the destination inside the source message's own account so a
    /// bare `mailbox mbName` lookup never silently moves into an "On My Mac"
    /// folder of the same name.
    static func moveMessage(messageID: String, to mailboxName: String) -> AppleScriptInvocation {
        AppleScriptInvocation(
            source: moveMessageSource,
            handler: "move_message",
            arguments: [
                .string(sanitizeSingleLine(messageID)),
                .string(sanitizeSingleLine(mailboxName)),
            ]
        )
    }

    /// Fetch the full raw RFC822 source of a message by Message-ID. Like
    /// `markRead`, the message is looked up in the inbox first, then in every
    /// mailbox of every account — a rule may have moved it before the forward
    /// runs. `source` is what MIMEParser walks: Mail's `every attachment`
    /// element errors -1728 for every message on macOS 26.6.2, so attachment
    /// enumeration cannot be trusted.
    static func messageSource(messageID: String) -> AppleScriptInvocation {
        AppleScriptInvocation(
            source: messageSourceScript,
            handler: "message_source",
            arguments: [.string(sanitizeSingleLine(messageID))]
        )
    }

    /// Build an outgoing message, attach files, and send it. `attachments` is an
    /// array of (posixPath, filename) pairs.
    static func forwardAttachments(
        to recipient: String, subject: String, body: String, attachments: [(String, String)]
    ) -> AppleScriptInvocation {
        AppleScriptInvocation(
            source: forwardAttachmentsSource,
            handler: "forward_attachments",
            arguments: [
                .string(sanitizeSingleLine(recipient)),
                .string(sanitizeSingleLine(subject)),
                .string(sanitizeMultiline(body)),
                .stringList(attachments.map { sanitizeSingleLine($0.0) }),
            ]
        )
    }

    /// Open a compose window pre-filled and addressed (NOT sent) for a draft reply.
    static func createDraft(to recipient: String, subject: String, body: String) -> AppleScriptInvocation {
        AppleScriptInvocation(
            source: createDraftSource,
            handler: "create_draft",
            arguments: [
                .string(sanitizeSingleLine(recipient)),
                .string(sanitizeSingleLine(subject)),
                .string(sanitizeMultiline(body)),
            ]
        )
    }

    // MARK: - Parameter sanitization

    /// Strip NUL, C0 controls, and line separators from single-line fields
    /// (headers, recipients, subjects, mailbox names, file paths).
    static func sanitizeSingleLine(_ s: String) -> String {
        var out = sanitizeMultiline(s)
        out = out.replacingOccurrences(of: fsString, with: " ")
        out = out.replacingOccurrences(of: rsString, with: " ")
        out = out.replacingOccurrences(of: "\r", with: " ")
        out = out.replacingOccurrences(of: "\n", with: " ")
        out = out.replacingOccurrences(of: "\u{2028}", with: " ")
        out = out.replacingOccurrences(of: "\u{2029}", with: " ")
        out = out.replacingOccurrences(of: "\u{0085}", with: " ")
        return out
    }

    /// Strip NUL and unsafe C0 control bytes while preserving normal tabs and
    /// newlines in message bodies.
    static func sanitizeMultiline(_ s: String) -> String {
        String(s.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D { return true }
            return v >= 0x20 && v != 0x7F
        })
    }
}
