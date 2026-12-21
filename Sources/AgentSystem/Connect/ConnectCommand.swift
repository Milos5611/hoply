import AgentKit
import Foundation

public enum ConnectCommand {
    public static let usage = "Usage: Hoply --connect|--disconnect [claude-code] [copilot-cli] [codex-cli] [antigravity-cli]"

    private static let helpFlags: Set<String> = ["--help", "-h"]

    public static func isRequested(_ arguments: [String]) -> Bool {
        arguments.contains("--connect") || arguments.contains("--disconnect") || !helpFlags.isDisjoint(with: arguments)
    }

    public static let help = """
    \(usage)
           Hoply --help

    Adds Hoply's hooks and its MCP server to each agent's own config, or removes them.
    With no agent named: every agent found on this Mac.

    Agents:
      claude-code      hooks in settings.json; MCP server through `claude mcp add --scope user`
      copilot-cli      hooks/hoply.json and mcp-config.json
      codex-cli        hooks.json and config.toml
      antigravity-cli  config/hooks.json and config/mcp_config.json

    Environment:
      HOPLY_PORT         Hoply's port (default: the saved setting, else 4318)
      CLAUDE_CONFIG_DIR  Claude Code's folder (default ~/.claude)
      COPILOT_HOME       Copilot CLI's folder (default ~/.copilot)
      CODEX_HOME         Codex CLI's folder (default ~/.codex)
      HOPLY_GEMINI_HOME  Antigravity CLI's folder (default ~/.gemini; agy itself reads no variable)

    Exit codes:
      0  everything asked for is done
      1  a part failed or has to be done by hand; the line on stderr says which and how
      2  wrong arguments or HOPLY_PORT

    Output: one line per agent for its hooks and one for its MCP server, then a "Next:" line for each step
    that is still the user's. Hoply has to be running for the hooks and the MCP server to work.
    The Mac App Store edition connects only from its window.
    """

