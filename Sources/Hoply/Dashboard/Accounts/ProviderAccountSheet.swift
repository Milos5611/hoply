import AgentKit
import SwiftUI

struct ProviderAccountSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable var draft: ProviderAccountDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Add provider account")
                    .font(.system(size: 17, weight: .bold))
                Text("Hoply shows what the provider reports for this key. The key is stored in your login Keychain, never in Hoply's settings.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 9) {
                row("Provider") {
                    Picker("Provider", selection: $draft.provider) {
                        ForEach(AccountProvider.allCases) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                row("Name") {
                    TextField("Optional", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                row("API key") {
                    SecureField("Paste the key", text: $draft.key)
                        .textFieldStyle(.roundedBorder)
                }
                row("") {
                    Link("Get a key at \(draft.provider.displayName)", destination: draft.provider.keyPageURL)
                        .font(.system(size: 11.5))
                }
            }
            .disabled(draft.isSaving)
            if let error = draft.error {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 10) {
                if draft.isSaving {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking the key…")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { model.providerAccounts.draft = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Add account") { model.saveProviderAccount(draft) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canSave)
            }
        }
        .font(.system(size: 12.5))
        .padding(20)
        .frame(width: 460)
    }

    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .frame(width: 70, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
