import AgentKit
import AgentSystem
import Foundation
import Observation

@MainActor
@Observable
final class AgentConnections {
    enum Nudge: Equatable {
        case connect([ConnectableAgent])
        case update([ConnectableAgent])
    }

    struct Notice: Equatable {
        var text: String
        var detail: String?
        var isError = false
        var command: String?
    }

    // Connect and Disconnect do two things per agent, the hooks and the MCP server, and either can fail alone.
    struct Attempt: Sendable {
        var hooks: Result<ConnectOutcome, AgentConnectorError>?
        var mcp: Result<MCPOutcome, AgentConnectorError>?

        var errors: [AgentConnectorError] {
            var errors: [AgentConnectorError] = []
            if case .failure(let error)? = hooks { errors.append(error) }
            if case .failure(let error)? = mcp { errors.append(error) }
            return errors
        }

        var changedHooks: ConnectOutcome? {
            if case .success(let outcome)? = hooks, outcome.changed { return outcome }
            return nil
        }

        var changedMCP: MCPOutcome? {
            guard case .success(let outcome)? = mcp else { return nil }
            switch outcome.change {
            case .added, .updated, .removed: return outcome
            case .unchanged, .leftForeign, .manual: return nil
            }
        }

        var changed: Bool { changedHooks != nil || changedMCP != nil }

        // A retry reads "nothing to change" for the half the first try already did; its notice must not be lost.
        func retried(_ newer: Attempt) -> Attempt {
            var result = newer
            if changedHooks != nil, newer.changedHooks == nil, case .success? = newer.hooks { result.hooks = hooks }
            if changedMCP != nil, newer.changedMCP == nil, case .success? = newer.mcp { result.mcp = mcp }
            return result
        }
    }

    private struct Reading: Sendable {
        var statuses: [ConnectableAgent: ConnectionStatus] = [:]
        var access: [AgentFolder: FolderAccess] = [:]
        var problems: [ConnectableAgent: AgentConnectorError.Kind] = [:]
        var claudeHooksTwice = false
        var mcpStatuses: [ConnectableAgent: MCPStatus] = [:]
        var mcpCommands: [ConnectableAgent: String] = [:]
        var mcpAsking: Set<ConnectableAgent> = []
    }

    static let dismissedKey = "HoplyAgentsNudgeDismissed"
    static let folderCardDismissedKey = "HoplyFolderAccessDismissed"

    private(set) var statuses: [ConnectableAgent: ConnectionStatus] = [:]
    private(set) var access: [AgentFolder: FolderAccess] = [:]
    private(set) var problems: [ConnectableAgent: AgentConnectorError.Kind] = [:]
    private(set) var claudeHooksTwice = false
    // Kept apart from `statuses`: budget enforcement and Away mode read the hooks alone.
    private(set) var mcpStatuses: [ConnectableAgent: MCPStatus] = [:]
    private(set) var mcpCommands: [ConnectableAgent: String] = [:]
    private(set) var mcpAsking: Set<ConnectableAgent> = []
    private(set) var mcpNotices: [ConnectableAgent: Notice] = [:]
    private(set) var running: ConnectableAgent?
    private(set) var isBusy = false
    private(set) var notices: [ConnectableAgent: Notice] = [:]
    private(set) var folderNotices: [AgentFolder: Notice] = [:]
    private(set) var dismissed: String?
    private(set) var folderCardDismissed: String?

    @ObservationIgnored var settings: () -> AppSettings = { AppSettings() }
    @ObservationIgnored var onStatusesChanged: (() -> Void)?
    @ObservationIgnored private let isLive: Bool
    @ObservationIgnored private var epoch = 0

    init(live: Bool = true) {
        isLive = live
        guard live else { return }
        dismissed = UserDefaults.standard.string(forKey: Self.dismissedKey)
        folderCardDismissed = UserDefaults.standard.string(forKey: Self.folderCardDismissedKey)
    }

    var connector: AgentConnector {
        guard isLive else { return AgentConnector(settings: settings(), environment: [:], home: PreviewData.home) }
        return AgentConnector(settings: settings())
    }

    func status(of agent: ConnectableAgent) -> ConnectionStatus? { statuses[agent] }

    func access(of agent: ConnectableAgent) -> FolderAccess? { access[agent.folder] }

    var connectable: [ConnectableAgent] {
        ConnectableAgent.allCases.filter { agent in
            switch statuses[agent] {
            case .notConnected?, .outdated?: true
            case .unreadable?: problems[agent] != nil
            case nil: access[agent.folder]?.asksForGrant == true
            case .connected?, .notInstalled?: false
            }
        }
    }

    var needingAccess: [ConnectableAgent] {
        ConnectableAgent.allCases.filter { statuses[$0] != .notInstalled && access[$0.folder]?.asksForGrant == true }
    }

    var showsFolderCard: Bool {
        guard !access.isEmpty, folderSignature != folderCardDismissed else { return false }
        if !needingAccess.isEmpty { return true }
        return access.values.allSatisfy { $0 == .notFound }
    }