    public static func run(arguments: [String],
                           environment: [String: String] = ProcessInfo.processInfo.environment,
                           settings: AppSettings,
                           home: String = UserHome.path,
                           edition: Edition = .current,
                           claudeCandidates: [String]? = nil,
                           now: @escaping @Sendable () -> Date = { Date() },
                           output: (String) -> Void = { print($0) },
                           errors: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }) -> Int32 {
        guard helpFlags.isDisjoint(with: arguments) else {
            output(help)
            return 0
        }
        guard let flag = arguments.first, flag == "--connect" || flag == "--disconnect" else {
            errors(usage)
            return 2
        }
        guard edition.agentConfigWrites == .always else {
            errors(refusal(connecting: flag == "--connect", environment: environment, settings: settings))
            return 1
        }
        let connecting = flag == "--connect"
        var named: [ConnectableAgent] = []
        for name in arguments.dropFirst() {
            guard let agent = ConnectableAgent(rawValue: name) else {
                let known = ConnectableAgent.allCases.map(\.rawValue).joined(separator: ", ")
                errors("Unknown agent \"\(name)\" (known: \(known)).\n\(usage)")
                return 2
            }
            if !named.contains(agent) { named.append(agent) }
        }

        let port: Int
        if let raw = environment["HOPLY_PORT"], !raw.isEmpty {
            guard let value = Int(raw), HoplyEndpoint.isValidPort(value) else {
                errors("HOPLY_PORT must be a port number from 1 to 65535, not \"\(raw)\".")
                return 2
            }
            port = value
        } else {
            guard HoplyEndpoint.isValidPort(settings.port) else {
                errors("The saved port \(settings.port) is not valid; set HOPLY_PORT.")
                return 2
            }
            port = settings.port
        }

        // An explicit environment variable wins over the app's saved folder. `agy` has no variable of its own, so a run
        // that names other agents' scratch folders but not `HOPLY_GEMINI_HOME` leaves the real ~/.gemini alone.
        let connector = AgentConnector(
            claudeConfigDirectory: directory(.claude, settings: settings, environment: environment, home: home),
            copilotHome: directory(.copilot, settings: settings, environment: environment, home: home),
            codexHome: directory(.codex, settings: settings, environment: environment, home: home),
            geminiHome: directory(.gemini, settings: settings, environment: environment, home: home),
            port: port, edition: edition, home: home, environment: environment,
            claudeCandidates: claudeCandidates, now: now)

        var failed = false
        var done: [AgentSetUp] = []
        for agent in named.isEmpty ? ConnectableAgent.allCases : named {
            if named.isEmpty, !connector.isInstalled(agent) {
                output("\(agent.displayName): not found, skipped")
                continue
            }
            if named.isEmpty, skippedInScratchRun(environment).contains(agent.folder) {
                output("\(agent.displayName): skipped, set \(agent.folder.environmentKey) for a scratch copy too")
                continue
            }
            let setUp = connector.setUp(agent, connecting: connecting)
            done.append(setUp)
            switch setUp.hooks {
            case .success(let outcome):
                output(line(for: outcome, connecting: connecting, endpoint: HoplyEndpoint.baseURL(port: port)))
            case .failure(let error):
                errors("\(agent.displayName) hooks: \(error.message)")
                failed = true
            }
            switch setUp.mcp {
            case .success(let outcome):
                if case .manual(let command) = outcome.change {
                    errors("\(agent.displayName) MCP server: not \(connecting ? "registered" : "removed"), Hoply can't "
                           + "run `claude` here. Run: \(command)")
                    failed = true
                } else {
                    output(line(for: outcome, connecting: connecting, url: connector.mcpRegistration.url))
                }
            case .failure(let error):
                errors("\(agent.displayName) MCP server: \(error.message)")
                failed = true
            }
        }
        for step in nextSteps(after: done, connecting: connecting, url: connector.mcpRegistration.url) {
            output("Next: \(step)")
        }
        return failed ? 1 : 0
    }

    private static func refusal(connecting: Bool, environment: [String: String], settings: AppSettings) -> String {
        let port = environment["HOPLY_PORT"].flatMap { Int($0) } ?? settings.port
        let registration = MCPRegistration(port: HoplyEndpoint.isValidPort(port) ? port : HoplyEndpoint.defaultPort)
        let verb = connecting ? "Connect" : "Disconnect"
        let command = connecting ? registration.claudeAddCommand : registration.claudeRemoveCommand
        return "This Mac App Store edition of Hoply connects agents only from its window, where macOS asks the user to "
            + "allow each agent's folder, so a command can't do it. Ask the user to open Hoply, then Settings → Agents, "
            + "and click \(verb) on each agent. Claude Code's MCP server is the one part to run as a command: \(command)"
    }

    private static func nextSteps(after done: [AgentSetUp], connecting: Bool, url: String) -> [String] {
        var restart: [ConnectableAgent] = []
        var trustCodex = false
        var registered = false
        for setUp in done {
            var changed = false
            if case .success(let hooks) = setUp.hooks, hooks.changed {
                changed = true
                if setUp.agent == .codexCLI, connecting { trustCodex = true }
            }
            if case .success(let mcp) = setUp.mcp {
                switch mcp.change {
                case .added, .updated:
                    changed = true
                    registered = true
                case .removed:
                    changed = true
                case .unchanged, .leftForeign, .manual:
                    break
                }
            }
            if changed { restart.append(setUp.agent) }
        }
        var steps: [String] = []
        if trustCodex { steps.append("run /hooks in Codex and trust Hoply's hooks.") }
        if !restart.isEmpty {
            steps.append("restart running \(restart.map(\.displayName).joined(separator: ", ")) sessions.")
        }
        if registered {
            steps.append("keep Hoply open, it serves the MCP server at \(url).")
            steps.append("an agent may ask before it first uses a Hoply tool; the user approves it there.")
        }
        return steps
    }

    // A run that points other agents at scratch folders must not fall back to a real folder only Hoply's variable moves.
    public static func skippedInScratchRun(_ environment: [String: String]) -> Set<AgentFolder> {
        func isSet(_ folder: AgentFolder) -> Bool { !(environment[folder.environmentKey] ?? "").isEmpty }
        return Set(AgentFolder.allCases.filter { folder in
            folder.hasHoplyOnlyVariable && !isSet(folder) && AgentFolder.allCases.contains { $0 != folder && isSet($0) }
        })
    }

    static func directory(_ folder: AgentFolder, settings: AppSettings, environment: [String: String],
                          home: String) -> String {
        let saved = AgentFolder.directory(folder.setting(in: settings), home: home,
                                          default: home + "/" + folder.defaultName)
        return AgentFolder.directory(environment[folder.environmentKey] ?? "", home: home, default: saved)
    }

    static func line(for outcome: ConnectOutcome, connecting: Bool, endpoint: String) -> String {
        let name = "\(outcome.agent.displayName) hooks"
        let path = outcome.path
        guard outcome.changed else {
            return connecting ? "\(name): already connected (\(path))" : "\(name): not connected, nothing to change (\(path))"
        }
        let detail = [path] + (outcome.backupPath.map { ["backup: \($0)"] } ?? [])
            + (outcome.renamedPath.map { ["renamed to \(($0 as NSString).lastPathComponent)"] } ?? [])
        let verb = connecting ? "connected to \(endpoint)" : "disconnected"
        return "\(name): \(verb) (\(detail.joined(separator: ", ")))"
    }

    static func line(for outcome: MCPOutcome, connecting: Bool, url: String) -> String {
        let detail = [outcome.path] + (outcome.backupPath.map { ["backup: \($0)"] } ?? [])
        let text = switch outcome.change {
        case .added: "registered \(url)"
        case .updated: "updated to \(url)"
        case .removed: "removed"
        case .unchanged: connecting ? "already registered" : "not registered, nothing to change"
        case .leftForeign(let other): "left alone, the server named hoply there isn't Hoply's (\(other))"
        case .manual(let command): "run \(command)"
        }
        return "\(outcome.agent.displayName) MCP server: \(text) (\(detail.joined(separator: ", ")))"
    }
}
