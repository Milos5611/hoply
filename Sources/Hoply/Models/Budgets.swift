import AgentKit
import AgentSystem
import Foundation
import Observation

@MainActor
@Observable
final class Budgets {
    static let marksKey = "HoplyBudgetAlertMarks"
    static let sessionWindow: TimeInterval = 2 * 86_400

    private(set) var statuses: [BudgetStatus] = []

    @ObservationIgnored var budgets: () -> [Budget] = { [] }
    @ObservationIgnored var onEvaluated: ((_ statuses: [BudgetStatus], _ blocks: BudgetBlocks, _ now: Date) -> Void)?

    @ObservationIgnored private let history: History
    @ObservationIgnored private let isLive: Bool
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var projectNames: [Int64: String] = [:]
    @ObservationIgnored private var ledger: BudgetLedger?
    @ObservationIgnored private var matcher = ProjectMatcher()

    init(history: History, live: Bool = true) {
        self.history = history
        isLive = live
    }

    var denying: [BudgetStatus] { statuses.filter(\.denies) }
    var denies: Bool { budgets().contains { $0.action == .deny } }

    func status(of budget: Budget) -> BudgetStatus? { statuses.first { $0.id == budget.id } }

    func show(_ statuses: [BudgetStatus]) {
        if statuses != self.statuses { self.statuses = statuses }
    }

    static func loadMarks() -> [String: Date] {
        let stored = UserDefaults.standard.dictionary(forKey: marksKey) as? [String: Double] ?? [:]
        return stored.mapValues { Date(timeIntervalSince1970: $0) }
    }

    static func save(marks: [String: Date]) {
        UserDefaults.standard.set(marks.mapValues(\.timeIntervalSince1970), forKey: marksKey)
    }

    // A removed or edited budget stops denying at once, from the last ledger read; the read that follows corrects it.
    func settingsChanged(now: Date = Date()) {
        guard isLive else { return }
        let budgets = budgets()
        if budgets.isEmpty {
            generation += 1
            ledger = nil
            publish([], matcher: ProjectMatcher(), now: now)
            return
        }
        if let ledger { evaluate(budgets, ledger: ledger, matcher: matcher, now: now) }
        refresh()
    }

    func refresh() {
        guard isLive else { return }
        let budgets = budgets()
        guard !budgets.isEmpty else { return }
        guard let ledger = history.ledger else {
            // A ledger that is only reopening keeps what was denied; one that is off can't be read, so it lifts.
            if history.status != .opening {
                self.ledger = nil
                publish([], matcher: ProjectMatcher(), now: Date())
            }
            return
        }
        generation += 1
        let generation = generation
        Task {
            let now = Date()
            let calendar = Calendar.current
            do {
                let reader = ledger.reader
                let read = try await reader.budgetLedger(now: now, calendar: calendar)
                let names = Dictionary(try await reader.projectList().map { ($0.id, $0.title) },
                                       uniquingKeysWith: { first, _ in first })
                var matcher = ProjectMatcher()
                let denyingProjects = BudgetStatus.evaluate(budgets, ledger: read, projectNames: names, now: now, calendar: calendar)
                    .contains { status in
                        if case .project = status.budget.scope { return status.denies }
                        return false
                    }
                if denyingProjects {
                    matcher = try await reader.projectMatcher(sessionsActiveSince: now.addingTimeInterval(-Self.sessionWindow))
                }
                guard generation == self.generation, ledger.store === history.ledger?.store else { return }
                projectNames = names
                self.ledger = read
                self.matcher = matcher
                evaluate(self.budgets(), ledger: read, matcher: matcher, now: now, calendar: calendar)
            } catch {
                guard generation == self.generation else { return }
                history.noteBudgetsFailed(error)
            }
        }
    }

    private func evaluate(_ budgets: [Budget], ledger: BudgetLedger, matcher: ProjectMatcher, now: Date,
                          calendar: Calendar = .current) {
        let statuses = BudgetStatus.evaluate(budgets, ledger: ledger, projectNames: projectNames, now: now,
                                             calendar: calendar)
        publish(statuses, matcher: matcher, now: now)
    }

    private func publish(_ statuses: [BudgetStatus], matcher: ProjectMatcher, now: Date) {
        show(statuses)
        onEvaluated?(statuses, statuses.contains(where: \.denies) ? BudgetBlocks(statuses: statuses, matcher: matcher) : .none,
                     now)
    }
}
