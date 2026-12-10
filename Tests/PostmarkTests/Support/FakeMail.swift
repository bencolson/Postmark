import Foundation
@testable import Postmark

/// Stand-in for Apple Mail. Records every AppleScript invocation (handler name
/// and decoded arguments) and answers with scripted results.
final class FakeMail: MailScriptRunning, @unchecked Sendable {
    struct Call: Equatable {
        let handler: String
        let args: [String]
        /// For `forward_attachments`: basenames of the files attached, captured
        /// at call time (the forwarder deletes its staging folder afterwards).
        let attachedFiles: [String]
    }

    private let lock = NSLock()
    private var _calls: [Call] = []

    var mailRunning = true
    /// RS/FS-delimited `list_inbox` payload.
    var inbox = ""
    /// Message-ID → rendered body (`message_body`).
    var bodies: [String: String] = [:]
    /// Message-ID → raw RFC822 source (`message_source`).
    var sources: [String: String] = [:]
    /// Per-handler result overrides, e.g. `["move_message": "NOTFOUND"]`.
    var results: [String: String] = [:]
    /// Handlers that throw instead of answering.
    var failing: Set<String> = []

    var calls: [Call] { lock.withLock { _calls } }

    func calls(_ handler: String) -> [Call] { calls.filter { $0.handler == handler } }

    /// Handlers that change mailbox state or send mail.
    static let mutatingHandlers: Set<String> = ["move_message", "mark_read", "forward_attachments", "create_draft"]

    var mutatingCalls: [Call] { calls.filter { Self.mutatingHandlers.contains($0.handler) } }

    func isMailRunning() -> Bool { mailRunning }

    func run(_ invocation: AppleScriptInvocation) async throws -> String {
        let args = invocation.arguments.flatMap(Self.strings)
        var attached: [String] = []
        if invocation.handler == "forward_attachments",
           case .stringList(let paths)? = invocation.arguments.last {
            attached = paths.map { ($0 as NSString).lastPathComponent }
            for path in paths where !FileManager.default.fileExists(atPath: path) {
                attached.append("MISSING:\(path)")
            }
        }
        lock.withLock { _calls.append(Call(handler: invocation.handler, args: args, attachedFiles: attached)) }

        if failing.contains(invocation.handler) {
            throw MailBridgeError.scriptFailed("scripted failure: \(invocation.handler)")
        }
        if let override = results[invocation.handler] { return override }
        switch invocation.handler {
        case "list_inbox": return inbox
        case "message_body": return bodies[args.first ?? ""] ?? ""
        case "message_source": return sources[args.first ?? ""] ?? ""
        case "move_message", "mark_read": return "OK"
        case "forward_attachments": return "SENDOK"
        case "create_draft": return "DRAFT_OPENED"
        default: return ""
        }
    }

    private static func strings(_ arg: AppleScriptArgument) -> [String] {
        switch arg {
        case .string(let s): return [s]
        case .int(let n): return [String(n)]
        case .bool(let b): return [String(b)]
        case .stringList(let list): return list
        }
    }
}

extension FakeMail {
    static let fs = "\u{1F}"
    static let rs = "\u{1E}"

    /// One `list_inbox` record in the exact shape the AppleScript emits.
    static func record(
        id: String,
        sender: String,
        subject: String,
        date: Date = Date(timeIntervalSince1970: 1_800_000_000),
        mailbox: String = "INBOX",
        attachments: String = ""
    ) -> String {
        [id, sender, subject, String(Int(date.timeIntervalSince1970)), mailbox, attachments].joined(separator: fs)
    }

    static func inbox(_ records: String...) -> String {
        records.joined(separator: rs) + (records.isEmpty ? "" : rs)
    }
}
