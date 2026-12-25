import AgentKit
import Foundation

extension SecretStore {
    public func providerAccountKey(for accountID: String) throws -> String? {
        try secret(service: KeychainService.providerAccount, account: accountID)
    }

    public func setProviderAccountKey(_ key: String, for accountID: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try deleteProviderAccountKey(for: accountID)
            return
        }
        try setSecret(trimmed, service: KeychainService.providerAccount, account: accountID)
    }

    public func deleteProviderAccountKey(for accountID: String) throws {
        try deleteSecret(service: KeychainService.providerAccount, account: accountID)
    }
}
