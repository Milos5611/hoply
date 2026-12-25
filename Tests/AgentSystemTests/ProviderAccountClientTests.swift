import AgentKit
@testable import AgentSystem
import Foundation
import os
import XCTest

private final class ProviderStub: URLProtocol {
    enum Reply: Sendable {
        case answer(status: Int, type: String, body: String)
        case redirect(to: String)
        case failure(URLError.Code)
    }

    struct State: Sendable {
        var replies: [String: Reply] = [:]
        var requests: [URLRequest] = []
    }

    static let state = OSAllocatedUnfairLock(initialState: State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = request
        guard let url = request.url, let client else { return }
        let reply = Self.state.withLock { state in
            state.requests.append(request)
            return state.replies[url.absoluteString]
        }
        func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        func send(_ response: HTTPURLResponse, _ body: String) {
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(self)
        }
        switch reply {
        case .answer(let status, let type, let body):
            send(response(status, ["Content-Type": type]), body)
        case .redirect(let location):
            let moved = response(302, ["Location": location])
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: moved)
            send(moved, "")
        case .failure(let code):
            client.urlProtocol(self, didFailWithError: URLError(code))
        case nil:
            send(response(404, [:]), "")
        }
    }

    override func stopLoading() {}
}

final class ProviderAccountClientTests: XCTestCase {
    private let keyURL = "https://openrouter.ai/api/v1/key"
    private let balanceURL = "https://api.deepseek.com/user/balance"
    private let usage = #"{"data":{"limit":null,"usage_daily":1,"usage_weekly":2,"usage_monthly":3}}"#
    private let balance = #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"5.00"}]}"#
    private let router = ProviderAccount(id: "or1", provider: .openrouter)
    private let seek = ProviderAccount(id: "ds1", provider: .deepseek)

    override func setUp() {
        ProviderStub.state.withLock { $0 = ProviderStub.State() }
    }

    private var requests: [URLRequest] { ProviderStub.state.withLock { $0.requests } }

    private func reply(_ url: String, _ reply: ProviderStub.Reply) {
        ProviderStub.state.withLock { $0.replies[url] = reply }
    }

    private func json(_ body: String, status: Int = 200) -> ProviderStub.Reply {
        .answer(status: status, type: "application/json", body: body)
    }

