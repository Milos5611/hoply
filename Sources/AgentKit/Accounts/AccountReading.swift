import Foundation

public struct AccountMoney: Equatable, Sendable {
    public var amount: Decimal
    public var currency: String

    public init(_ amount: Decimal, currency: String) {
        self.amount = amount
        self.currency = currency
    }
}

public struct OpenRouterKeyReading: Equatable, Sendable {
    public enum LimitReset: Equatable, Sendable {
        case daily
        case weekly
        case monthly
        case other
    }

    public var usageDaily: AccountMoney
    public var usageWeekly: AccountMoney
    public var usageMonthly: AccountMoney
    public var limit: AccountMoney?
    public var limitRemaining: AccountMoney?
    public var limitReset: LimitReset?
    public var expiresAt: Date?

    public init(usageDaily: AccountMoney, usageWeekly: AccountMoney, usageMonthly: AccountMoney,
                limit: AccountMoney? = nil, limitRemaining: AccountMoney? = nil, limitReset: LimitReset? = nil,
                expiresAt: Date? = nil) {
        self.usageDaily = usageDaily
        self.usageWeekly = usageWeekly
        self.usageMonthly = usageMonthly
        self.limit = limit
        self.limitRemaining = limitRemaining
        self.limitReset = limitReset
        self.expiresAt = expiresAt
    }
}

public struct DeepSeekBalanceReading: Equatable, Sendable {
    public struct Balance: Equatable, Sendable, Identifiable {
        public var total: AccountMoney
        public var toppedUp: AccountMoney?
        public var granted: AccountMoney?

        public var currency: String { total.currency }
        public var id: String { currency }

        public init(total: AccountMoney, toppedUp: AccountMoney? = nil, granted: AccountMoney? = nil) {
            self.total = total
            self.toppedUp = toppedUp
            self.granted = granted
        }
    }

    public var isAvailable: Bool?
    public var balances: [Balance]

    public init(isAvailable: Bool? = nil, balances: [Balance]) {
        self.isAvailable = isAvailable
        self.balances = balances
    }
}

public struct AccountReading: Equatable, Sendable {
    public enum Value: Equatable, Sendable {
        case openRouter(OpenRouterKeyReading)
        case deepSeek(DeepSeekBalanceReading)
    }

    public var value: Value
    public var readAt: Date

    public init(value: Value, readAt: Date) {
        self.value = value
        self.readAt = readAt
    }

    public static func decode(_ data: Data, provider: AccountProvider, readAt: Date) -> AccountReading? {
        let value: Value?
        switch provider {
        case .openrouter:
            value = (try? JSONDecoder().decode(OpenRouterAnswer.self, from: data)).map { .openRouter($0.data.reading) }
        case .deepseek:
            value = (try? JSONDecoder().decode(DeepSeekAnswer.self, from: data))?.reading.map { .deepSeek($0) }
        }
        return value.map { AccountReading(value: $0, readAt: readAt) }
    }
}

private struct OpenRouterAnswer: Decodable {
    struct Key: Decodable {
        var reading: OpenRouterKeyReading

        enum CodingKeys: String, CodingKey {
            case limit
            case usageDaily = "usage_daily"
            case usageWeekly = "usage_weekly"
            case usageMonthly = "usage_monthly"
            case limitRemaining = "limit_remaining"
            case limitReset = "limit_reset"
            case expiresAt = "expires_at"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func usd(_ amount: Decimal) -> AccountMoney { AccountMoney(amount, currency: "USD") }
            // Only an explicit null means "no cap": a cap that is absent or unreadable must fail the answer.
            let limit = try container.decode(Decimal?.self, forKey: .limit).map(usd)
            reading = OpenRouterKeyReading(
                usageDaily: usd(try container.decode(Decimal.self, forKey: .usageDaily)),
                usageWeekly: usd(try container.decode(Decimal.self, forKey: .usageWeekly)),
                usageMonthly: usd(try container.decode(Decimal.self, forKey: .usageMonthly)),
                limit: limit,
                limitRemaining: try container.decodeIfPresent(Decimal.self, forKey: .limitRemaining).map(usd),
                limitReset: Self.reset(container, capped: limit != nil),
                expiresAt: container.lenient(String.self, .expiresAt).flatMap(Timestamps.parse))
        }

        private static func reset(_ container: KeyedDecodingContainer<CodingKeys>,
                                  capped: Bool) -> OpenRouterKeyReading.LimitReset? {
            // nil reads as "never resets", which an absent field doesn't say.
            guard container.contains(.limitReset) else { return capped ? .other : nil }
            do {
                switch try container.decodeIfPresent(String.self, forKey: .limitReset) {
                case nil: return nil
                case "daily": return .daily
                case "weekly": return .weekly
                case "monthly": return .monthly
                default: return .other
                }
            } catch {
                return .other
            }
        }
    }

    var data: Key
}

private struct DeepSeekAnswer: Decodable {
    struct Entry: Decodable {
        var currency: String?
        var total: String?
        var toppedUp: String?
        var granted: String?

        enum CodingKeys: String, CodingKey {
            case currency
            case total = "total_balance"
            case toppedUp = "topped_up_balance"
            case granted = "granted_balance"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            currency = container.lenient(String.self, .currency)
            total = container.lenient(String.self, .total)
            toppedUp = container.lenient(String.self, .toppedUp)
            granted = container.lenient(String.self, .granted)
        }

        var balance: DeepSeekBalanceReading.Balance? {
            guard let currency, !currency.isEmpty else { return nil }
            func money(_ text: String?) -> AccountMoney? {
                text.flatMap(Self.exact).map { AccountMoney($0, currency: currency) }
            }
            guard let total = money(total) else { return nil }
            return DeepSeekBalanceReading.Balance(total: total, toppedUp: money(toppedUp), granted: money(granted))
        }

        // Decimal(string:) reads "12abc" as 12, so the shape is checked first.
        static func exact(_ text: String) -> Decimal? {
            let unsigned = text.hasPrefix("-") ? text.dropFirst() : text[...]
            let parts = unsigned.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            let digits = parts.allSatisfy { part in !part.isEmpty && part.allSatisfy { ("0"..."9").contains($0) } }
            return digits ? Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) : nil
        }
    }

    var isAvailable: Bool?
    var entries: [LenientElement<Entry>]

    enum CodingKeys: String, CodingKey {
        case isAvailable = "is_available"
        case entries = "balance_infos"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isAvailable = container.lenient(Bool.self, .isAvailable)
        entries = try container.decode([LenientElement<Entry>].self, forKey: .entries)
    }

    var reading: DeepSeekBalanceReading? {
        var seen: Set<String> = []
        let balances = entries.compactMap { $0.value?.balance }.filter { seen.insert($0.currency).inserted }
        return balances.isEmpty ? nil : DeepSeekBalanceReading(isAvailable: isAvailable, balances: balances)
    }
}
