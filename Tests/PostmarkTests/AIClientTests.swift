import XCTest
@testable import Postmark

final class SSEParsingTests: XCTestCase {
    func testOpenAICompatibleStream() {
        if case .delta(let t)? = OpenAICompatibleStream.parse(line: #"data: {"choices":[{"delta":{"content":"Hi"}}]}"#) {
            XCTAssertEqual(t, "Hi")
        } else { XCTFail("expected delta") }
        if case .done? = OpenAICompatibleStream.parse(line: "data: [DONE]") {} else { XCTFail("expected done") }
        XCTAssertNil(OpenAICompatibleStream.parse(line: ": keep-alive"))
        XCTAssertNil(OpenAICompatibleStream.parse(line: #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#))
        XCTAssertNil(OpenAICompatibleStream.parse(line: "data: not json"))
    }

    func testAnthropicSSE() {
        XCTAssertEqual(AnthropicSSE.parse(line: #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}"#), ["Hi"])
        XCTAssertNil(AnthropicSSE.parse(line: #"data: {"type":"message_start"}"#))
        XCTAssertNil(AnthropicSSE.parse(line: "event: ping"))
    }
}

final class OpenAIClientTests: XCTestCase {
    private let sse = """
    data: {"choices":[{"delta":{"content":"le"}}]}

    data: {"choices":[{"delta":{"content":"ad"}}]}

    data: [DONE]

    """

    func testRequestShapeAndStreamAssembly() async throws {
        let session = StubURLProtocol.session(reply: .init(body: sse))
        let client = OpenAIClient(baseURL: "https://openrouter.ai/api/v1/", apiKey: "sk-test", model: "mistral", provider: .openrouter, session: session)
        let text = try await client.complete(systemPrompt: "SYS", userMessage: "USER", options: .init(maxTokens: 32, temperature: 0))
        XCTAssertEqual(text, "lead")

        let req = try XCTUnwrap(StubURLProtocol.captured.last)
        XCTAssertEqual(req.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let json = try XCTUnwrap(StubURLProtocol.lastJSON)
        XCTAssertEqual(json["max_tokens"] as? Int, 32)
        XCTAssertNil(json["max_completion_tokens"])
        XCTAssertEqual(json["temperature"] as? Double, 0)
        XCTAssertEqual(json["stream"] as? Bool, true)
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [["role": "system", "content": "SYS"], ["role": "user", "content": "USER"]])
    }

    func testOpenAIUsesMaxCompletionTokensAndDropsTemperatureForReasoningModels() async throws {
        let session = StubURLProtocol.session(reply: .init(body: sse))
        let client = OpenAIClient(baseURL: "https://api.openai.com/v1", apiKey: "k", model: "gpt-5-mini", provider: .openai, session: session)
        _ = try await client.complete(systemPrompt: "", userMessage: "U", options: .init(maxTokens: 64, temperature: 0))
        let json = try XCTUnwrap(StubURLProtocol.lastJSON)
        XCTAssertEqual(json["max_completion_tokens"] as? Int, 64)
        XCTAssertNil(json["max_tokens"])
        XCTAssertNil(json["temperature"])
        XCTAssertEqual((json["messages"] as? [[String: String]])?.count, 1, "empty system prompt is omitted")
    }

    func testBaseURLWithoutV1AndNoKey() async throws {
        let session = StubURLProtocol.session(reply: .init(body: sse))
        let client = OpenAIClient(baseURL: "http://localhost:4000", model: "glimmer", provider: .openrouter, session: session)
        _ = try await client.complete(systemPrompt: "", userMessage: "U")
        let req = try XCTUnwrap(StubURLProtocol.captured.last)
        XCTAssertEqual(req.url?.absoluteString, "http://localhost:4000/v1/chat/completions")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(StubURLProtocol.lastJSON?["max_tokens"] as? Int, 1024, "default cap always sent")
    }

    func testHTTPErrorSurfacesBody() async {
        let session = StubURLProtocol.session(reply: .init(status: 429, body: "rate limited"))
        let client = OpenAIClient(baseURL: "https://x/v1", apiKey: "k", model: "m", provider: .openrouter, session: session)
        do {
            _ = try await client.complete(systemPrompt: "", userMessage: "U")
            XCTFail("expected error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("429"))
            XCTAssertTrue(error.localizedDescription.contains("rate limited"))
        }
    }
}

final class AnthropicClientTests: XCTestCase {
    func testRequestShapeAndStreamAssembly() async throws {
        let sse = """
        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"rec"}}

        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"eipt"}}

        data: {"type":"message_stop"}

        """
        let session = StubURLProtocol.session(reply: .init(body: sse))
        let client = AnthropicClient(apiKey: "ak", model: "claude-test", session: session)
        let text = try await client.complete(systemPrompt: "SYS", userMessage: "USER", options: .init(maxTokens: 32, temperature: 0))
        XCTAssertEqual(text, "receipt")

        let req = try XCTUnwrap(StubURLProtocol.captured.last)
        XCTAssertEqual(req.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-api-key"), "ak")
        XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let json = try XCTUnwrap(StubURLProtocol.lastJSON)
        XCTAssertEqual(json["system"] as? String, "SYS")
        XCTAssertEqual(json["max_tokens"] as? Int, 32)
        XCTAssertEqual(json["temperature"] as? Double, 0)
        XCTAssertEqual(json["model"] as? String, "claude-test")
    }

    func testEmptySystemPromptOmittedAndDefaultCap() async throws {
        let session = StubURLProtocol.session(reply: .init(body: ""))
        _ = try await AnthropicClient(apiKey: "ak", model: "m", session: session).complete(systemPrompt: "", userMessage: "U")
        let json = try XCTUnwrap(StubURLProtocol.lastJSON)
        XCTAssertNil(json["system"])
        XCTAssertNil(json["temperature"])
        XCTAssertEqual(json["max_tokens"] as? Int, 1024)
    }
}

@MainActor
final class AIClientFactoryTests: XCTestCase {
    func testMissingKeyThrows() {
        XCTAssertThrowsError(try AIClientFactory.client(for: ProviderSpec(type: "openrouter", model: "m"), keychain: InMemoryKeyStore())) { error in
            XCTAssertEqual(error as? AIClientError, .missingAPIKey("OpenRouter"))
        }
    }

    func testBuildsClientPerProvider() throws {
        let keys = InMemoryKeyStore(providers: [.openrouter: "a", .openai: "b", .anthropic: "c"])
        XCTAssertEqual(try AIClientFactory.client(for: ProviderSpec(type: "openrouter", model: " "), keychain: keys).provider, .openrouter)
        XCTAssertEqual(try AIClientFactory.client(for: ProviderSpec(type: "openai", model: "x"), keychain: keys).provider, .openai)
        XCTAssertTrue(try AIClientFactory.client(for: ProviderSpec(type: "anthropic", model: "x"), keychain: keys) is AnthropicClient)
    }
}
