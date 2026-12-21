import Foundation

public struct MCPSessionFacts: Sendable, Equatable {
    public var storedTitle: String?
    public var titleRank: Int
    public var branch: String?
    public var usd: Double
    public var calls: Int
    public var unpricedCalls: Int

    public init(storedTitle: String? = nil, titleRank: Int = 0, branch: String? = nil, usd: Double = 0,
                calls: Int = 0, unpricedCalls: Int = 0) {
        self.storedTitle = storedTitle
        self.titleRank = titleRank
        self.branch = branch
        self.usd = usd
        self.calls = calls
        self.unpricedCalls = unpricedCalls
    }

    // An allow list, because a stored title can be the first prompt: Copilot's summary, Claude Code's name for a
    // `/branch`, a name another program gave a Codex thread. Only titles the agent's model wrote go out.
    public func title(of source: AgentSource) -> String? {
        switch source {
        case .claudeCode: return titleRank == ClaudeTitleKind.ai.rawValue ? storedTitle : nil
        case .antigravityCLI: return titleRank == AntigravityTranscriptParser.titleRank ? storedTitle : nil
        case .codexCLI, .copilotCLI, .copilotIDE, .qwenCode: return nil
        }
    }
}

public struct MCPSpendRow: Sendable, Equatable {
    public var source: AgentSource
    public var model: String?
    public var usd: Double
    public var calls: Int
    public var unpricedCalls: Int
    public var tokens: TokenCounts

    public init(source: AgentSource, model: String?, usd: Double, calls: Int, unpricedCalls: Int = 0,
                tokens: TokenCounts) {
        self.source = source
        self.model = model
        self.usd = usd
        self.calls = calls
        self.unpricedCalls = unpricedCalls
        self.tokens = tokens
    }
}

public struct MCPProjects: Sendable, Equatable {
    public var matcher: ProjectMatcher
    public var refs: [Int64: ProjectRef]

