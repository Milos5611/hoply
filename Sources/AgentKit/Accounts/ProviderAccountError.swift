import Foundation

public struct ProviderAccountError: Error, Equatable, Sendable, LocalizedError {
    public enum Kind: Equatable, Sendable {
        case keyRejected
        case unreachable(reason: String)
        case unreadable(detail: String?)
        case missingKey
        case keychainUnreadable
    }

    public var kind: Kind
    public var provider: AccountProvider

    public init(_ kind: Kind, provider: AccountProvider) {
        self.kind = kind
        self.provider = provider
    }

    // The server's own message is dropped on purpose: a refusal can echo part of the key.
    public init(_ error: RemoteError, provider: AccountProvider) {
        let kind: Kind
        switch error.kind {
        case .tokenRejected, .credentialsRejected, .authRequired, .invalidToken:
            kind = .keyRejected
        case .missingToken, .missingSecret:
            kind = .missingKey
        case .timedOut:
            kind = .unreachable(reason: "no answer in time")
        case .hostNotFound:
            kind = .unreachable(reason: "the host name couldn't be found")
        case .connectionRefused:
            kind = .unreachable(reason: "the connection was refused")
        case .tlsFailure(let reason), .transport(let reason):
            kind = .unreachable(reason: reason)
        case .insecureHTTPBlocked:
            kind = .unreachable(reason: "macOS blocked the connection")
        case .http(let status), .htmlPage(let status), .redirected(let status, _), .errorReply(let status, _),
             .accessRejected(let status):
            kind = status >= 500 ? .unreachable(reason: "HTTP \(status)") : .unreadable(detail: "HTTP \(status)")
        case .invalidURL, .invalidHeader, .accessRequired, .httpsRequired, .noModelServer:
            kind = .unreadable(detail: nil)
        }
        self.init(kind, provider: provider)
    }

    public var errorDescription: String? {
        let name = provider.displayName
        switch kind {
        case .keyRejected: return "\(name) rejected the key"
        case .unreachable(let reason): return "Can't reach \(name): \(Self.withoutFullStop(reason))"
        case .unreadable(let detail):
            return "\(name)'s answer couldn't be read" + (detail.map { " (\($0))" } ?? "")
        case .missingKey: return "No readable \(name) key in the Keychain; remove the account and add it again"
        case .keychainUnreadable: return "Couldn't read the \(name) key from the Keychain; unlock it and press Refresh"
        }
    }

    // The system's own descriptions end in one, and the card appends a sentence after the message.
    private static func withoutFullStop(_ reason: String) -> String {
        var text = Substring(reason)
        while let last = text.last, last == "." || last == "。" || last.isWhitespace { text.removeLast() }
        return String(text)
    }
}
