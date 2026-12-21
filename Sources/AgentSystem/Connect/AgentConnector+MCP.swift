import AgentKit
import Foundation

public struct MCPOutcome: Equatable, Sendable {
    public enum Change: Equatable, Sendable {
        case added
        case updated
        case removed
        case unchanged
        case leftForeign(String)
        case manual(String)
    }

    public let agent: ConnectableAgent
    public let path: String
    public let change: Change
    public var backupPath: String?
}

public struct AgentSetUp: Sendable {
    public let agent: ConnectableAgent
    public let hooks: Result<ConnectOutcome, AgentConnectorError>
    public let mcp: Result<MCPOutcome, AgentConnectorError>
}

extension AgentConnector {
    public var mcpRegistration: MCPRegistration { MCPRegistration(port: port) }

    public var claudeStatePath: String { (claudeCustomConfigDirectory ?? home) + "/.claude.json" }

    var claudeCustomConfigDirectory: String? {
        let named = !(environment[AgentFolder.claude.environmentKey] ?? "").isEmpty
        return named || claudeConfigDirectory != home + "/" + AgentFolder.claude.defaultName ? claudeConfigDirectory : nil
    }

    public func mcpConfigPath(for agent: ConnectableAgent) -> String {
        switch agent {
        case .claudeCode: return claudeStatePath
        case .copilotCLI: return copilotHome + "/" + MCPJSONConfig.copilotFileName
        case .codexCLI: return codexHome + "/" + CodexMCPConfig.fileName
        case .antigravityCLI: return antigravityConfigDirectory + "/" + MCPJSONConfig.antigravityFileName
        }
    }

    // Kept apart from `status(of:)`: a missing MCP entry must never make the hooks read as outdated, or the reverse.
    public func mcpStatus(of agent: ConnectableAgent) -> MCPStatus {
        isInstalled(agent) ? registrationStatus(of: agent) : .notInstalled
    }

    public func mcpStatuses() -> [ConnectableAgent: MCPStatus] {
        Dictionary(uniqueKeysWithValues: ConnectableAgent.allCases.map { ($0, mcpStatus(of: $0)) })
    }

    public func manualMCPCommand(for agent: ConnectableAgent, connecting: Bool = true) -> String? {
        guard agent == .claudeCode, claudeCLI == nil else { return nil }
        return connecting ? mcpRegistration.claudeAddCommand : mcpRegistration.claudeRemoveCommand
    }

    public func setUp(_ agent: ConnectableAgent, connecting: Bool) -> AgentSetUp {
        let hooks = Result { () throws(AgentConnectorError) in
            connecting ? try connect(agent) : try disconnect(agent)
        }
        let mcp = Result { () throws(AgentConnectorError) in
            connecting ? try connectMCP(agent) : try disconnectMCP(agent)
        }
        return AgentSetUp(agent: agent, hooks: hooks, mcp: mcp)
    }

    @discardableResult
    public func connectMCP(_ agent: ConnectableAgent) throws(AgentConnectorError) -> MCPOutcome {
        try changeMCP(agent, connecting: true)
    }

    @discardableResult
    public func disconnectMCP(_ agent: ConnectableAgent) throws(AgentConnectorError) -> MCPOutcome {
        try changeMCP(agent, connecting: false)
    }

    public func mcpAccessProblem(for agent: ConnectableAgent) -> AgentConnectorError? {
        guard agent != .claudeCode else { return nil }
        return accessProblem(for: agent, path: mcpConfigPath(for: agent), followingLink: true, adding: "its MCP server")
    }

    private func registrationStatus(of agent: ConnectableAgent) -> MCPStatus {
        let path = mcpConfigPath(for: agent)
        if agent == .claudeCode, edition.needsFolderGrants {
            let folder = FolderGrants.canonical((path as NSString).deletingLastPathComponent)
            guard grants.grants.contains(where: { $0.covers(folder, needsWrite: false) }) else { return .unknown }
        }
        if let problem = mcpAccessProblem(for: agent), case .linkOutsideGrant = problem.kind {
            return .unreadable(problem.message)
        }
        let data: Data?
        do {
            data = try Self.read(path)
        } catch {
            return .unreadable(error.message)
        }
        let status: MCPStatus
        if agent == .codexCLI {
            status = CodexMCPConfig(port: port).status(of: data)
        } else {
            guard let data else { return .notRegistered }
            do throws(SettingsJSONError) {
                status = jsonConfig(for: agent).status(of: try SettingsJSON.parse(data))
            } catch {
                return .unreadable(Self.unreadable(path, error).message)
            }
        }
        guard case .unreadable(let reason) = status else { return status }
        return .unreadable("\(Self.display(path)) \(reason).")
    }

    private func jsonConfig(for agent: ConnectableAgent) -> MCPJSONConfig {
        let style: MCPJSONConfig.Style = switch agent {
        case .claudeCode: .claudeCode
        case .antigravityCLI: .antigravityCLI
        case .copilotCLI, .codexCLI: .copilotCLI
        }
        return MCPJSONConfig(style: style, port: port)
    }

