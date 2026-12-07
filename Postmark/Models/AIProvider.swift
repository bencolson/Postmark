import Foundation

enum AIProvider: String, CaseIterable, Codable, Identifiable {
    case openrouter
    case openai
    case anthropic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openrouter: return "OpenRouter"
        case .openai:     return "OpenAI"
        case .anthropic:  return "Anthropic"
        }
    }

    var defaultModel: String {
        switch self {
        case .openrouter: return "mistralai/mistral-nemo"
        case .openai:     return "gpt-4.1-mini"
        case .anthropic:  return "claude-sonnet-4-20250514"
        }
    }

    var apiKeyPlaceholder: String {
        switch self {
        case .openrouter: return "sk-or-…"
        case .openai:     return "sk-…"
        case .anthropic:  return "sk-ant-…"
        }
    }
}
