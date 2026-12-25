import Foundation

public enum AccountProvider: String, Codable, Sendable, CaseIterable, Identifiable {
    case openrouter
    case deepseek

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openrouter: return "OpenRouter"
        case .deepseek: return "DeepSeek"
        }
    }

    public var baseURL: String {
        switch self {
        case .openrouter: return "https://openrouter.ai"
        case .deepseek: return "https://api.deepseek.com"
        }
    }

    public var path: String {
        switch self {
        case .openrouter: return "/api/v1/key"
        case .deepseek: return "/user/balance"
        }
    }

    public var keyPageURL: URL {
        switch self {
        case .openrouter: return URL(string: "https://openrouter.ai/settings/keys")!
        case .deepseek: return URL(string: "https://platform.deepseek.com/api_keys")!
        }
    }

    public var endpoint: RemoteEndpoint { RemoteEndpoint(baseURL: baseURL, name: displayName)! }
}
