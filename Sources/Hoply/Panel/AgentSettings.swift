import AgentKit
import AgentSystem
import SwiftUI

struct AgentSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.edition) private var edition

    var body: some View {
        let connections = model.connections
        let connector = connections.connector
        let connectable = connections.connectable
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SectionTitle("Agents")
                    Spacer(minLength: 8)
                    if connectable.count > 1 {
                        let asks = connectable.contains { connections.problems[$0] != nil || connections.status(of: $0) == nil }
                        Button(asks ? "Connect All…" : "Connect All") { model.connectAll() }
                            .buttonStyle(.bordered)
                            .disabled(connections.isBusy)
                            .help(asks ? "Asks macOS once for your home folder, then connects \(AgentText.list(connectable))"
                                       : "Connect \(AgentText.list(connectable)); your own hooks and settings stay")
                    }
                }
                ForEach(ConnectableAgent.allCases) { agent in
                    AgentConnectionRow(agent: agent, path: connector.configPath(for: agent),
                                       directory: connector.configDirectory(for: agent))
                }
                if edition.needsFolderGrants {
                    Hint("Connect asks macOS once for access to the agent's folder; Connect All asks once for your home folder.")
                }
                Hint("Connect also registers Hoply's read-only MCP server, so your agents can ask about sessions, spend, plan limits and budgets.")
                Hint("Copilot CLI also covers Copilot's agent in JetBrains. Qwen Code is set up by hand: see the README.")
                if model.budgets.denies {
                    Hint("Qwen Code only alerts when a budget is reached. Copilot in JetBrains runs Copilot CLI's hooks, so a deny may reach it too.")
                }
            }
        }
    }
}

struct AgentConnectionRow: View {
    @Environment(AppModel.self) private var model
    let agent: ConnectableAgent
    let path: String
    let directory: String
    @State private var copied: String?

