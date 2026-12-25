import AgentKit
import Foundation

public actor ProviderAccountClient {
    private let secretStore: any SecretStore
    private let session: URLSession

    public init(secrets: any SecretStore = Keychain(), configuration: URLSessionConfiguration = .ephemeral) {
        secretStore = secrets
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    // MARK: - Keys

    public func saveKey(_ key: String, for accountID: String) throws {
        try secretStore.setProviderAccountKey(key, for: accountID)
    }

    public func deleteKey(for accountID: String) throws {
        try secretStore.deleteProviderAccountKey(for: accountID)
    }

    // MARK: - Reading

    public func read(_ account: ProviderAccount,
                     timeout: TimeInterval = 10) async -> Result<AccountReading, ProviderAccountError> {
        let stored: String?
        do {
            stored = try secretStore.providerAccountKey(for: account.id)
        } catch {
            return .failure(ProviderAccountError(.keychainUnreadable, provider: account.provider))
        }
        guard let key = stored else {
            return .failure(ProviderAccountError(.missingKey, provider: account.provider))
        }
        return await check(key, provider: account.provider, timeout: timeout)
    }

    public func check(_ key: String, provider: AccountProvider,
                      timeout: TimeInterval = 10) async -> Result<AccountReading, ProviderAccountError> {
        func fail(_ error: RemoteError) -> Result<AccountReading, ProviderAccountError> {
            .failure(ProviderAccountError(error, provider: provider))
        }
        let endpoint = provider.endpoint
        do {
            let request = try endpoint.request(path: provider.path, credentials: RemoteCredentials(bearerToken: key),
                                               timeout: timeout)
            let (data, response) = try await session.data(for: request, delegate: RedirectRefusal())
            switch endpoint.classify(response, body: data, auth: .bearer) {
            case .failure(let error):
                return fail(error)
            case .success(let body):
                guard let reading = AccountReading.decode(body, provider: provider, readAt: Date()) else {
                    return .failure(ProviderAccountError(.unreadable(detail: nil), provider: provider))
                }
                return .success(reading)
            }
        } catch let error as RemoteError {
            return fail(error)
        } catch let error as URLError {
            return fail(RemoteError(error, endpoint: provider.displayName))
        } catch {
            return fail(RemoteError(.transport(error.localizedDescription), endpoint: provider.displayName))
        }
    }
}
