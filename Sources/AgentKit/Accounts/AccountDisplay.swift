import Foundation

extension AccountMoney {
    public var formatted: String {
        func text(_ value: Decimal) -> String {
            value.formatted(.currency(code: currency).precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
        }
        let cent = Decimal(1) / 100
        if amount != 0, abs(amount) < cent { return (amount < 0 ? "-<" : "<") + text(cent) }
        return text(amount)
    }
}

extension OpenRouterKeyReading {
    public var capUsedFraction: Double? {
        guard let limit, let limitRemaining else { return nil }
        guard limit.amount > 0 else { return 1 }
        let used = (limit.amount - limitRemaining.amount) / limit.amount
        return min(max(NSDecimalNumber(decimal: used).doubleValue, 0), 1)
    }
}