    var body: some View {
        let connections = model.connections
        let status = connections.status(of: agent)
        let access = connections.access(of: agent)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                SourceBadge(source: agent.source, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(agent.displayName)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        if let status {
                            ConnectionPill(status: status)
                        } else if let access, access.asksForGrant {
                            FolderAccessPill(access: access)
                        }
                    }
                    Text(subtitle(status))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(status == .notInstalled ? directory : path)
                }
                Spacer(minLength: 8)
                action(status: status, access: access)
            }
            if agent == .claudeCode, connections.claudeHooksTwice {
                message("Hoply's hooks are in \(Format.path(path)) and in Hoply's Claude Code plugin, so every event arrives twice. Remove the plugin with /plugin in Claude Code.",
                        symbol: "exclamationmark.triangle.fill", color: .orange, isError: false)
            }
            if case .unreadable(let reason) = status {
                message(reason, symbol: "exclamationmark.triangle.fill", color: .red, isError: true)
            }
            let server = serverLine(status)
            if model.budgets.denies || server != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if model.budgets.denies {
                        budgetLine(BudgetEnforcement.of(agent.source, connection: status))
                    }
                    if let server {
                        serverRow(server)
                    }
                }
            }
            // A notice that asks to run a command says nothing new once the line above offers it.
            if let notice = connections.mcpNotices[agent], notice.command == nil || server?.command == nil {
                message(notice.text, symbol: notice.isError ? "exclamationmark.triangle.fill" : "info.circle",
                        color: notice.isError ? .red : .orange, isError: notice.isError)
                if let command = notice.command {
                    commandRow(command)
                }
            }
            if let notice = connections.notices[agent] {
                message(notice.text, symbol: notice.isError ? "exclamationmark.triangle.fill" : "arrow.clockwise",
                        color: notice.isError ? .red : .orange, isError: notice.isError)
                    .help(notice.detail ?? notice.text)
            }
        }
    }

    @ViewBuilder private func budgetLine(_ enforcement: BudgetEnforcement) -> some View {
        switch enforcement {
        case .denies:
            message("Budget deny works here", symbol: "checkmark.circle.fill", color: .green, isError: false)
        case .reconnectToEnforce:
            message("Update to enforce budget deny", symbol: "arrow.clockwise", color: .orange, isError: false)
        case .notConnected:
            message("Connect to enforce budget deny", symbol: "circle.dashed", color: .secondary, isError: false)
        case .notifyOnly:
            message("Budgets alert only here", symbol: "bell.fill", color: .secondary, isError: false)
        }
    }

    private struct ServerLine {
        enum Action { case add, update, remove, allow }

        var text: String
        var symbol: String
        var color: Color
        var isError = false
        var command: String?
        var action: Action?
    }

    // A button only where the row's own Connect or Update doesn't already do the same.
    private func serverLine(_ hooks: ConnectionStatus?) -> ServerLine? {
        let connections = model.connections
        let connected = hooks == .connected || hooks == .outdated
        let command = connections.mcpCommands[agent]
        let failed = connections.mcpNotices[agent]?.isError == true
        let notRegistered = ServerLine(text: "MCP server not registered", symbol: "circle.dashed", color: .secondary)
        let removeCommand = command.map { _ in connections.connector.mcpRegistration.claudeRemoveCommand }
        switch connections.mcpStatuses[agent] {
        case nil, .notInstalled:
            return nil
        case .registered:
            guard !connected else {
                return ServerLine(text: "MCP server registered", symbol: "checkmark.circle.fill", color: .green)
            }
            return ServerLine(text: "MCP server still registered", symbol: "circle.dashed", color: .secondary,
                              command: removeCommand, action: command == nil ? .remove : nil)
        case .notRegistered:
            guard connected else { return nil }
            var line = notRegistered
            line.command = command
            if command == nil, hooks == .connected { line.action = .add }
            return line
        case .outdated:
            // With no hooks left there is only the leftover to remove; Connect would bring both up to date.
            let action: ServerLine.Action? = hooks == .connected ? .update : connected ? nil : .remove
            return ServerLine(text: "MCP server is out of date", symbol: "arrow.clockwise", color: .orange,
                              command: connected ? command : removeCommand, action: command == nil ? action : nil)
        case .unknown:
            guard connected else { return nil }
            return ServerLine(text: "Hoply can't check the MCP server. To add it, run:", symbol: "questionmark.circle",
                              color: .secondary, command: command)
        case .foreign(let other):
            guard connected else { return nil }
            // A failed Connect already says this under the line.
            guard !failed else { return notRegistered }
            return ServerLine(text: "Another server is named hoply (\(other)). Rename or remove it to add Hoply's.",
                              symbol: "exclamationmark.triangle.fill", color: .orange)
        case .unreadable(let reason):
            guard connected else { return nil }
            let action: ServerLine.Action? = connections.mcpAsking.contains(agent) ? .allow : nil
            var line = failed ? notRegistered
                : ServerLine(text: "MCP server: \(reason)", symbol: "exclamationmark.triangle.fill", color: .red,
                             isError: true)
            line.action = action
            return line
        }
    }

    @ViewBuilder private func serverRow(_ line: ServerLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            message(line.text, symbol: line.symbol, color: line.color, isError: line.isError)
            Spacer(minLength: 0)
            if let action = line.action {
                serverButton(action)
            }
        }
        if let command = line.command {
            commandRow(command)
        }
    }

    private func serverButton(_ action: ServerLine.Action) -> some View {
        let path = Format.path(model.connections.connector.mcpConfigPath(for: agent))
        let (title, help) = switch action {
        case .add: ("Add", "Register Hoply's MCP server in \(path)")
        case .update: ("Update", "Point Hoply's MCP server in \(path) at port \(model.settings.port)")
        case .remove: ("Remove", "Remove only Hoply's MCP server from \(path)")
        case .allow: ("Allow Access…", "Asks macOS for the folder that holds \(path), then registers the MCP server")
        }
        return Button(title) {
            if action == .remove { model.removeMCPServer(agent) } else { model.addMCPServer(agent) }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(model.connections.isBusy)
        .help(help)
    }

    private func commandRow(_ command: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(command)
                .font(.system(size: 10.5, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied == command ? "Copied" : "Copy") { copy(command) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Copy the command, then run it in a terminal")
        }
        .padding(.leading, 53)
    }

    private func copy(_ command: String) {
        WorkspaceActions.copy(command)
        copied = command
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if copied == command { copied = nil }
        }
    }

    private func subtitle(_ status: ConnectionStatus?) -> String {
        guard status == .notInstalled else { return Format.path(path) }
        return "No \(Format.path(directory)) folder. Install \(agent.displayName) first."
    }

    @ViewBuilder private func action(status: ConnectionStatus?, access: FolderAccess?) -> some View {
        let connections = model.connections
        let asks = connections.problems[agent] != nil
        if connections.running == agent {
            ProgressView()
                .controlSize(.small)
        } else {
            switch status {
            case .notConnected:
                Button(asks ? "Connect…" : "Connect") { model.connect(agent) }
                    .buttonStyle(.borderedProminent)
                    .disabled(connections.isBusy)
                    .help(asks ? askHelp : connectHelp)
            case .outdated:
                Button(asks ? "Update…" : "Update") { model.connect(agent) }
                    .buttonStyle(.borderedProminent)
                    .disabled(connections.isBusy)
                    .help("Rewrite Hoply's hooks and MCP server for port \(model.settings.port); your own settings stay")
            case .connected:
                Button("Disconnect") { model.disconnect(agent) }
                    .buttonStyle(.bordered)
                    .disabled(connections.isBusy)
                    .help(disconnectHelp)
            case .unreadable where asks:
                Button("Allow Access…") { model.connect(agent) }
                    .buttonStyle(.borderedProminent)
                    .disabled(connections.isBusy)
                    .help("Asks macOS for the folder that holds both files, then connects \(agent.displayName)")
            case nil where access?.asksForGrant == true:
                Button("Connect…") { model.connect(agent) }
                    .buttonStyle(.borderedProminent)
                    .disabled(connections.isBusy)
                    .help(askHelp)
            case .notInstalled, .unreadable, nil:
                EmptyView()
            }
        }
    }

    private var askHelp: String {
        "Asks macOS for access to \(Format.path(directory)), then adds Hoply's hooks to \(Format.path(path)) and its MCP server"
    }

    private var connectHelp: String {
        switch agent {
        case .claudeCode:
            return "Add Hoply's hooks to \(Format.path(path)), backing it up first, and register its MCP server; your own hooks and settings stay"
        case .copilotCLI: return "Write Hoply's hooks to \(Format.path(path)) and add its MCP server"
        case .codexCLI:
            return "Add Hoply's hooks to \(Format.path(path)) and its MCP server, backing files up first; then trust the hooks with /hooks in Codex"
        case .antigravityCLI:
            return "Add Hoply's hooks to \(Format.path(path)) and its MCP server, backing files up first; your own hooks stay"
        }
    }

    private var disconnectHelp: String {
        switch agent {
        case .claudeCode: return "Remove only Hoply's hooks and MCP server, backing up \(Format.path(path)) first"
        case .copilotCLI: return "Rename \(Format.path(path)) so Copilot CLI stops loading it, and remove Hoply's MCP server"
        case .codexCLI, .antigravityCLI: return "Remove only Hoply's hooks and MCP server, backing files up first"
        }
    }

    private func message(_ text: String, symbol: String, color: Color, isError: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(isError ? color : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 38)
    }
}

enum AgentText {
    static func list(_ agents: [ConnectableAgent]) -> String {
        list(agents.map(\.displayName))
    }

    static func list(_ names: [String]) -> String {
        guard names.count > 2 else { return names.joined(separator: " and ") }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
}

struct ConnectionPill: View {
    let status: ConnectionStatus

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
            .fixedSize()
    }

    private var label: String {
        switch status {
        case .connected: return "Connected"
        case .outdated: return "Update needed"
        case .notConnected: return "Not connected"
        case .notInstalled: return "Not found"
        case .unreadable: return "Can't read"
        }
    }

    private var color: Color {
        switch status {
        case .connected: return .green
        case .outdated: return .orange
        case .notConnected, .notInstalled: return .secondary
        case .unreadable: return .red
        }
    }
}
