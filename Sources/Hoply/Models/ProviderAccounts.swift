import AgentKit
import AgentSystem
import Foundation
import Observation

@MainActor
@Observable
final class ProviderAccountDraft: Identifiable {
    var provider: AccountProvider {
        didSet { error = nil }
    }
    var name: String
    var key: String {
        didSet { error = nil }
    }
    var error: String?
    var isSaving = false

    init(provider: AccountProvider = .openrouter, name: String = "", key: String = "", error: String? = nil) {
        self.provider = provider
        self.name = name
        self.key = key
        self.error = error
    }

    var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSave: Bool { !trimmedKey.isEmpty && !isSaving }
}

@MainActor
@Observable
final class ProviderAccounts {
    struct State: Equatable {
        var reading: AccountReading?
        var error: ProviderAccountError?
        var lastAttempt: Date?
        var isReading = false
        var removalError: String?
    }

    private(set) var states: [String: State] = [:]
    var draft: ProviderAccountDraft?

    @ObservationIgnored private let client: ProviderAccountClient?
    @ObservationIgnored private var reads: [String: UUID] = [:]

    init(live: Bool = true) {
        client = live ? ProviderAccountClient() : nil
    }

    func state(of id: String) -> State { states[id] ?? State() }

    // The reads run in tasks of their own: a cancelled request would come back as unreachable.
    func read(_ accounts: [ProviderAccount], now: Date, manual: Bool = false) {
        guard let client else { return }
        for account in accounts where reads[account.id] == nil {
            let id = account.id
            guard ProviderAccountRefresh.isDue(lastAttempt: states[id]?.lastAttempt, now: now, manual: manual)
            else { continue }
            let token = UUID()
            reads[id] = token
            var state = state(of: id)
            state.lastAttempt = now
            state.isReading = true
            states[id] = state
            Task {
                let answer = await client.read(account)
                // A removed account must not get the late answer back.
                guard reads[id] == token else { return }
                reads[id] = nil
                record(answer, for: id)
            }
        }
    }

    func record(_ answer: Result<AccountReading, ProviderAccountError>, for id: String, attempted: Date? = nil) {
        var state = state(of: id)
        state.isReading = false
        if let attempted { state.lastAttempt = attempted }
        switch answer {
        case .success(let reading):
            state.reading = reading
            state.error = nil
        case .failure(let error):
            state.error = error
        }
        states[id] = state
    }

    func check(_ key: String, provider: AccountProvider) async -> Result<AccountReading, ProviderAccountError>? {
        await client?.check(key, provider: provider)
    }

    func saveKey(_ key: String, for id: String) async throws {
        try await client?.saveKey(key, for: id)
    }

    func deleteKey(for id: String) async throws {
        try await client?.deleteKey(for: id)
    }

    func noteRemovalFailure(_ message: String?, for id: String) {
        var state = state(of: id)
        state.removalError = message
        states[id] = state
    }

    func forget(_ id: String) {
        states[id] = nil
        reads[id] = nil
    }
}

extension ProviderAccounts {
    func show(_ states: [String: State]) {
        self.states = states
    }
}
