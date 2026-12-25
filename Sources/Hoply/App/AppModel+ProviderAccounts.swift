import AgentKit
import Foundation

extension AppModel {
    func beginAddingProviderAccount() {
        providerAccounts.draft = ProviderAccountDraft()
    }

    func saveProviderAccount(_ draft: ProviderAccountDraft) {
        guard draft.canSave else { return }
        let key = draft.trimmedKey
        let account = ProviderAccount(provider: draft.provider,
                                      name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines))
        let attempted = clock.now
        draft.isSaving = true
        draft.error = nil
        Task {
            defer { draft.isSaving = false }
            // A sheet cancelled while the key was being checked must store nothing.
            guard let answer = await providerAccounts.check(key, provider: account.provider),
                  providerAccounts.draft === draft else { return }
            if case .failure(let error) = answer, error.kind == .keyRejected {
                draft.error = error.errorDescription
                return
            }
            do {
                try await providerAccounts.saveKey(key, for: account.id)
            } catch {
                draft.error = "The key could not be saved to the Keychain: \(error.localizedDescription)"
                return
            }
            guard providerAccounts.draft === draft else {
                try? await providerAccounts.deleteKey(for: account.id)
                return
            }
            // Read at save time: other settings may have changed while the provider was answering.
            var updated = settings
            updated.providerAccounts.append(account)
            providerAccounts.record(answer, for: account.id, attempted: attempted)
            apply(updated)
            providerAccounts.draft = nil
        }
    }

    func renameProviderAccount(_ id: String, to name: String) {
        var updated = settings
        guard let index = updated.providerAccounts.firstIndex(where: { $0.id == id }) else { return }
        updated.providerAccounts[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        apply(updated)
    }

    func removeProviderAccount(_ id: String) {
        providerAccounts.noteRemovalFailure(nil, for: id)
        Task {
            do {
                try await providerAccounts.deleteKey(for: id)
            } catch {
                providerAccounts.noteRemovalFailure(
                    "Not removed: the key could not be deleted from the Keychain. \(error.localizedDescription)", for: id)
                return
            }
            var updated = settings
            updated.providerAccounts.removeAll { $0.id == id }
            apply(updated)
            providerAccounts.forget(id)
        }
    }

    func dashboardOpened() {
        if history.page == .limits { limitsOpened() }
    }

    func limitsOpened() {
        readProviderAccounts(manual: false)
    }

    func refreshProviderAccounts() {
        readProviderAccounts(manual: true)
    }

    // While sample data covers the Dashboard, the accounts aren't on screen.
    private func readProviderAccounts(manual: Bool) {
        guard sample == nil else { return }
        providerAccounts.read(settings.providerAccounts, now: clock.now, manual: manual)
    }
}