    private var folderSignature: String {
        AgentFolder.allCases.map { folder in
            let kind = switch access[folder] {
            case nil: "unknown"
            case .notNeeded: "not-needed"
            case .granted: "granted"
            case .missing: "missing"
            case .notFound: "not-found"
            case .elsewhere: "elsewhere"
            case .readOnly: "read-only"
            case .broken: "broken"
            }
            return "\(folder.rawValue)=\(kind)"
        }.joined(separator: ",")
    }

    func dismissFolderCard() {
        folderCardDismissed = folderSignature
        if isLive { UserDefaults.standard.set(folderCardDismissed, forKey: Self.folderCardDismissedKey) }
    }

    func note(_ notice: Notice?, for agent: ConnectableAgent) {
        notices[agent] = notice
    }

    func note(_ notice: Notice?, for folder: AgentFolder) {
        folderNotices[folder] = notice
    }

    var nudge: Nudge? {
        guard let problem = problem, signature != dismissed else { return nil }
        return problem
    }

    private var problem: Nudge? {
        let outdated = ConnectableAgent.allCases.filter { statuses[$0] == .outdated }
        if !outdated.isEmpty { return .update(outdated) }
        guard !statuses.values.contains(.connected) else { return nil }
        let installed = ConnectableAgent.allCases.filter { statuses[$0].map { $0 != .notInstalled } ?? false }
        return installed.isEmpty ? nil : .connect(installed)
    }

    private var signature: String {
        ConnectableAgent.allCases.map { agent in
            let kind = switch statuses[agent] {
            case nil: "unknown"
            case .notInstalled: "not-installed"
            case .notConnected: "not-connected"
            case .connected: "connected"
            case .outdated: "outdated"
            case .unreadable: "unreadable"
            }
            return "\(agent.rawValue)=\(kind)"
        }.joined(separator: ",")
    }

    func dismissNudge() {
        dismissed = signature
        if isLive { UserDefaults.standard.set(dismissed, forKey: Self.dismissedKey) }
    }

    func refresh() {
        Task { await reload() }
    }

    func settingsChanged() {
        notices = [:]
        mcpNotices = [:]
        refresh()
    }

    func begin(_ agents: [ConnectableAgent]) -> Bool {
        guard isLive, !isBusy, running == nil else { return false }
        isBusy = true
        for agent in agents {
            notices[agent] = nil
            mcpNotices[agent] = nil
        }
        return true
    }

    func end() {
        isBusy = false
    }

    func accessProblems(for agents: [ConnectableAgent]) async -> [ConnectableAgent: AgentConnectorError] {
        let connector = connector
        return await Task.detached {
            var problems: [ConnectableAgent: AgentConnectorError] = [:]
            for agent in agents { problems[agent] = connector.accessProblem(for: agent) }
            return problems
        }.value
    }

    // Off the main actor: registering Claude Code's MCP server runs `claude`, which can take a while.
    func attempt(_ agent: ConnectableAgent, connecting: Bool, mcpOnly: Bool) async -> Attempt {
        running = agent
        defer { running = nil }
        let connector = connector
        return await Task.detached { () -> Attempt in
            guard mcpOnly else {
                let setUp = connector.setUp(agent, connecting: connecting)
                return Attempt(hooks: setUp.hooks, mcp: setUp.mcp)
            }
            return Attempt(mcp: Result { () throws(AgentConnectorError) in
                connecting ? try connector.connectMCP(agent) : try connector.disconnectMCP(agent)
            })
        }.value
    }

    func finish(_ agent: ConnectableAgent, _ attempt: Attempt, connecting: Bool) {
        var found = Self.notices(for: attempt, agent: agent, connecting: connecting)
        // A note left by the folder panel (a wrong pick) says more than the error that opened it.
        if let picked = notices[agent] {
            if found.mcp?.isError == true { found.mcp = picked } else { found.hooks = picked }
        }
        notices[agent] = found.hooks
        mcpNotices[agent] = found.mcp
    }

    // A read that started before a write (or before a folder or port change) must not overwrite a newer one.
    func reload() async {
        guard isLive else { return }
        epoch += 1
        let started = epoch
        let connector = connector
        let settings = settings()
        let found = await Task.detached { Self.read(connector, settings: settings) }.value
        guard started == epoch else { return }
        if found.statuses != statuses {
            statuses = found.statuses
            onStatusesChanged?()
        }
        if found.access != access { access = found.access }
        if found.problems != problems { problems = found.problems }
        if found.claudeHooksTwice != claudeHooksTwice { claudeHooksTwice = found.claudeHooksTwice }
        if found.mcpStatuses != mcpStatuses { mcpStatuses = found.mcpStatuses }
        // The user ran the command a notice asked for.
        for (agent, notice) in mcpNotices where notice.command != nil && found.mcpStatuses[agent] == .notRegistered {
            mcpNotices[agent] = nil
        }
        if found.mcpCommands != mcpCommands { mcpCommands = found.mcpCommands }
        if found.mcpAsking != mcpAsking { mcpAsking = found.mcpAsking }
    }

