import AgentKit
import SwiftUI

struct BudgetsCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.settings.budgets.isEmpty {
            HStack(spacing: 10) {
                Text("A budget caps a project's or agent's API-equivalent spend per day or month.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Button("Set a budget") { model.openBudgetDraft() }
                    .controlSize(.small)
            }
        } else {
            let statuses = model.budgets.statuses
            let enforcement = model.budgetEnforcement()
            DashboardCard(title: "Budgets", subtitle: "this Mac · API-equivalent") {
                if statuses.isEmpty {
                    EmptyNote(text: "Waiting for the ledger")
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(statuses) { status in
                            BudgetRow(status: status, enforcement: enforcement)
                        }
                    }
                }
            }
        }
    }
}

private struct BudgetRow: View {
    let status: BudgetStatus
    let enforcement: [AgentSource: BudgetEnforcement]

    var body: some View {
        let budget = status.budget
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(status.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                stateLabel
                Spacer(minLength: 8)
                Text("\(spent) of \(Format.cost(budget.capUSD))")
                    .font(.system(size: 12.5).monospacedDigit())
                    .fontWeight(.semibold)
                    .foregroundStyle(status.state == .reached ? Color.red : Color.primary)
                    .fixedSize()
            }
            ShareBar(fraction: status.share, tint: tint)
            HStack(spacing: 6) {
                Text(period)
                if let line = pace {
                    Text("·")
                    Text(line)
                }
                if status.hasUnpriced {
                    Text("·")
                    Text("includes unpriced usage")
                        .foregroundStyle(.orange)
                }
            }
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var spent: String {
        Format.cost(status.spent.usd) + (status.hasUnpriced ? "+" : "")
    }

    private var period: String {
        status.budget.period == .daily ? "Today" : "This month"
    }

    private var pace: String? {
        guard let projected = status.projectedUSD else { return nil }
        return "on pace for \(Format.cost(projected))" + (status.hasUnpriced ? "+" : "")
    }

    private var tint: Color {
        switch status.state {
        case .under: return .accentColor
        case .warned: return .orange
        case .reached: return .red
        }
    }

    @ViewBuilder private var stateLabel: some View {
        if status.denies {
            let kinds = status.budget.deniesSources.map { enforcement[$0] ?? .notConnected }
            if kinds.contains(.denies) {
                pill("Denying tool calls", color: .red)
            } else if kinds.contains(.reconnectToEnforce) {
                pill("Reached · Update to enforce", color: .red)
            } else {
                pill("Reached", color: .red)
            }
        } else if status.state == .reached {
            pill("Reached", color: .red)
        } else if status.state == .warned {
            pill("At \(Format.percent(status.share))", color: .orange)
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
            .fixedSize()
    }
}
