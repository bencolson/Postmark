import Foundation
@testable import Postmark

final class InMemoryKeyStore: KeyStore {
    var labels: [String: String] = [:]
    var providers: [AIProvider: String] = [:]

    init(labels: [String: String] = [:], providers: [AIProvider: String] = [:]) {
        self.labels = labels
        self.providers = providers
    }

    func getKey(label: String) -> String? { labels[label] }
    func getKey(for provider: AIProvider) -> String? { providers[provider] }
}

@MainActor
final class FakeNotifier: TriageNotifying {
    var quietHours: [QuietHours?] = []
    var posted: [[String]] = []

    func setQuietHours(_ qh: QuietHours?) { quietHours.append(qh) }
    func postErrors(_ errors: [String], title: String?) { posted.append(errors) }
}

/// Captures outgoing HTTP requests (including the streamed body) and replies
/// with a canned status and SSE payload. Use `StubURLProtocol.session()`.
final class StubURLProtocol: URLProtocol {
    struct Reply {
        var status: Int = 200
        var body: String
    }

    nonisolated(unsafe) static var reply = Reply(body: "")
    nonisolated(unsafe) static var captured: [URLRequest] = []
    nonisolated(unsafe) static var capturedBodies: [Data] = []
    private static let lock = NSLock()

    static func session(reply: Reply) -> URLSession {
        lock.withLock {
            self.reply = reply
            captured = []
            capturedBodies = []
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    static var lastJSON: [String: Any]? {
        lock.withLock { capturedBodies.last }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
            stream.close()
        }
        let reply = Self.lock.withLock {
            Self.captured.append(request)
            Self.capturedBodies.append(body)
            return Self.reply
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A fresh temp directory per test, removed on teardown.
final class TempDir {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PostmarkTest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    deinit { try? FileManager.default.removeItem(at: url) }
}
