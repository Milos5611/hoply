import AgentKit
import SwiftUI

struct BudgetSettings: View {
    @Environment(AppModel.self) private var model
    @State private var editing: String?
    @State private var draft: Budget?
    private let reveal: () -> Void

    init(editing: String? = nil, draft: Budget? = nil, reveal: @escaping () -> Void = {}) {
        _editing = State(initialValue: editing)
        _draft = State(initialValue: draft)
        self.reveal = reveal
    }

    var body: some View {
        let budgets = model.settings.budgets
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionTitle("Budgets")
                    Spacer(minLength: 8)
                    if draft == nil {
                        Button("Add Budget") { startDraft() }
                            .buttonStyle(.bordered)
                    }
                }
                if budgets.isEmpty && draft == nil {
                    Hint("None. A budget caps one project's or one agent's API-equivalent spend on this Mac for a day or a month, and notifies you as it nears the cap and when it is reached. It can also deny new tool calls.")
                }
                ForEach(budgets) { budget in
                    row(budget)
                }
                if draft != nil {
                    Divider()
                    BudgetEditor(budget: Binding(get: { draft ?? Budget(scope: .agent(.claudeCode), period: .daily, capUSD: 10) },
                                                 set: { draft = $0 }))
                    HStack {
                        Spacer(minLength: 0)
                        Button("Cancel") { draft = nil }
                            .buttonStyle(.bordered)
                        Button("Add") { commitDraft() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                if budgets.contains(where: { $0.action == .deny }) || draft?.action == .deny {
                    Hint(BudgetText.denyHint)
                }
                if !budgets.isEmpty || draft != nil {
                    Hint("Budgets count this Mac's usage only. Alerts come once per budget and period at the warn share and at the cap, and follow the notification settings above.")
                }
            }
        }
        .onAppear { model.projectEdits.reload() }
        .task(id: model.budgetDraftRequested) { await openRequestedDraft() }
    }

    private func openRequestedDraft() async {
        guard model.budgetDraftRequested else { return }
        await model.projectEdits.loadProjects()
        if draft == nil { startDraft() }
        // Sections above can still grow while they load and push this card down again, hence the second scroll.
        for delay in [Duration.milliseconds(50), .milliseconds(400)] {
            try? await Task.sleep(for: delay)
            reveal()
        }
        model.budgetDraftRequested = false
    }

    private func row(_ budget: Budget) -> some View {
        let status = model.budgets.status(of: budget)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(status?.title ?? budget.title(projectName: projectName(budget)))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(BudgetText.summary(budget))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button { editing = editing == budget.id ? nil : budget.id } label: {
                    Image(systemName: editing == budget.id ? "chevron.up" : "pencil")
                }
                .buttonStyle(.borderless)
                .tooltip(editing == budget.id ? "Close" : "Edit")
                Button { remove(budget) } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .tooltip("Remove")
            }
            if editing == budget.id {
                BudgetEditor(budget: binding(for: budget))
            }
        }
    }

    private func projectName(_ budget: Budget) -> String? {
        guard case .project(let id) = budget.scope else { return nil }
        return model.projectEdits.projects.first { $0.id == id }?.title
    }

    private func binding(for budget: Budget) -> Binding<Budget> {
        let id = budget.id
        return Binding(get: { model.settings.budgets.first { $0.id == id } ?? budget },
                       set: { updated in
                           model.update { settings in
                               if let index = settings.budgets.firstIndex(where: { $0.id == id }) {
                                   settings.budgets[index] = updated
                               }
                           }
                       })
    }

    private func remove(_ budget: Budget) {
        if editing == budget.id { editing = nil }
        model.update { $0.budgets.removeAll { $0.id == budget.id } }
    }

    private func startDraft() {
        let project = model.projectEdits.projects.filter(\.acceptsLocalSessions).first
        draft = Budget(scope: project.map { .project($0.id) } ?? .agent(.claudeCode), period: .daily, capUSD: 10)
        editing = nil
    }

    private func commitDraft() {
        guard let draft, draft.isValid else { return }
        model.update { $0.budgets.append(draft) }
        self.draft = nil
    }
}

