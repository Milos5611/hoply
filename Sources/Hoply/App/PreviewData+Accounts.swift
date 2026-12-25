import AgentKit
import Foundation

extension PreviewData {
    static let providerAccounts = [
        ProviderAccount(id: "account-team", provider: .openrouter, name: "Team agents"),
        ProviderAccount(id: "account-long", provider: .openrouter,
                        name: "Evaluation runs for the nightly benchmark suite on the shared build machine"),
        ProviderAccount(id: "account-deepseek", provider: .deepseek),
        ProviderAccount(id: "account-laptop", provider: .openrouter, name: "Old laptop"),
        ProviderAccount(id: "account-side", provider: .deepseek, name: "Side project"),
    ]

    static var accountsSettings: AppSettings {
        var settings = settings
        settings.providerAccounts = providerAccounts
        return settings
    }

    static func providerAccountStates(now: Date) -> [String: ProviderAccounts.State] {
        func usd(_ cents: Int) -> AccountMoney { AccountMoney(Decimal(cents) / 100, currency: "USD") }
        func cny(_ cents: Int) -> AccountMoney { AccountMoney(Decimal(cents) / 100, currency: "CNY") }
        func state(_ value: AccountReading.Value, age: TimeInterval = 60,
                   error: ProviderAccountError? = nil) -> ProviderAccounts.State {
            ProviderAccounts.State(reading: AccountReading(value: value, readAt: now - age), error: error,
                                   lastAttempt: now - 60)
        }
        let capped = OpenRouterKeyReading(usageDaily: usd(412), usageWeekly: usd(2_780), usageMonthly: usd(11_264),
                                          limit: usd(15_000), limitRemaining: usd(3_736), limitReset: .monthly,
                                          expiresAt: now + 90 * 86_400)
        let open = OpenRouterKeyReading(usageDaily: AccountMoney(Decimal(4) / 1_000, currency: "USD"),
                                        usageWeekly: usd(96), usageMonthly: usd(731))
        let chinese = DeepSeekBalanceReading(isAvailable: true, balances: [
            .init(total: cny(11_000), toppedUp: cny(10_000), granted: cny(1_000)),
        ])
        let empty = DeepSeekBalanceReading(isAvailable: false, balances: [.init(total: usd(0), toppedUp: usd(0))])
        return [
            "account-team": state(.openRouter(capped)),
            "account-long": state(.openRouter(open)),
            "account-deepseek": state(.deepSeek(chinese)),
            "account-laptop": ProviderAccounts.State(error: ProviderAccountError(.keyRejected, provider: .openrouter),
                                                     lastAttempt: now - 60),
            "account-side": state(.deepSeek(empty), age: 2 * 3_600,
                                  error: ProviderAccountError(.unreachable(reason: "The Internet connection appears to be offline."),
                                                              provider: .deepseek)),
        ]
    }

    static var rejectedAccountDraft: ProviderAccountDraft {
        ProviderAccountDraft(provider: .deepseek, name: "Side project", key: "made-up-key",
                             error: ProviderAccountError(.keyRejected, provider: .deepseek).errorDescription)
    }
}
