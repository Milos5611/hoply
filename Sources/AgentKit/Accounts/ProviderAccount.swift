import Foundation

public struct ProviderAccount: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var provider: AccountProvider
    public var name: String

    public init(id: String = ProviderAccount.newID(), provider: AccountProvider, name: String = "") {
        self.id = ModelServer.cleanID(id) ?? Self.newID()
        self.provider = provider
        self.name = name
    }

    enum CodingKeys: String, CodingKey {
        case id, provider, name
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = container.lenient(String.self, .id).flatMap(ModelServer.cleanID) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "an account needs an id")
        }
        self.id = id
        provider = try container.decode(AccountProvider.self, forKey: .provider)
        name = container.lenient(String.self, .name) ?? ""
    }

    public static func newID() -> String { ModelServer.newID() }

    public func displayName(in accounts: [ProviderAccount]) -> String {
        let own = Self.trimmed(name)
        if !own.isEmpty { return own }
        let title = provider.displayName
        let unnamed = accounts.filter { $0.provider == provider && Self.trimmed($0.name).isEmpty }
        let taken = Set(accounts.map { Self.trimmed($0.name) })
        if unnamed.count <= 1, !taken.contains(title) { return title }
        let position = unnamed.firstIndex { $0.id == id } ?? unnamed.count
        var number = 0
        for _ in 0...position {
            repeat { number += 1 } while taken.contains("\(title) \(number)")
        }
        return "\(title) \(number)"
    }

    private static func trimmed(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
