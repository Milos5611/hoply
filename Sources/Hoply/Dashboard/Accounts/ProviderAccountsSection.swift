import AgentKit
import SwiftUI

struct ProviderAccountsSection: View {
    @Environment(AppModel.self) private var model
    let now: Date

    var body: some View {
        let accounts = model.settings.providerAccounts
        @Bindable var store = model.providerAccounts
        VStack(alignment: .leading, spacing: 12) {
            if accounts.isEmpty {
                empty
            } else {
                header(accounts)
                grid(accounts)
                Hint("These amounts are what each provider reports for the key. Calls your agents made with it are already in Hoply's totals.")
                    .padding(.horizontal, 2)
            }
        }
        .padding(.top, 6)
        .sheet(item: $store.draft) { draft in
            ProviderAccountSheet(draft: draft)
        }
    }

    private var empty: some View {
        Card(prominent: true, padding: 14) {
            HStack(spacing: 12) {
                IconTile(symbol: "key.horizontal")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Provider accounts")
                        .font(.system(size: 13, weight: .semibold))
                    Text("See what an OpenRouter or DeepSeek key has spent or has left.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                addButton
            }
        }
    }

    private func header(_ accounts: [ProviderAccount]) -> some View {
        HStack(spacing: 8) {
            IconTile(symbol: "key.horizontal", size: 22)
            Text("Provider accounts")
                .font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 12)
            addButton
            Button { model.refreshProviderAccounts() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .buttonStyle(.bordered)
                .disabled(accounts.allSatisfy { model.providerAccounts.state(of: $0.id).isReading })
        }
        .padding(.horizontal, 2)
    }

    private var addButton: some View {
        Button("Add account…") { model.beginAddingProviderAccount() }
            .buttonStyle(.bordered)
            .disabled(model.isSampleData)
    }

    private func grid(_ accounts: [ProviderAccount]) -> some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(Array(stride(from: 0, to: accounts.count, by: 2)), id: \.self) { start in
                GridRow {
                    ForEach(accounts[start..<min(start + 2, accounts.count)]) { account in
                        ProviderAccountCard(account: account, name: account.displayName(in: accounts),
                                            state: model.providerAccounts.state(of: account.id), now: now)
                    }
                    if start + 1 == accounts.count {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    }
                }
            }
        }
    }
}
