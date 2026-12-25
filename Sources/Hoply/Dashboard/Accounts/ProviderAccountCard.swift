import AgentKit
import SwiftUI

struct ProviderAccountCard: View {
    @Environment(AppModel.self) private var model
    let account: ProviderAccount
    let name: String
    let state: ProviderAccounts.State
    let now: Date

    @State private var newName: String?
    @State private var confirmingRemoval: Bool
    @FocusState private var naming: Bool

    init(account: ProviderAccount, name: String, state: ProviderAccounts.State, now: Date, newName: String? = nil,
         confirmingRemoval: Bool = false) {
        self.account = account
        self.name = name
        self.state = state
        self.now = now
        _newName = State(initialValue: newName)
        _confirmingRemoval = State(initialValue: confirmingRemoval)
    }

    var body: some View {
        Card(prominent: true, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                if confirmingRemoval {
                    removalConfirmation
                } else if newName != nil {
                    renameRow
                } else {
                    header
                }
                if let message = state.removalError {
                    warning(message, color: .red)
                }
                if let message = failure {
                    warning(message, color: .orange)
                }
                if let reading = state.reading {
                    Divider()
                    switch reading.value {
                    case .openRouter(let key):
                        OpenRouterKeyBody(reading: key, now: now)
                    case .deepSeek(let balance):
                        DeepSeekBalanceBody(reading: balance)
                    }
                    Hint(footnote(reading))
                } else if state.error == nil {
                    Text(state.isReading ? "Reading…" : "Not read yet")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var failure: String? {
        guard let message = state.error?.errorDescription else { return nil }
        guard let reading = state.reading else { return message }
        return "\(message). Showing what was read at \(Format.when(reading.readAt, now: now))."
    }

    private func footnote(_ reading: AccountReading) -> String {
        let note = "Not added to your agents' totals"
        return state.error == nil ? "Read at \(Format.when(reading.readAt, now: now)) · \(note)" : note
    }

    private var header: some View {
        HStack(spacing: 8) {
            IconTile(symbol: "key.horizontal", size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("\(account.provider.displayName) API key")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if state.isReading {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                newName = account.name
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .tooltip("Rename \(name)")
            Button { confirmingRemoval = true } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .tooltip("Remove \(name)")
        }
    }

    private var renameRow: some View {
        HStack(spacing: 8) {
            TextField(account.provider.displayName, text: Binding(get: { newName ?? "" }, set: { newName = $0 }))
                .textFieldStyle(.roundedBorder)
                .focused($naming)
                .onSubmit(rename)
                .onAppear { naming = true }
            Button("Cancel") { newName = nil }
                .buttonStyle(.bordered)
            Button("Save", action: rename)
                .buttonStyle(.borderedProminent)
        }
    }

    private func rename() {
        guard let newName else { return }
        model.renameProviderAccount(account.id, to: newName)
        self.newName = nil
    }

    private var removalConfirmation: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Remove \(name)?")
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Its key leaves the Keychain. The key itself stays valid at \(account.provider.displayName).")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { confirmingRemoval = false }
                    .buttonStyle(.bordered)
                Button("Remove") {
                    confirmingRemoval = false
                    model.removeProviderAccount(account.id)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
    }

    private func warning(_ message: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .foregroundStyle(color)
    }
}

private struct OpenRouterKeyBody: View {
    let reading: OpenRouterKeyReading
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("This key's spend")
            HStack(alignment: .top, spacing: 12) {
                Metric(value: reading.usageDaily.formatted, label: "Today")
                Metric(value: reading.usageWeekly.formatted, label: "This week")
                Metric(value: reading.usageMonthly.formatted, label: "This month")
            }
            Hint("OpenRouter counts days, weeks and months in UTC.")
            cap
            if let expiresAt = reading.expiresAt {
                Hint("\(expiresAt > now ? "Key expires" : "Key expired") \(Format.date(expiresAt))")
            }
        }
    }

    @ViewBuilder private var cap: some View {
        if let limit = reading.limit {
            VStack(alignment: .leading, spacing: 4) {
                let title = "Key cap \(limit.formatted)"
                if let fraction = reading.capUsedFraction, let remaining = reading.limitRemaining {
                    Meter(label: title, fraction: fraction, caption: "\(remaining.formatted) left")
                } else {
                    HStack {
                        Text(title)
                        Spacer()
                        Text("What is left is unknown")
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11, weight: .medium))
                }
                Hint(resetText)
            }
        } else {
            Text("No cap on this key")
                .font(.system(size: 11, weight: .medium))
        }
    }

    private var resetText: String {
        switch reading.limitReset {
        case nil: return "The cap never resets"
        case .daily: return "Resets daily"
        case .weekly: return "Resets weekly"
        case .monthly: return "Resets monthly"
        case .other: return "Resets on OpenRouter's schedule"
        }
    }
}

private struct DeepSeekBalanceBody: View {
    let reading: DeepSeekBalanceReading

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(reading.balances) { balance in
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("Account balance · \(balance.currency)")
                    Text(balance.total.formatted)
                        .font(.system(size: 22, weight: .semibold).monospacedDigit())
                    HStack(alignment: .top, spacing: 12) {
                        Metric(value: balance.toppedUp?.formatted ?? "–", label: "Topped up")
                        Metric(value: balance.granted?.formatted ?? "–", label: "Granted")
                    }
                }
            }
            if reading.isAvailable == false {
                Text("The balance is too low for API calls.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.red)
            }
        }
    }
}
