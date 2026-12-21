import Foundation

public struct BudgetSpend: Sendable, Equatable, Hashable {
    public var usd: Double
    public var hasUnpriced: Bool

    public init(usd: Double = 0, hasUnpriced: Bool = false) {
        self.usd = usd
        self.hasUnpriced = hasUnpriced
    }

    public static let zero = BudgetSpend()

    public static func + (lhs: BudgetSpend, rhs: BudgetSpend) -> BudgetSpend {
        BudgetSpend(usd: lhs.usd + rhs.usd, hasUnpriced: lhs.hasUnpriced || rhs.hasUnpriced)
    }
}

public struct BudgetLedger: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public var projectID: Int64?
        public var source: AgentSource
        public var day: BudgetSpend
        public var month: BudgetSpend

        public init(projectID: Int64?, source: AgentSource, day: BudgetSpend, month: BudgetSpend) {
            self.projectID = projectID
            self.source = source
            self.day = day
            self.month = month
        }
    }

    public var day: DateInterval
    public var month: DateInterval
    public var rows: [Row]
    public var mergedInto: [Int64: Int64]

    public init(day: DateInterval, month: DateInterval, rows: [Row] = [], mergedInto: [Int64: Int64] = [:]) {
        self.day = day
        self.month = month
        self.rows = rows
        self.mergedInto = mergedInto
    }

    public func interval(_ period: Budget.Period) -> DateInterval {
        period == .daily ? day : month
    }

    public func project(_ id: Int64) -> Int64 {
        var current = id
        var seen: Set<Int64> = [current]
        while let next = mergedInto[current], seen.insert(next).inserted { current = next }
        return current
    }

    public func spend(_ scope: Budget.Scope, _ period: Budget.Period) -> BudgetSpend {
        let matching = rows.filter { row in
            switch scope {
            case .agent(let source): return row.source == source
            case .project(let id): return row.projectID.map(project) == project(id)
            }
        }
        return matching.reduce(.zero) { $0 + (period == .daily ? $1.day : $1.month) }
    }
}

public struct BudgetStatus: Sendable, Equatable, Identifiable {
    public enum State: Int, Sendable, Comparable {
        case under
        case warned
        case reached

        public static func < (lhs: State, rhs: State) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public static let minimumPaceElapsed: [Budget.Period: TimeInterval] = [.daily: 3_600, .monthly: 86_400]

    public var budget: Budget
    public var title: String
    public var period: DateInterval
    public var spent: BudgetSpend
    public var projectedUSD: Double?
    public var state: State

    public var id: String { budget.id }
    public var share: Double { spent.usd / budget.capUSD }
    public var hasUnpriced: Bool { spent.hasUnpriced }
    public var denies: Bool { state == .reached && budget.action == .deny && budget.canDeny }

    public init(budget: Budget, title: String, period: DateInterval, spent: BudgetSpend, projectedUSD: Double?,
                state: State) {
        self.budget = budget
        self.title = title
        self.period = period
        self.spent = spent
        self.projectedUSD = projectedUSD
        self.state = state
    }

    // A ledger read for an earlier period than `now`'s means the period rolled over: nothing is spent in it yet.
    public static func evaluate(_ budget: Budget, ledger: BudgetLedger, projectName: String? = nil,
                                now: Date = Date(), calendar: Calendar = .current) -> BudgetStatus {
        let period = budget.period.interval(containing: now, calendar: calendar)
        let spent = ledger.interval(budget.period) == period ? ledger.spend(budget.scope, budget.period) : .zero
        let elapsed = now.timeIntervalSince(period.start)
        let projected: Double? = elapsed >= (minimumPaceElapsed[budget.period] ?? 0) && spent.usd > 0
            ? spent.usd * period.duration / elapsed : nil
        let state: State = spent.usd >= budget.capUSD ? .reached
            : spent.usd >= budget.capUSD * budget.warnShare ? .warned : .under
        return BudgetStatus(budget: budget, title: budget.title(projectName: projectName), period: period,
                            spent: spent, projectedUSD: projected, state: state)
    }

    public static func evaluate(_ budgets: [Budget], ledger: BudgetLedger, projectNames: [Int64: String] = [:],
                                now: Date = Date(), calendar: Calendar = .current) -> [BudgetStatus] {
        budgets.filter(\.isValid).map { budget in
            var name: String?
            if case .project(let id) = budget.scope { name = projectNames[ledger.project(id)] ?? projectNames[id] }
            return evaluate(budget, ledger: ledger, projectName: name, now: now, calendar: calendar)
        }
    }

    public var denyReason: String {
        "Hoply budget reached: \(title) (\(Self.usd(budget.capUSD)) \(budget.period.perPhrase)). "
            + "No new tool calls until \(budget.period.nextPhrase), or until the budget is raised, "
            + "switched to notify, or removed in Hoply."
    }

    static func usd(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }
}