    public init(matcher: ProjectMatcher = ProjectMatcher(), refs: [ProjectRef] = []) {
        self.matcher = matcher
        self.refs = Dictionary(refs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func id(folder: String, realPath: (String) -> String?) -> Int64? {
        matcher.projectID(session: nil, cwd: folder, realPath: realPath(folder))
    }

    public func ref(folder: String, realPath: (String) -> String?) throws(MCPArgumentError) -> ProjectRef {
        guard let ref = id(folder: folder, realPath: realPath).flatMap({ refs[$0] }) else {
            throw MCPArgumentError("Hoply has no usage recorded for \(folder) or its repository.")
        }
        return ref
    }

    public func ref(name: String) throws(MCPArgumentError) -> ProjectRef {
        let local = refs.values.filter { !$0.isRemoteOnly }
        func matches(_ text: String) -> Bool { text.caseInsensitiveCompare(name) == .orderedSame }
        let titled = local.filter { matches($0.title) }
        let found = titled.isEmpty ? local.filter { matches($0.name) || $0.root == name } : titled
        guard let ref = found.first else {
            throw MCPArgumentError("Hoply knows no project named \"\(name)\" on this Mac. Try `folder` instead.")
        }
        guard found.count == 1 else {
            let roots = found.map(\.root).sorted().joined(separator: ", ")
            throw MCPArgumentError("Several projects are named \"\(name)\": \(roots). Give one as `folder`.")
        }
        return ref
    }
}

public enum MCPOutput {
    // MARK: - sessions

    // Never `session.title`: the board's own title can be the first typed prompt.
    public static func sessions(_ sessions: [AgentSession], facts: [SessionKey: MCPSessionFacts],
                                projects: MCPProjects, folder: String? = nil, limits: [LimitSample] = [],
                                localModelPatterns: [String] = [], now: Date,
                                realPath: (String) -> String?) -> MCPValue {
        let wanted = folder.flatMap { projects.id(folder: $0, realPath: realPath) }
        let root = folder.map { PathRules.standardized(realPath($0) ?? $0) }
        var rows: [MCPValue] = []
        for session in sessions where session.state != .ended {
            let cwd = session.cwd.flatMap { $0.isEmpty ? nil : $0 }
            let real = cwd.flatMap(realPath)
            let project = projects.matcher.projectID(session: session.key, cwd: cwd, realPath: real)
            if let root {
                let isInside = (real ?? cwd).map { PathRules.contains(root, PathRules.standardized($0)) } ?? false
                guard isInside || (wanted != nil && project == wanted) else { continue }
            }
            let known = facts[session.key] ?? MCPSessionFacts()
            let status = SessionStatus(session, limits: limits, localModelPatterns: localModelPatterns, now: now)
            rows.append([
                "session_id": .string(session.key.id), "agent": .string(session.key.source.rawValue),
                "agent_name": .string(session.key.source.displayName), "state": .string(name(of: status)),
                "limited_until": MCPValue(status.limitedUntil), "title": MCPValue(known.title(of: session.key.source)),
                "project": MCPValue(project.flatMap { projects.refs[$0]?.title } ?? session.project),
                "folder": MCPValue(cwd), "branch": MCPValue(known.branch), "model": MCPValue(session.model),
                "started_at": MCPValue(session.startedAt), "last_activity_at": MCPValue(session.lastEventAt),
                "working_subagents": MCPValue(session.workingSubagentCount),
                "api_equivalent_usd": known.calls > known.unpricedCalls ? .usd(known.usd) : .null,
                "has_unpriced": MCPValue(known.unpricedCalls > 0),
            ])
        }
        return ["folder": MCPValue(folder), "sessions": .array(rows)]
    }

    static func name(of status: SessionStatus) -> String {
        switch status {
        case .permission: return "needs_permission"
        case .input: return "needs_input"
        case .limited: return "limited"
        case .yourTurn: return "turn_finished"
        case .working: return "working"
        case .idle: return "idle"
        case .ended: return "ended"
        }
    }

    // MARK: - spend

    public static func spend(_ rows: [MCPSpendRow], span: MCPSpendQuery.Span?, project: ProjectRef? = nil,
                             session: SessionSummary? = nil, facts: MCPSessionFacts? = nil,
                             agent: AgentSource? = nil) -> MCPValue {
        var output = amounts(rows)
        output["scope"] = session != nil ? "session" : project != nil ? "project" : "all"
        output["agent"] = MCPValue(agent?.rawValue)
        output["project"] = (project ?? session?.project).map(place) ?? .null
        output["session"] = session.map { session in
            ["session_id": .string(session.key.id), "agent": .string(session.key.source.rawValue),
             "title": MCPValue(facts?.title(of: session.key.source)), "started_at": MCPValue(session.firstAt),
             "last_activity_at": MCPValue(session.lastAt)]
        } ?? .null
        output["period"] = span.map {
            ["name": .string($0.name), "from": MCPValue($0.from), "to": MCPValue($0.to)]
        } ?? .null
        output["by_agent"] = .array(ranked(Dictionary(grouping: rows, by: \.source.rawValue)).map { id, rows in
            .object(amounts(rows).merging(["agent": .string(id), "agent_name": .string(rows[0].source.displayName)]) {
                $1
            })
        })
        output["by_model"] = .array(ranked(Dictionary(grouping: rows, by: { $0.model ?? "" })).map { model, rows in
            .object(amounts(rows).merging(["model": model.isEmpty ? .null : .string(model)]) { $1 })
        })
        return .object(output)
    }

    private static func ranked(_ groups: [String: [MCPSpendRow]]) -> [(String, [MCPSpendRow])] {
        func weight(_ rows: [MCPSpendRow]) -> (Double, Int) {
            (rows.reduce(0) { $0 + $1.usd }, rows.reduce(0) { $0 + $1.tokens.total })
        }
        return groups.sorted { a, b in
            let (left, right) = (weight(a.value), weight(b.value))
            return left == right ? a.key < b.key : left > right
        }.map { ($0.key, $0.value) }
    }

    private static func amounts(_ rows: [MCPSpendRow]) -> [String: MCPValue] {
        let calls = rows.reduce(0) { $0 + $1.calls }
        let unpriced = rows.reduce(0) { $0 + $1.unpricedCalls }
        let tokens = rows.reduce(TokenCounts()) { $0 + $1.tokens }
        return [
            "api_equivalent_usd": unpriced > 0 && unpriced >= calls ? .null : .usd(rows.reduce(0) { $0 + $1.usd }),
            "has_unpriced": MCPValue(unpriced > 0), "calls": MCPValue(calls),
            "tokens": ["input": MCPValue(tokens.input), "output": MCPValue(tokens.output),
                       "cache_read": MCPValue(tokens.cacheRead), "cache_write": MCPValue(tokens.cacheWrite),
                       "total": MCPValue(tokens.total)],
        ]
    }

    private static func place(_ project: ProjectRef) -> MCPValue {
        ["name": .string(project.title), "folder": project.isRemoteOnly ? .null : .string(project.root)]
    }

    // MARK: - limits

    // `current` holds the windows Hoply still shows; `history` may name windows that went away and never adds one.
    public static func limits(current: [LimitSample], history: [LimitKind: LimitsProjection], now: Date) -> MCPValue {
        let rows = current.sorted { $0.kind < $1.kind }.compactMap { sample -> MCPValue? in
            guard let window = LimitsProjection(samples: (history[sample.kind]?.windowSamples ?? []) + [sample],
                                                now: now) else { return nil }
            let hasReset = sample.resetsAt.map { $0 <= now } ?? false
            let pace = hasReset ? nil : sample.pace(at: now)
            let reached = window.limitReachedAt.flatMap { !hasReset && $0 > now ? $0 : nil }
            return [
                "provider": .string(sample.kind.provider.rawValue),
                "agent": .string(sample.kind.provider.source.rawValue),
                "window": .string(sample.kind.windowName),
                "applies_to": MCPValue(sample.kind.isModelScoped ? sample.kind.scopeName : nil),
                "used_percent": hasReset ? .null : .percent(sample.utilization), "has_reset": MCPValue(hasReset),
                "resets_at": MCPValue(sample.resetsAt), "read_at": MCPValue(sample.ts),
                "pace": pace.map {
                    ["elapsed_percent": .percent($0.elapsedPercent), "ahead_by_percent": .percent($0.delta),
                     "state": .string(name(of: $0.band))]
                } ?? .null,
                "projected_percent_at_reset": hasReset ? .null : .percent(window.projectedUtilization),
                "runs_out_at": MCPValue(reached),
            ]
        }
        return ["limits": .array(rows)]
    }

    static func name(of band: LimitPace.Band) -> String {
        switch band {
        case .ahead: return "ahead"
        case .onTrack: return "on_track"
        case .under: return "under"
        }
    }

    // MARK: - budget

    // A reached deny budget denies nothing where the agent's hooks are outdated or not connected.
    public static func budgets(_ statuses: [BudgetStatus], projects: MCPProjects, folder: String? = nil,
                               enforcement: [AgentSource: BudgetEnforcement] = [:],
                               realPath: (String) -> String?) -> MCPValue {
        let wanted = folder.flatMap { projects.id(folder: $0, realPath: realPath) }
        let rows = statuses.compactMap { status -> MCPValue? in
            let budget = status.budget
            var project: MCPValue = nil
            var agent: AgentSource?
            switch budget.scope {
            case .agent(let source): agent = source
            case .project(let id):
                let merged = projects.matcher.merged(id)
                guard folder == nil || merged == wanted else { return nil }
                project = projects.refs[merged].map(place) ?? .null
            }
            let deniesNow = status.denies && budget.deniesSources.contains { enforcement[$0] == .denies }
            let isUnpriced = status.hasUnpriced && status.spent.usd == 0
            return [
                "name": .string(status.title), "scope": agent == nil ? "project" : "agent", "project": project,
                "agent": MCPValue(agent?.rawValue), "period": .string(budget.period.rawValue),
                "cap_usd": .usd(budget.capUSD), "spent_usd": isUnpriced ? .null : .usd(status.spent.usd),
                "left_usd": isUnpriced ? .null : .usd(max(budget.capUSD - status.spent.usd, 0)),
                "used_percent": isUnpriced ? .null : .percent(status.share * 100),
                "projected_usd": .usd(status.projectedUSD), "has_unpriced": MCPValue(status.hasUnpriced),
                "state": .string(name(of: status.state)), "warns_at_percent": .percent(budget.warnShare * 100),
                "when_reached": .string(budget.action.rawValue), "denies_now": MCPValue(deniesNow),
                "resets_at": MCPValue(status.period.end),
            ]
        }
        return ["folder": MCPValue(folder), "budgets": .array(rows)]
    }

    static func name(of state: BudgetStatus.State) -> String {
        switch state {
        case .under: return "under"
        case .warned: return "warning"
        case .reached: return "reached"
        }
    }
}
