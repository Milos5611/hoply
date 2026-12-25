import AgentKit
import Foundation
import XCTest

final class ProviderAccountTests: XCTestCase {
    private let readAt = Date(timeIntervalSince1970: 1_800_000_000)

    private let openRouterExample = #"{"data":{"label":"made up","limit":100,"limit_remaining":74.5,"limit_reset":"monthly","usage":25.5,"usage_daily":25.5,"usage_weekly":25.5,"usage_monthly":25.5,"is_free_tier":false,"expires_at":null}}"#
    private let deepSeekExample = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"}]}"#

    private func decimal(_ text: String) throws -> Decimal {
        try XCTUnwrap(Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")))
    }

    private func usd(_ text: String) throws -> AccountMoney { AccountMoney(try decimal(text), currency: "USD") }
    private func cny(_ text: String) throws -> AccountMoney { AccountMoney(try decimal(text), currency: "CNY") }

    private func openRouter(_ json: String) -> OpenRouterKeyReading? {
        guard case .openRouter(let reading)? = AccountReading.decode(Data(json.utf8), provider: .openrouter,
                                                                     readAt: readAt)?.value else { return nil }
        return reading
    }

    private func deepSeek(_ json: String) -> DeepSeekBalanceReading? {
        guard case .deepSeek(let reading)? = AccountReading.decode(Data(json.utf8), provider: .deepseek,
                                                                   readAt: readAt)?.value else { return nil }
        return reading
    }

    private func key(_ fields: String = "", cap: String? = #""limit":null"#) -> String {
        let all = [#""usage_daily":1,"usage_weekly":2,"usage_monthly":3"#, cap, fields.isEmpty ? nil : fields]
        return #"{"data":{"# + all.compactMap { $0 }.joined(separator: ",") + "}}"
    }

    // MARK: - OpenRouter

    func testOpenRouterExample() throws {
        let reading = try XCTUnwrap(openRouter(openRouterExample))
        XCTAssertEqual(reading, OpenRouterKeyReading(
            usageDaily: try usd("25.5"), usageWeekly: try usd("25.5"), usageMonthly: try usd("25.5"),
            limit: try usd("100"), limitRemaining: try usd("74.5"), limitReset: .monthly))
        let stamped = AccountReading.decode(Data(openRouterExample.utf8), provider: .openrouter, readAt: readAt)
        XCTAssertEqual(stamped?.readAt, readAt)
    }

    func testOpenRouterWithoutACapAndWithUnknownFields() throws {
        let fields = #""limit":null,"limit_remaining":null,"limit_reset":null,"byok_usage":"x","rate_limit":{"requests":-1},"budgets":[{}],"expires_at":"2027-01-02T03:04:05Z""#
        let reading = try XCTUnwrap(openRouter(key(fields, cap: nil)))
        XCTAssertNil(reading.limit)
        XCTAssertNil(reading.limitRemaining)
        XCTAssertNil(reading.limitReset)
        XCTAssertEqual(reading.expiresAt, Timestamps.parse("2027-01-02T03:04:05Z"))
        XCTAssertNotNil(reading.expiresAt)
        XCTAssertEqual(reading.usageWeekly, try usd("2"))
    }

    func testOpenRouterLimitReset() {
        XCTAssertEqual(openRouter(key(#""limit_reset":"daily""#))?.limitReset, .daily)
        XCTAssertEqual(openRouter(key(#""limit_reset":"weekly""#))?.limitReset, .weekly)
        XCTAssertEqual(openRouter(key(#""limit_reset":"yearly""#))?.limitReset, .other, "never read as \"never resets\"")
        XCTAssertEqual(openRouter(key(#""limit_reset":7"#))?.limitReset, .other)
    }

    func testOpenRouterTellsAnAbsentCapFieldFromNull() throws {
        XCTAssertNil(openRouter(key(cap: nil)), "absent is not \"no cap\"")
        XCTAssertNil(openRouter(key(#""limit_reset":null"#, cap: nil)))

        let uncapped = try XCTUnwrap(openRouter(key()))
        XCTAssertNil(uncapped.limit)
        XCTAssertNil(uncapped.limitReset)

        let silent = try XCTUnwrap(openRouter(key(cap: #""limit":100"#)))
        XCTAssertEqual(silent.limitReset, .other, "absent is not \"never resets\"")
        XCTAssertNil(silent.limitRemaining, "absent is unknown, not 0")

        let lasting = try XCTUnwrap(openRouter(key(#""limit_reset":null"#, cap: #""limit":100"#)))
        XCTAssertNil(lasting.limitReset)
        XCTAssertEqual(lasting.limit, try usd("100"))
    }

    func testOpenRouterKeepsFractionsExact() throws {
        let json = key(#""limit_remaining":406.54343450199997"#, cap: #""limit":500"#)
        let reading = try XCTUnwrap(openRouter(json))
        XCTAssertEqual(reading.limitRemaining, try usd("406.54343450199997"))
    }

    func testOpenRouterMissingOrUnreadableNumbersFailTheAnswer() {
        for json in [
            #"{"data":{"limit":null,"usage_weekly":2,"usage_monthly":3}}"#,
            #"{"data":{"limit":null,"usage_daily":1,"usage_monthly":3}}"#,
            #"{"data":{"limit":null,"usage_daily":1,"usage_weekly":2}}"#,
            #"{"data":{"limit":null,"usage_daily":null,"usage_weekly":2,"usage_monthly":3}}"#,
            #"{"data":{"limit":null,"usage_daily":"1","usage_weekly":2,"usage_monthly":3}}"#,
            key(cap: #""limit":"100""#),
            key(#""limit_remaining":"74.5""#, cap: #""limit":100"#),
            #"{"usage_daily":1,"usage_weekly":2,"usage_monthly":3}"#,
            #"{"error":{"message":"made up"}}"#, "[]", "",
        ] {
            XCTAssertNil(AccountReading.decode(Data(json.utf8), provider: .openrouter, readAt: readAt), json)
        }
    }

    // MARK: - DeepSeek

    func testDeepSeekExample() throws {
        XCTAssertEqual(deepSeek(deepSeekExample), DeepSeekBalanceReading(isAvailable: true, balances: [
            .init(total: try cny("110.00"), toppedUp: try cny("100.00"), granted: try cny("10.00")),
        ]))
    }

    func testDeepSeekTwoCurrenciesStayApartAndExact() throws {
        let json = #"{"balance_infos":[{"currency":"CNY","total_balance":"0.10","granted_balance":"0","topped_up_balance":"0.10"},{"currency":"USD","total_balance":"12345678.000000000123","extra":1},{"currency":"USD","total_balance":"9"}],"more":true}"#
        let reading = try XCTUnwrap(deepSeek(json))
        XCTAssertNil(reading.isAvailable)
        XCTAssertEqual(reading.balances.map(\.currency), ["CNY", "USD"])
        XCTAssertEqual(reading.balances[0].total, try cny("0.1"))
        XCTAssertEqual(reading.balances[1].total.amount.description, "12345678.000000000123")
        XCTAssertNil(reading.balances[1].granted, "missing is unknown, not 0")
        XCTAssertNil(reading.balances[1].toppedUp)
        XCTAssertEqual(deepSeek(#"{"balance_infos":[{"currency":"USD","total_balance":"-0.50"}]}"#)?.balances.first?.total,
                       try usd("-0.5"))
    }

    func testDeepSeekWithoutAReadableTotalFails() throws {
        for total in [#""""#, #""12abc""#, #""1,5""#, #""1.2.3""#, #""1.""#, #"".5""#, #""-""#, #""NaN""#, "110", "null"] {
            let json = #"{"balance_infos":[{"currency":"USD","total_balance":\#(total)}]}"#
            XCTAssertNil(AccountReading.decode(Data(json.utf8), provider: .deepseek, readAt: readAt), total)
        }
        for json in [#"{"is_available":true,"balance_infos":[]}"#, #"{"is_available":true}"#,
                     #"{"balance_infos":[{"total_balance":"1"}]}"#, "{}", "<html>"] {
            XCTAssertNil(AccountReading.decode(Data(json.utf8), provider: .deepseek, readAt: readAt), json)
        }
        let mixed = #"{"balance_infos":[7,{"currency":"CNY","total_balance":"x"},{"currency":"USD","total_balance":"2","granted_balance":"x"}]}"#
        let reading = try XCTUnwrap(deepSeek(mixed))
        XCTAssertEqual(reading.balances, [.init(total: try usd("2"))])
    }

    // MARK: - Errors

    func testErrorsAreSortedIntoWhatTheCardSays() {
        func kind(_ kind: RemoteError.Kind) -> ProviderAccountError.Kind {
            ProviderAccountError(RemoteError(kind, endpoint: "DeepSeek"), provider: .deepseek).kind
        }
        XCTAssertEqual(kind(.tokenRejected(status: 401, message: "made up")), .keyRejected)
        XCTAssertEqual(kind(.tokenRejected(status: 403, message: nil)), .keyRejected)
        XCTAssertEqual(kind(.invalidToken), .keyRejected)
        XCTAssertEqual(kind(.missingToken), .missingKey)
        XCTAssertEqual(kind(.timedOut), .unreachable(reason: "no answer in time"))
        XCTAssertEqual(kind(.hostNotFound), .unreachable(reason: "the host name couldn't be found"))
        XCTAssertEqual(kind(.transport("offline")), .unreachable(reason: "offline"))
        XCTAssertEqual(kind(.http(status: 500)), .unreachable(reason: "HTTP 500"))
        XCTAssertEqual(kind(.htmlPage(status: 502)), .unreachable(reason: "HTTP 502"))
        XCTAssertEqual(kind(.http(status: 429)), .unreadable(detail: "HTTP 429"))
        XCTAssertEqual(kind(.htmlPage(status: 200)), .unreadable(detail: "HTTP 200"))
        XCTAssertEqual(kind(.redirected(status: 302, host: "example.com")), .unreadable(detail: "HTTP 302"))
    }

    func testMessagesNameTheProvider() {
        XCTAssertEqual(ProviderAccountError(.keyRejected, provider: .openrouter).localizedDescription,
                       "OpenRouter rejected the key")
        XCTAssertEqual(ProviderAccountError(.unreachable(reason: "HTTP 503"), provider: .deepseek).localizedDescription,
                       "Can't reach DeepSeek: HTTP 503")
        XCTAssertEqual(ProviderAccountError(.unreadable(detail: nil), provider: .deepseek).localizedDescription,
                       "DeepSeek's answer couldn't be read")
        for provider in AccountProvider.allCases {
            let kinds: [ProviderAccountError.Kind] = [.keyRejected, .unreachable(reason: "x"),
                                                      .unreadable(detail: "x"), .missingKey, .keychainUnreadable]
            for kind in kinds {
                let message = ProviderAccountError(kind, provider: provider).localizedDescription
                XCTAssertTrue(message.contains(provider.displayName), message)
            }
        }
    }

    func testASystemReasonLosesItsFullStop() {
        for reason in ["The Internet connection appears to be offline.", "The Internet connection appears to be offline. \n",
                       "The Internet connection appears to be offline"] {
            let error = ProviderAccountError(RemoteError(.transport(reason), endpoint: "DeepSeek"), provider: .deepseek)
            XCTAssertEqual(error.localizedDescription,
                           "Can't reach DeepSeek: The Internet connection appears to be offline")
        }
    }

    // MARK: - Accounts

    func testEveryProviderIsReadOverHTTPS() {
        XCTAssertEqual(AccountProvider.allCases.map { $0.endpoint.url(path: $0.path)?.absoluteString },
                       ["https://openrouter.ai/api/v1/key", "https://api.deepseek.com/user/balance"])
        XCTAssertTrue(AccountProvider.allCases.allSatisfy { $0.keyPageURL.scheme == "https" })
    }

    func testIDsStayFitForTheKeychain() {
        XCTAssertEqual(ProviderAccount(id: "a b/c.d", provider: .deepseek).id, "a-b-c-d")
        XCTAssertEqual(ProviderAccount(id: "", provider: .deepseek).id.count, 12)
        XCTAssertNotEqual(ProviderAccount(provider: .deepseek).id, ProviderAccount(provider: .deepseek).id)
    }

    func testDisplayNamesTellUnnamedAccountsApart() {
        func names(_ accounts: [ProviderAccount]) -> [String] { accounts.map { $0.displayName(in: accounts) } }
        func account(_ id: String, _ provider: AccountProvider, _ name: String = "") -> ProviderAccount {
            ProviderAccount(id: id, provider: provider, name: name)
        }
        XCTAssertEqual(names([account("a", .openrouter), account("b", .deepseek)]), ["OpenRouter", "DeepSeek"])
        XCTAssertEqual(names([account("a", .openrouter), account("b", .openrouter, " Work "), account("c", .openrouter, "  "),
                              account("d", .deepseek)]),
                       ["OpenRouter 1", "Work", "OpenRouter 2", "DeepSeek"])
        XCTAssertEqual(names([account("a", .deepseek, "DeepSeek"), account("b", .deepseek)]), ["DeepSeek", "DeepSeek 1"])
        XCTAssertEqual(names([account("a", .deepseek, "DeepSeek 1"), account("b", .deepseek), account("c", .deepseek)]),
                       ["DeepSeek 1", "DeepSeek 2", "DeepSeek 3"])
    }

    // MARK: - Settings

    func testSettingsRoundTripWithoutKeys() throws {
        var settings = AppSettings()
        XCTAssertEqual(settings.providerAccounts, [])
        settings.providerAccounts = [ProviderAccount(id: "a1", provider: .openrouter, name: "Work"),
                                     ProviderAccount(id: "a2", provider: .deepseek)]
        XCTAssertEqual(AppSettings.decode(settings.encoded()), settings)
        let data = try JSONEncoder().encode(settings.providerAccounts)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: String]])
        XCTAssertEqual(entries.map { $0.keys.sorted() }, [["id", "name", "provider"], ["id", "name", "provider"]])
    }

    func testSettingsDropOnlyTheAccountTheyCannotRead() {
        let json = #"{"port":5000,"providerAccounts":[{"id":"a1","provider":"openrouter","name":7},{"id":"a2","provider":"nobody"},{"provider":"deepseek"},{"id":"a1","provider":"deepseek"},"x",{"id":"a3","provider":"deepseek","name":"Home"}]}"#
        let settings = AppSettings.decode(Data(json.utf8))
        XCTAssertEqual(settings.port, 5000)
        XCTAssertEqual(settings.providerAccounts, [ProviderAccount(id: "a1", provider: .openrouter),
                                                   ProviderAccount(id: "a3", provider: .deepseek, name: "Home")])
        let wrong = AppSettings.decode(Data(#"{"port":5000,"providerAccounts":{"a":1}}"#.utf8))
        XCTAssertEqual(wrong.providerAccounts, [])
        XCTAssertEqual(wrong.port, 5000)
    }

    // MARK: - Refresh

    func testRefreshRule() {
        let now = readAt
        func due(_ ago: TimeInterval, manual: Bool = false) -> Bool {
            ProviderAccountRefresh.isDue(lastAttempt: now.addingTimeInterval(-ago), now: now, manual: manual)
        }
        XCTAssertTrue(ProviderAccountRefresh.isDue(lastAttempt: nil, now: now))
        XCTAssertFalse(due(0))
        XCTAssertFalse(due(299))
        XCTAssertTrue(due(300))
        XCTAssertTrue(due(3_600))
        XCTAssertTrue(due(-60), "the clock went backwards")
        XCTAssertTrue(due(1, manual: true))
    }

    // MARK: - Display

    func testMoneyKeepsItsCurrencyAndNeverRoundsSmallAmountsToZero() throws {
        XCTAssertEqual(try usd("0").formatted, "$0.00")
        XCTAssertEqual(try usd("0.000004").formatted, "<$0.01")
        XCTAssertEqual(try usd("0.009999").formatted, "<$0.01")
        XCTAssertEqual(try usd("0.01").formatted, "$0.01")
        XCTAssertEqual(try usd("-0.004").formatted, "-<$0.01")
        XCTAssertEqual(try usd("-2.5").formatted, "-$2.50")
        XCTAssertEqual(try usd("1234.5").formatted, "$1,234.50")
        XCTAssertEqual(try cny("110").formatted, "CN¥110.00")
        XCTAssertEqual(try cny("0.001").formatted, "<CN¥0.01")
    }

    func testCapUsedFraction() throws {
        func fraction(limit: String?, remaining: String?) throws -> Double? {
            OpenRouterKeyReading(usageDaily: try usd("0"), usageWeekly: try usd("0"), usageMonthly: try usd("0"),
                                 limit: try limit.map(usd), limitRemaining: try remaining.map(usd)).capUsedFraction
        }
        XCTAssertEqual(try fraction(limit: "100", remaining: "75"), 0.25)
        XCTAssertEqual(try fraction(limit: "100", remaining: "-3"), 1)
        XCTAssertEqual(try fraction(limit: "100", remaining: "120"), 0)
        XCTAssertEqual(try fraction(limit: "0", remaining: "0"), 1)
        XCTAssertNil(try fraction(limit: "100", remaining: nil))
        XCTAssertNil(try fraction(limit: nil, remaining: nil))
    }
}
