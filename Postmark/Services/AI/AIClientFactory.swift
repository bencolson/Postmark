import Foundation

/// The provider and model configuration the classifier uses, read from
/// `PostmarkRules.json`'s `provider` block and editable in Settings → Providers.
struct ProviderSpec: Codable, Equatable {
    var type: String   // AIProvider.rawValue
    var model: String
    var baseURL: String?

    var provider: AIProvider {
        AIProvider(rawValue: type) ?? .openrouter
    }

    /// Canonical API base URL for OpenAI-compatible providers.
    var resolvedBaseURL: String {
        switch provider {
        case .openai:     return "https://api.openai.com/v1"
        case .openrouter: return "https://openrouter.ai/api/v1"
        case .anthropic:  return "https://api.anthropic.com/v1"
        }
    }
}

@MainActor
enum AIClientFactory {
    static func client(for spec: ProviderSpec, keychain: KeychainService) throws -> AIClient {
        let model = spec.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = model.isEmpty ? spec.provider.defaultModel : model

        switch spec.provider {
        case .openrouter:
            let key = try requiredKey(for: .openrouter, keychain: keychain)
            return OpenAIClient(baseURL: spec.resolvedBaseURL, apiKey: key, model: resolvedModel, provider: .openrouter)
        case .openai:
            let key = try requiredKey(for: .openai, keychain: keychain)
            return OpenAIClient(baseURL: spec.resolvedBaseURL, apiKey: key, model: resolvedModel, provider: .openai)
        case .anthropic:
            let key = try requiredKey(for: .anthropic, keychain: keychain)
            return AnthropicClient(apiKey: key, model: resolvedModel)
        }
    }

    private static func requiredKey(for provider: AIProvider, keychain: KeychainService) throws -> String {
        guard let key = keychain.getKey(for: provider), !key.isEmpty else {
            throw AIClientError.missingAPIKey(provider.displayName)
        }
        return key
    }
}
