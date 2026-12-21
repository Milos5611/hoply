import Foundation

public struct MCPArgumentError: Error, Equatable, Sendable {
    public var message: String

    public init(_ message: String) { self.message = message }
}

public enum MCPToolCall: Sendable, Equatable {
    case sessions(folder: String?)
    case spend(MCPSpendQuery)
    case limits
    case budget(folder: String?)
}

public enum MCPTool: String, CaseIterable, Sendable {
    case sessions
    case spend
    case limits
    case budget

    static let instructions = """
        Hoply runs on this Mac and tracks the user's coding agents. All tools are read-only and cover this Mac only. \
        Call `sessions` before changing a repository to see whether another agent works in it, `spend` for what a \
        session, project or period cost, `limits` before starting long work, and `budget` for the caps the user set. \
        Costs are API-equivalent US dollars, not what a subscription bills; null means unpriced, never free.
        """

    private static let folderHint = "Absolute path of a folder, for example your current working directory. "

    var definition: MCPValue {
        ["name": .string(rawValue), "title": .string(title), "description": .string(description),
         "inputSchema": ["type": "object", "properties": .object(properties), "additionalProperties": false],
         "annotations": ["title": .string(title), "readOnlyHint": true, "openWorldHint": false]]
    }

    var title: String {
        switch self {
        case .sessions: return "Live agent sessions"
        case .spend: return "Agent spend"
        case .limits: return "Plan limits"
        case .budget: return "Budgets"
        }
    }

    var description: String {
        switch self {
        case .sessions:
            return """
                Lists the coding agent sessions live on this Mac (Claude Code, Codex CLI, Copilot CLI, Antigravity CLI, \
                Copilot in an IDE, Qwen Code): agent, state, title, project, folder, branch, model, start, last activity, \
                working subagents and cost so far. Use it to see whether another agent is already working in a \
                repository before you change files there; pass your working directory as `folder` to get only the \
                sessions in that folder or its repository. Your own session is in the list. States: working, \
                needs_permission, needs_input, turn_finished (waits for the user's next prompt), limited (its plan \
                limit is used up), idle. `api_equivalent_usd` is what the tokens cost at API prices, not what a \
                subscription bills; null means not priced or not read yet, never free. `title` is null when Hoply can't \
                rule out that it repeats what the user typed.
                """
        case .spend:
            return """
                Cost and tokens of the coding agents on this Mac, for one session, one project or everything, split by \
                agent and by model. Use it when the user asks what a session, a project, a day or a month cost. Without \
                arguments it covers today and all projects. `api_equivalent_usd` is what the tokens cost at API prices, \
                not what a subscription bills. null means unpriced, never free; `has_unpriced` true means the real \
                amount is higher than the one given. Other Macs are not included.
                """
        case .limits:
            return """
                How much of the user's Claude, Codex and Antigravity plan limits is used, per window: percent used, \
                pace against the clock (ahead means it runs out early at this rate), projected percent at reset and \
                reset time. Use it before starting long or parallel work, or when the user asks how much of a plan is \
                left. `used_percent` is null once a window has reset since the last reading. An empty list means Hoply \
                has no reading.
                """
        case .budget:
            return """
                The spending budgets the user set in Hoply, per project or per agent and per day or month: cap, spent, \
                left, projected spend and state (under, warning, reached). Use it before expensive work. Pass your \
                working directory as `folder` to get only the budgets that apply there. With `denies_now` true, Hoply \
                refuses new tool calls for that budget until the period ends. Amounts are API-equivalent US dollars for \
                this Mac; `has_unpriced` true means the real spend is higher. An empty list means no budget is set.
                """
        }
    }

    private var properties: [String: MCPValue] {
        switch self {
        case .sessions:
            return ["folder": Self.text(Self.folderHint + "Only sessions in it or in its repository.")]
        case .spend:
            return [
                "folder": Self.text(Self.folderHint + "Counts the project it belongs to."),
                "project": Self.text("Project name as Hoply shows it, instead of `folder`."),
                "session_id": Self.text("The agent's own session id. Counts the whole session, so no period."),
                "agent": Self.text("Only this agent.", oneOf: AgentSource.allCases.map(\.rawValue)),
                "period": Self.text("Local calendar days, today included. Default: today.",
                                    oneOf: MCPSpendQuery.Period.allCases.map(\.rawValue)),
                "from": Self.text("First day, YYYY-MM-DD in local time, instead of `period`."),
                "to": Self.text("Last day, included, YYYY-MM-DD. Default: today. Needs `from`."),
            ]
        case .limits:
            return [:]
        case .budget:
            return ["folder": Self.text(Self.folderHint + "Only that project's budgets and the per-agent ones.")]
        }
    }

    private static func text(_ description: String, oneOf values: [String]? = nil) -> MCPValue {
        var members: [String: MCPValue] = ["type": "string", "description": .string(description)]
        if let values { members["enum"] = .array(values.map(MCPValue.string)) }
        return .object(members)
    }

    // MARK: - Arguments

    func call(_ raw: [String: Any]) throws(MCPArgumentError) -> MCPToolCall {
        var values: [String: String] = [:]
        for key in raw.keys.sorted() {
            guard properties[key] != nil else {
                let known = properties.keys.sorted().map { "`\($0)`" }.joined(separator: ", ")
                throw MCPArgumentError("`\(rawValue)` has no argument `\(key)`. "
                    + (known.isEmpty ? "It takes none." : "It takes \(known)."))
            }
            if raw[key] is NSNull { continue }
            guard let text = raw[key] as? String else { throw MCPArgumentError("`\(key)` must be a string.") }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { values[key] = trimmed }
        }
        if let folder = values["folder"], !folder.hasPrefix("/") {
            throw MCPArgumentError("`folder` must be an absolute path that starts with \"/\".")
        }
        switch self {
        case .sessions: return .sessions(folder: values["folder"])
        case .spend: return .spend(try MCPSpendQuery(values))
        case .limits: return .limits
        case .budget: return .budget(folder: values["folder"])
        }
    }
}