    // Sandboxed, reading an ungranted folder is a denial: status comes only from folders Hoply may read, and a
    // missing status means installed but not readable.
    private nonisolated static func read(_ connector: AgentConnector, settings: AppSettings) -> Reading {
        var reading = Reading(access: FolderGrants.shared.access(settings: settings))
        for agent in ConnectableAgent.allCases {
            let access = reading.access[agent.folder] ?? .notNeeded
            guard access.allowsReading || !connector.isInstalled(agent) else { continue }
            reading.statuses[agent] = connector.status(of: agent)
            reading.mcpStatuses[agent] = connector.mcpStatus(of: agent)
        }
        for agent in ConnectableAgent.allCases {
            guard var command = connector.manualMCPCommand(for: agent) else { continue }
            // `claude mcp add` refuses a name that exists, so an old port is removed first.
            if reading.mcpStatuses[agent] == .outdated {
                command = connector.mcpRegistration.claudeRemoveCommand + " && " + command
            }
            reading.mcpCommands[agent] = command
        }
        guard connector.edition.needsFolderGrants else { return reading }
        for agent in ConnectableAgent.allCases where reading.statuses[agent] != .notInstalled {
            reading.problems[agent] = connector.accessProblem(for: agent)?.kind
            if reading.statuses[agent] != nil, connector.mcpAccessProblem(for: agent) != nil {
                reading.mcpAsking.insert(agent)
            }
        }
        if reading.access[.claude]?.allowsReading == true,
           let data = try? Data(contentsOf: URL(fileURLWithPath: connector.claudeSettingsPath)),
           let file = try? SettingsJSON.parse(data) {
            reading.claudeHooksTwice = ClaudeCodePlugin.isInstalledTwice(inSettings: file)
        }
        return reading
    }

    private static func notices(for attempt: Attempt, agent: ConnectableAgent,
                                connecting: Bool) -> (hooks: Notice?, mcp: Notice?) {
        var mcp: Notice?
        switch attempt.mcp {
        case .failure(let error)?:
            mcp = Notice(text: error.message, isError: true)
        case .success(let outcome)?:
            if case .leftForeign = outcome.change {
                mcp = Notice(text: "The server named hoply in \(Format.path(outcome.path)) isn't Hoply's, so it was left alone.")
            }
            // On connect the card's line shows the command for as long as the server isn't registered.
            if case .manual(let command) = outcome.change, !connecting {
                mcp = Notice(text: "Hoply can't remove the MCP server here. If you added it, run:", command: command)
            }
        case nil:
            break
        }
        if case .failure(let error)? = attempt.hooks {
            let other = attempt.changedMCP.map { restartNotice(agent, hooks: nil, mcp: $0, connecting: connecting) }
            return (Notice(text: error.message, isError: true), mcp ?? other)
        }
        guard attempt.changed else { return (nil, mcp) }
        return (restartNotice(agent, hooks: attempt.changedHooks, mcp: attempt.changedMCP, connecting: connecting), mcp)
    }

    private static func restartNotice(_ agent: ConnectableAgent, hooks: ConnectOutcome?, mcp: MCPOutcome?,
                                      connecting: Bool) -> Notice {
        let detail = hooks?.backupPath.map { "The previous file was backed up to \(Format.path($0))." }
            ?? hooks?.renamedPath.map { "The hooks file was renamed to \(Format.path($0))." }
            ?? mcp?.backupPath.map { "The previous file was backed up to \(Format.path($0))." }
        // Codex runs a hook only after the user has reviewed and trusted it.
        if agent == .codexCLI, connecting, hooks != nil {
            return Notice(text: "Run /hooks in Codex and trust Hoply's hooks, then restart running sessions.",
                          detail: detail)
        }
        let what = hooks == nil ? "the MCP server" : mcp == nil ? "the hooks" : "the hooks and MCP server"
        let verb = connecting ? "load" : "drop"
        return Notice(text: "Restart running \(agent.displayName) sessions to \(verb) \(what).", detail: detail)
    }

    func show(statuses: [ConnectableAgent: ConnectionStatus], notices: [ConnectableAgent: Notice] = [:],
              running: ConnectableAgent? = nil) {
        self.statuses = statuses
        self.notices = notices
        self.running = running
    }

    func show(mcp statuses: [ConnectableAgent: MCPStatus], commands: [ConnectableAgent: String] = [:],
              notices: [ConnectableAgent: Notice] = [:]) {
        mcpStatuses = statuses
        mcpCommands = commands
        mcpNotices = notices
    }

    func show(access: [AgentFolder: FolderAccess], notices: [AgentFolder: Notice] = [:],
              problems: [ConnectableAgent: AgentConnectorError.Kind] = [:], claudeHooksTwice: Bool = false) {
        self.access = access
        folderNotices = notices
        self.problems = problems
        self.claudeHooksTwice = claudeHooksTwice
    }
}
