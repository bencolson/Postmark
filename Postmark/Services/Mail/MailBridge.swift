import Foundation
import AppKit

/// Typed parameter passed to a static AppleScript handler via Apple Events
/// (`NSAppleEventDescriptor`) so untrusted email/LLM strings are never
/// interpolated into AppleScript source code.
enum AppleScriptArgument {
    case string(String)
    case int(Int32)
    case bool(Bool)
    case stringList([String])

    func makeDescriptor() -> NSAppleEventDescriptor {
        switch self {
        case .string(let s):
            return NSAppleEventDescriptor(string: Self.stripNUL(s))
        case .int(let n):
            return NSAppleEventDescriptor(int32: n)
        case .bool(let b):
            return NSAppleEventDescriptor(boolean: b)
        case .stringList(let items):
            let list = NSAppleEventDescriptor.list()
            for (idx, item) in items.enumerated() {
                list.insert(NSAppleEventDescriptor(string: Self.stripNUL(item)), at: idx + 1)
            }
            return list
        }
    }

    private static func stripNUL(_ s: String) -> String {
        s.replacingOccurrences(of: "\0", with: "")
    }
}

/// Static AppleScript source + handler name + typed Apple Event arguments.
struct AppleScriptInvocation {
    let source: String
    let handler: String
    let arguments: [AppleScriptArgument]
}

/// Runs Mail AppleScript. The app uses `LiveMailScriptRunner`; tests swap in a
/// fake Mail that records every invocation and returns scripted results.
protocol MailScriptRunning: Sendable {
    func isMailRunning() -> Bool
    func run(_ invocation: AppleScriptInvocation) async throws -> String
}

struct LiveMailScriptRunner: MailScriptRunning {
    func isMailRunning() -> Bool { MailBridge.isMailRunning() }
    func run(_ invocation: AppleScriptInvocation) async throws -> String {
        try await MailBridge.executeAppleScript(invocation)
    }
}

enum MailBridgeError: LocalizedError {
    case scriptFailed(String)
    case mailNotRunning
    case parseError(String)

    var errorDescription: String? {
        switch self {
        case .scriptFailed(let msg):
            return "AppleScript error: \(msg)"
        case .mailNotRunning:
            return "Mail is not running."
        case .parseError(let msg):
            return "Failed to parse Mail context: \(msg)"
        }
    }
}

final class MailBridge {
    static let shared = MailBridge()
    private init() {}

    // AppleScript subroutine event constants (from Carbon/OpenScripting):
    // kASAppleScriptSuite = 'ascr', kASSubroutineEvent = 'psbr',
    // keyASSubroutineName = 'snam', keyDirectObject = '----'.
    private static let kASAppleScriptSuite: AEEventClass = 0x61736372
    private static let kASSubroutineEvent: AEEventID = 0x70736272
    private static let keyASSubroutineName: AEKeyword = 0x736E616D
    private static let keyDirectObject: AEKeyword = 0x2D2D2D2D

    /// Execute a static AppleScript handler on a background queue, passing all
    /// arguments as typed Apple Event descriptors rather than interpolating
    /// strings into script source.
    ///
    /// A timeout guards against automation permission prompts: when the app has
    /// not been granted Automation (Apple Events) access to Mail, the first
    /// AppleScript call blocks indefinitely waiting on TCC. Failing fast with an
    /// actionable error keeps the daemon responsive and surfaces the fix in the
    /// Activity window. Exactly one resume path wins — if the deadline fires,
    /// the still-running script's result is discarded.
    static func executeAppleScript(_ invocation: AppleScriptInvocation, timeout: TimeInterval = 40) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            var finished = false
            let lock = NSLock()
            let finish: (Result<String, Error>) -> Void = { result in
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                continuation.resume(with: result)
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var error: NSDictionary?
                guard let script = NSAppleScript(source: invocation.source) else {
                    finish(.failure(MailBridgeError.scriptFailed("Failed to create script")))
                    return
                }
                guard script.compileAndReturnError(&error) else {
                    let message = error?[NSAppleScript.errorMessage] as? String ?? "Failed to compile AppleScript"
                    finish(.failure(MailBridgeError.scriptFailed(message)))
                    return
                }

                let event = makeSubroutineEvent(handler: invocation.handler, arguments: invocation.arguments)
                let result = script.executeAppleEvent(event, error: &error)
                if let error = error {
                    let message = error[NSAppleScript.errorMessage] as? String ?? "Unknown AppleScript error"
                    finish(.failure(MailBridgeError.scriptFailed(message)))
                } else {
                    finish(.success(result.stringValue ?? ""))
                }
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                finish(.failure(MailBridgeError.scriptFailed(
                    "Mail automation did not respond within \(Int(timeout))s — grant Postmark Automation access to Mail under System Settings → Privacy & Security → Automation"
                )))
            }
        }
    }

    private static func makeSubroutineEvent(handler: String, arguments: [AppleScriptArgument]) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: kASAppleScriptSuite,
            eventID: kASSubroutineEvent,
            targetDescriptor: NSAppleEventDescriptor.currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        // AppleScript normalizes unquoted subroutine names to lowercase.
        event.setParam(NSAppleEventDescriptor(string: handler.lowercased()), forKeyword: keyASSubroutineName)

        let paramList = NSAppleEventDescriptor.list()
        for (idx, arg) in arguments.enumerated() {
            paramList.insert(arg.makeDescriptor(), at: idx + 1)
        }
        event.setParam(paramList, forKeyword: keyDirectObject)
        return event
    }

    /// Fetch a message's full raw MIME source and recover its attachments from
    /// it. Mail's AppleScript attachment element errors -1728 for every message
    /// on macOS 26.6.2, so the poller's attachment list is always empty; `source
    /// of m` returns the whole RFC822 message and MIMEParser walks it instead.
    /// An empty source (message not found) yields no attachments.
    static func resolveAttachments(for messageID: String) async throws -> [MailAttachment] {
        try await resolveMessage(for: messageID).attachments
    }

    /// One `source of m` fetch, three results: the attachment list, the parsed
    /// MessageBody (for body→PDF rendering on forward), and top-level RFC822
    /// header flags (for bulk/auto-submitted forwarding guardrails). The source
    /// can be ~1.8 MB, so callers must never fetch it twice for the same
    /// message. An empty source yields empty attachments, empty body, and no flags.
    static func resolveMessage(
        for messageID: String,
        runner: MailScriptRunning = LiveMailScriptRunner()
    ) async throws -> (
        attachments: [MailAttachment],
        body: MIMEParser.MessageBody,
        headerFlags: MIMEParser.MessageHeaderFlags
    ) {
        let raw = try await runner.run(MailScripts.messageSource(messageID: messageID))
        return (
            MIMEParser.parse(source: raw),
            MIMEParser.body(source: raw),
            MIMEParser.headerFlags(source: raw)
        )
    }

    /// In-process Mail liveness probe — no AppleScript, no TCC automation to
    /// System Events. The old `tell application "System Events"` check
    /// intermittently failed with Apple Events errors ("Connection is invalid",
    /// "-609 Application isn't running") when System Events was flaky/denied,
    /// which surfaced as a raw script error instead of mailNotRunning.
    static func isMailRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
    }

    @MainActor
    static func activateMail() {
        if let mailApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").first {
            mailApp.activate()
        }
    }
}