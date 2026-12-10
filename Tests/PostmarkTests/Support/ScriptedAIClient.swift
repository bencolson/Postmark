import Foundation
@testable import Postmark

/// AIClient that answers from a script and records every request, so tests can
/// assert on what was sent (system/user split, token caps) and steer outcomes.
final class ScriptedAIClient: AIClient, @unchecked Sendable {
    enum Kind: Equatable { case classify, attachments, bodyDoc, draft, other }

    struct Request {
        let systemPrompt: String
        let userMessage: String
        let options: AICompletionOptions
        var kind: Kind {
            if userMessage.hasPrefix("Classify the email below") { return .classify }
            if userMessage.hasPrefix("Classify each attachment") { return .attachments }
            if userMessage.hasPrefix("Classify whether the email body") { return .bodyDoc }
            if userMessage.hasPrefix("Draft a reply") { return .draft }
            return .other
        }
    }

    struct ScriptedError: Error, LocalizedError {
        var errorDescription: String? { "scripted provider failure" }
    }

    let provider: AIProvider = .openrouter
    private let lock = NSLock()
    private var _requests: [Request] = []
    private let respond: (Request) throws -> String

    init(respond: @escaping (Request) throws -> String) {
        self.respond = respond
    }

    /// Fixed answer per task; unscripted tasks throw.
    convenience init(_ answers: [Kind: String]) {
        self.init { request in
            guard let answer = answers[request.kind] else { throw ScriptedError() }
            return answer
        }
    }

    var requests: [Request] { lock.withLock { _requests } }

    func requests(_ kind: Kind) -> [Request] { requests.filter { $0.kind == kind } }

    func stream(systemPrompt: String, userMessage: String, options: AICompletionOptions) -> AsyncThrowingStream<String, Error> {
        let request = Request(systemPrompt: systemPrompt, userMessage: userMessage, options: options)
        lock.withLock { _requests.append(request) }
        return AsyncThrowingStream { continuation in
            do {
                let text = try respond(request)
                // Emit in small chunks to exercise stream assembly.
                var rest = Substring(text)
                while !rest.isEmpty {
                    continuation.yield(String(rest.prefix(7)))
                    rest = rest.dropFirst(7)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}