enum BudgetText {
    static let denyHint = "Deny works for Claude Code, Copilot CLI and Antigravity CLI while they are connected under Agents; Codex CLI and Qwen Code only alert. Copilot in JetBrains runs Copilot CLI's hooks, so a deny may reach it too. Agents ask Hoply before each tool call, so when Hoply isn't running the tool runs."

    static func cap(_ usd: Double) -> String {
        usd == usd.rounded() ? String(format: "%.0f", usd) : String(format: "%.2f", usd)
    }

    static func summary(_ budget: Budget) -> String {
        let period = budget.period == .daily ? "per day" : "per month"
        let action = budget.action == .deny ? "denies tool calls" : "alerts only"
        return "$\(cap(budget.capUSD)) \(period) · warns at \(Int((budget.warnShare * 100).rounded()))% · \(action)"
    }
}

private struct BudgetEditor: View {
    @Environment(AppModel.self) private var model
    @Binding var budget: Budget

    private static func onlyAlerts(_ scope: Budget.Scope) -> Bool {
        !Budget(scope: scope, period: .daily, capUSD: 1).canDeny
    }

    private static let agents: [AgentSource] = [.claudeCode, .copilotCLI, .codexCLI, .antigravityCLI, .qwenCode]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledRow("Applies to") {
                Picker("Applies to", selection: $budget.scope) {
                    let projects = model.projectEdits.projects.filter(\.acceptsLocalSessions)
                        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                    if case .project(let id) = budget.scope, !projects.contains(where: { $0.id == id }) {
                        Text("Project").tag(budget.scope)
                    }
                    Section("Projects") {
                        ForEach(projects) { Text($0.title).tag(Budget.Scope.project($0.id)) }
                    }
                    Section("Agents") {
                        ForEach(Self.agents, id: \.self) { Text($0.displayName).tag(Budget.Scope.agent($0)) }
                    }
                }
                .labelsHidden()
                // Not `fixedSize`: the menu is as wide as its longest project name and would push the panel's edges out.
                .frame(width: 240, alignment: .leading)
                Spacer(minLength: 0)
            }
            LabeledRow("Period") {
                Picker("Period", selection: $budget.period) {
                    Text("Daily").tag(Budget.Period.daily)
                    Text("Monthly").tag(Budget.Period.monthly)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
            }
            LabeledRow("Cap") {
                Text("$")
                    .foregroundStyle(.secondary)
                CommitField("10", value: BudgetText.cap(budget.capUSD)) { text in
                    let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "")
                        .replacingOccurrences(of: ",", with: ".")
                    if let usd = Double(cleaned), usd.isFinite, usd > 0 { budget.capUSD = usd }
                    return BudgetText.cap(budget.capUSD)
                }
                .frame(width: 80)
                Text(budget.period == .daily ? "API-equivalent, per day" : "API-equivalent, per month")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            LabeledRow("Warn at") {
                CommitField("80", value: String(Int((budget.warnShare * 100).rounded()))) { text in
                    if let percent = Int(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "")),
                       (1...99).contains(percent) {
                        budget.warnShare = Double(percent) / 100
                    }
                    return String(Int((budget.warnShare * 100).rounded()))
                }
                .frame(width: 80)
                Text("% of the cap")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            LabeledRow("At the cap") {
                Picker("At the cap", selection: $budget.action) {
                    Text("Notify only").tag(Budget.Action.notify)
                    if !Self.onlyAlerts(budget.scope) || budget.action == .deny {
                        Text("Deny new tool calls").tag(Budget.Action.deny)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
            }
            if case .agent(let source) = budget.scope, Self.onlyAlerts(budget.scope) {
                Hint("\(source.displayName) only alerts: it can't deny tool calls.")
            }
        }
    }
}