    private func client(_ store: any SecretStore = InMemorySecretStore()) -> ProviderAccountClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        return ProviderAccountClient(secrets: store, configuration: configuration)
    }

    private func failure(_ result: Result<AccountReading, ProviderAccountError>) -> ProviderAccountError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    func testReadSendsTheKeyOnlyAsTheAuthorizationHeader() async throws {
        reply(keyURL, json(usage))
        reply(balanceURL, json(balance))
        let client = client()
        try await client.saveKey("  test-key-1\n", for: router.id)
        try await client.saveKey("test-key-2", for: seek.id)

        let first = try await client.read(router).get()
        guard case .openRouter(let spent) = first.value else { return XCTFail("\(first.value)") }
        XCTAssertEqual(spent.usageMonthly, AccountMoney(3, currency: "USD"))
        let second = try await client.read(seek).get()
        guard case .deepSeek(let held) = second.value else { return XCTFail("\(second.value)") }
        XCTAssertEqual(held.balances.map(\.total), [AccountMoney(5, currency: "USD")])

        XCTAssertEqual(requests.map { $0.url?.absoluteString }, [keyURL, balanceURL])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer test-key-1", "Bearer test-key-2"])
        for request in requests {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.timeoutInterval, 10)
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let others = (request.allHTTPHeaderFields ?? [:]).filter { $0.key != "Authorization" }
            XCTAssertFalse(others.values.contains { $0.contains("test-key") })
            XCTAssertFalse(request.url?.absoluteString.contains("test-key") ?? true)
        }
    }

    func testCheckStoresNothing() async throws {
        reply(balanceURL, json(balance))
        let store = InMemorySecretStore()
        _ = try await client(store).check("\t test-key-1 \n", provider: .deepseek).get()
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer test-key-1")
        XCTAssertNil(try store.providerAccountKey(for: seek.id))
    }

    func testKeysLiveInTheirOwnKeychainItemAndCanBeDeleted() async throws {
        let store = InMemorySecretStore()
        let client = client(store)
        try await client.saveKey(" test-key-1 \n", for: router.id)
        XCTAssertEqual(try store.secret(service: "com.coolcraftcoders.hoply.provider-account", account: "or1"), "test-key-1")
        XCTAssertNil(try store.secret(service: KeychainService.modelServer, account: "or1"))
        try await client.deleteKey(for: router.id)
        XCTAssertNil(try store.secret(service: KeychainService.providerAccount, account: "or1"))

        try await client.saveKey("test-key-1", for: router.id)
        try await client.saveKey(" \n ", for: router.id)
        XCTAssertNil(try store.providerAccountKey(for: router.id), "nothing to keep, no item")
    }

    func testAMissingOrUnsendableKeyMakesNoRequest() async throws {
        let missing = await client().read(router)
        XCTAssertEqual(failure(missing), ProviderAccountError(.missingKey, provider: .openrouter))
        let blank = await client().check(" ", provider: .deepseek)
        XCTAssertEqual(failure(blank), ProviderAccountError(.missingKey, provider: .deepseek))
        let broken = await client().check("test\nkey", provider: .deepseek)
        XCTAssertEqual(failure(broken), ProviderAccountError(.keyRejected, provider: .deepseek))
        let locked = await client(LockedStore()).read(seek)
        XCTAssertEqual(failure(locked), ProviderAccountError(.keychainUnreadable, provider: .deepseek),
                       "the key may still be there, so the advice must not be to remove the account")
        XCTAssertEqual(requests.count, 0)
    }

    func testEveryFailureHasItsOwnKindAndNeverShowsTheKey() async throws {
        let page = "<!doctype html><title>made up</title>"
        let echo = #"{"error":{"message":"Your key test-key-1 is invalid"}}"#
        let cases: [(ProviderStub.Reply, ProviderAccountError.Kind)] = [
            (json(echo, status: 401), .keyRejected),
            (json(echo, status: 403), .keyRejected),
            (json(echo, status: 429), .unreadable(detail: "HTTP 429")),
            (json(echo, status: 500), .unreachable(reason: "HTTP 500")),
            (.answer(status: 502, type: "text/html", body: page), .unreachable(reason: "HTTP 502")),
            (.answer(status: 200, type: "text/html", body: page), .unreadable(detail: "HTTP 200")),
            (json(echo), .unreadable(detail: "HTTP 200")),
            (json(#"{"data":{}}"#), .unreadable(detail: nil)),
            (.failure(.timedOut), .unreachable(reason: "no answer in time")),
            (.failure(.cannotFindHost), .unreachable(reason: "the host name couldn't be found")),
        ]
        for (answer, kind) in cases {
            reply(keyURL, answer)
            let result = await client().check("test-key-1", provider: .openrouter)
            let error = try XCTUnwrap(failure(result), "\(kind)")
            XCTAssertEqual(error.kind, kind)
            for text in [error.localizedDescription, String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(text.contains("test-key-1"), text)
            }
        }
        reply(keyURL, .failure(.notConnectedToInternet))
        let offline = await client().check("test-key-1", provider: .openrouter)
        guard case .unreachable(let reason)? = failure(offline)?.kind else { return XCTFail("\(offline)") }
        XCTAssertFalse(reason.isEmpty)
    }

    func testARedirectIsRefused() async throws {
        let elsewhere = "https://elsewhere.example.com/api/v1/key"
        reply(keyURL, .redirect(to: elsewhere))
        reply(elsewhere, json(usage))
        let result = await client().check("test-key-1", provider: .openrouter)
        XCTAssertEqual(failure(result)?.kind, .unreadable(detail: "HTTP 302"))
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, [keyURL])
    }
}

private struct LockedStore: SecretStore {
    func secret(service: String, account: String) throws -> String? { throw KeychainError(status: -25308) }
    func setSecret(_ secret: String, service: String, account: String) throws {}
    func deleteSecret(service: String, account: String) throws {}
}
