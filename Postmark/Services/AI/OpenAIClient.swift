import Foundation

/// OpenAI-compatible chat completions client. Covers OpenAI and OpenRouter —
/// both speak the standard `/v1/chat/completions` SSE shape.
final class OpenAIClient: AIClient {
    let provider: AIProvider
    private let baseURL: String
    private let apiKey: String
    private let model: String
    private let session: URLSession

    init(
        baseURL: String,
        apiKey: String = "",
        model: String,
        provider: AIProvider = .openai,
        session: URLSession = .shared
    ) {
        self.session = session
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.apiKey = apiKey
        self.model = model
        self.provider = provider
    }

    func stream(
        systemPrompt: String,
        userMessage: String,
        options: AICompletionOptions = .default
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // Tolerate base URLs with or without a trailing `/v1`
                    // (e.g. "http://localhost:4000" vs "http://host:4000/v1").
                    let normalizedBase = baseURL.hasSuffix("/v1") ? baseURL : "\(baseURL)/v1"
                    guard let url = URL(string: "\(normalizedBase)/chat/completions") else {
                        throw AIClientError.requestFailed("Invalid base URL: \(self.baseURL)")
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
                    request.setValue("application/json", forHTTPHeaderField: "content-type")
                    var messages: [[String: Any]] = []
                    if !systemPrompt.isEmpty {
                        messages.append(["role": "system", "content": systemPrompt])
                    }
                    messages.append(["role": "user", "content": userMessage])
                    var body: [String: Any] = [
                        "model": model,
                        "stream": true,
                        "messages": messages,
                    ]
                    body[Self.maxTokensKey(for: provider)] = options.maxTokens
                    if let temperature = options.temperature, Self.acceptsTemperature(model: model) {
                        body["temperature"] = temperature
                    }
                    request.httpBody = try JSONSerialization.data(withJSONObject: body)

                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw AIClientError.requestFailed("No HTTP response")
                    }
                    guard http.statusCode == 200 else {
                        var errorBody = ""
                        for try await line in bytes.lines { errorBody += line + "\n" }
                        throw AIClientError.requestFailed("HTTP \(http.statusCode): \(errorBody)")
                    }

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        switch OpenAICompatibleStream.parse(line: line) {
                        case .delta(let text): continuation.yield(text)
                        case .done: continuation.finish(); return
                        case .none: continue
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// OpenAI's own API rejects `max_tokens` on reasoning models (o-series,
    /// gpt-5) and accepts `max_completion_tokens` on every current model.
    /// OpenRouter and other OpenAI-compatible servers (LiteLLM, local MLX)
    /// still expect `max_tokens`.
    static func maxTokensKey(for provider: AIProvider) -> String {
        provider == .openai ? "max_completion_tokens" : "max_tokens"
    }

    /// OpenAI reasoning models only accept the default temperature and return
    /// HTTP 400 for any other value, so it is omitted for them. Matches bare
    /// and OpenRouter-style (`openai/…`) model IDs.
    static func acceptsTemperature(model: String) -> Bool {
        var id = model.lowercased()
        if let slash = id.lastIndex(of: "/") { id = String(id[id.index(after: slash)...]) }
        let reasoningPrefixes = ["o1", "o3", "o4", "gpt-5"]
        return !reasoningPrefixes.contains { id == $0 || id.hasPrefix($0 + "-") || id.hasPrefix($0 + ".") }
    }
}