    private func changeMCP(_ agent: ConnectableAgent,
                           connecting: Bool) throws(AgentConnectorError) -> MCPOutcome {
        if agent == .claudeCode { return try changeClaudeMCP(connecting: connecting) }
        if let problem = mcpAccessProblem(for: agent) { throw problem }
        let path = mcpConfigPath(for: agent)
        let status = registrationStatus(of: agent)
        if case .foreign(let other) = status {
            if connecting { try refuse(status, path: path) }
            return MCPOutcome(agent: agent, path: path, change: .leftForeign(other))
        }
        let outcome = agent == .codexCLI
            ? try editCodexConfig(connecting: connecting)
            : try editJSONServers(agent, connecting: connecting)
        guard outcome.changed else { return MCPOutcome(agent: agent, path: path, change: .unchanged) }
        let change: MCPOutcome.Change = !connecting ? .removed : status == .outdated ? .updated : .added
        return MCPOutcome(agent: agent, path: path, change: change, backupPath: outcome.backupPath)
    }

    private func editCodexConfig(connecting: Bool) throws(AgentConnectorError) -> ConnectOutcome {
        let path = mcpConfigPath(for: .codexCLI)
        let config = CodexMCPConfig(port: port)
        return try edit(.codexCLI, path: path) { data throws(AgentConnectorError) in
            do throws(CodexMCPError) {
                return connecting ? try config.connect(data) : try config.disconnect(data)
            } catch {
                let advice = connecting
                    ? "Add the \(MCPRegistration.serverName) server by hand; as its own table it is:\n\(config.snippet)"
                    : "Remove the \(MCPRegistration.serverName) server from it yourself."
                throw AgentConnectorError(kind: .unreadable, path: path,
                                          message: "\(Self.display(path)) \(error.reason). \(advice)")
            }
        }
    }

    private func editJSONServers(_ agent: ConnectableAgent,
                                 connecting: Bool) throws(AgentConnectorError) -> ConnectOutcome {
        let path = mcpConfigPath(for: agent)
        let config = jsonConfig(for: agent)
        return try edit(agent, path: path) { data throws(AgentConnectorError) in
            let file: [String: Any]
            do throws(SettingsJSONError) {
                file = try data.map(SettingsJSON.parse) ?? [:]
            } catch {
                throw Self.unreadable(path, error)
            }
            if case .unreadable(let reason) = config.status(of: file) {
                throw AgentConnectorError(kind: .unreadable, path: path,
                                          message: "\(Self.display(path)) \(reason); fix it first.")
            }
            return (connecting ? config.connect(file) : config.disconnect(file)).map(SettingsJSON.encode)
        }
    }

    private func refuse(_ status: MCPStatus, path: String) throws(AgentConnectorError) {
        guard case .foreign(let other) = status else { return }
        throw AgentConnectorError(
            kind: .unreadable, path: path,
            message: "\(Self.display(path)) already has a server named \(MCPRegistration.serverName) that isn't "
                + "Hoply's (\(other)). Rename or remove it, then connect again.")
    }

    var claudeCLI: ClaudeCodeCLI? {
        guard edition.runsAgentCommands,
              let executable = (claudeCandidates + ClaudeCodeCLI.pathCandidates(environment))
                  .first(where: ClaudeCodeCLI.isProgram) else {
            return nil
        }
        return ClaudeCodeCLI(executable: executable, environment: ClaudeCodeCLI.childEnvironment(
            from: environment, executable: executable, home: home, configDirectory: claudeCustomConfigDirectory))
    }

    // Only `claude` writes `.claude.json`: running sessions rewrite it all the time.
    private func changeClaudeMCP(connecting: Bool) throws(AgentConnectorError) -> MCPOutcome {
        let path = claudeStatePath
        let registration = mcpRegistration
        let status = registrationStatus(of: .claudeCode)
        func outcome(_ change: MCPOutcome.Change) -> MCPOutcome {
            MCPOutcome(agent: .claudeCode, path: path, change: change)
        }
        switch status {
        case .registered where connecting, .notRegistered where !connecting:
            return outcome(.unchanged)
        case .foreign(let other):
            if connecting { try refuse(status, path: path) }
            return outcome(.leftForeign(other))
        case .unreadable(let reason):
            throw AgentConnectorError(kind: .unreadable, path: path, message: reason)
        default:
            break
        }
        let replacing = connecting && status == .outdated
        var steps = [connecting ? registration.claudeAddArguments : registration.claudeRemoveArguments]
        if replacing { steps.insert(registration.claudeRemoveArguments, at: 0) }
        func command(from index: Int) -> String {
            steps[index...].map { (["claude"] + $0).joined(separator: " ") }.joined(separator: " && ")
        }
        guard let cli = claudeCLI else { return outcome(.manual(command(from: 0))) }
        for (index, arguments) in steps.enumerated() {
            if let failure = cli.run(arguments) {
                throw AgentConnectorError(
                    kind: .writeFailed, path: path,
                    message: "`claude \(arguments.prefix(2).joined(separator: " "))` failed (\(failure)). "
                        + "Run it yourself: \(command(from: index))")
            }
        }
        return outcome(!connecting ? .removed : replacing ? .updated : .added)
    }
}
