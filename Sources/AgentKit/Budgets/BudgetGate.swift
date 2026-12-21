import Foundation

public struct PreToolRequest: Sendable, Equatable {
    public static let denyingSources: [AgentSource] = [.claudeCode, .copilotCLI, .antigravityCLI]
    public static let sources = Set(denyingSources)

    public var source: AgentSource
    public var sessionID: String?
    public var cwd: String?
    public var tool: String?

    public init(source: AgentSource, sessionID: String?, cwd: String?, tool: String?) {
        self.source = source
        self.sessionID = sessionID
        self.cwd = cwd
        self.tool = tool
    }

    public var session: SessionKey? { sessionID.map { SessionKey(source: source, id: $0) } }

    public static func request(source: AgentSource, eventName: String?, json: [String: Any]) -> PreToolRequest? {
        func string(_ keys: [String], in object: [String: Any] = json) -> String? { HookMapper.string(object, keys) }
        switch source {
        case .claudeCode:
            let name = eventName ?? string(["hook_event_name"]) ?? ""
            guard HookMapper.normalize(name) == "pretooluse" else { return nil }
            return PreToolRequest(source: source, sessionID: string(["session_id"]), cwd: string(["cwd"]),
                                  tool: string(["tool_name"]))
        case .copilotCLI:
            guard HookMapper.normalize(eventName ?? "") == "pretooluse" else { return nil }
            return PreToolRequest(source: source, sessionID: string(["sessionId"]), cwd: string(["cwd"]),
                                  tool: string(["toolName"]))
        case .antigravityCLI:
            guard HookMapper.normalize(eventName ?? string(["hookEventName"]) ?? "") == "pretooluse" else { return nil }
            return PreToolRequest(source: source, sessionID: string(["conversationId"]), cwd: string(["cwd"]),
                                  tool: string(["name"], in: json["toolCall"] as? [String: Any] ?? [:]))
        case .codexCLI, .copilotIDE, .qwenCode:
            return nil
        }
    }
}

public enum BudgetGate {
    // Never `allow` or `ask`: those would skip or change the agent's own permission flow.
    public static func denyResponse(for source: AgentSource, reason: String) -> HTTPResponse? {
        let output: [String: Any]
        switch source {
        case .claudeCode:
            output = ["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "deny",
                                             "permissionDecisionReason": reason]]
        case .copilotCLI:
            output = ["permissionDecision": "deny", "permissionDecisionReason": reason]
        case .antigravityCLI:
            output = ["decision": "deny", "reason": reason]
        case .codexCLI, .copilotIDE, .qwenCode:
            return nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]) else { return nil }
        return .json(String(decoding: data, as: UTF8.self))
    }

    public static func response(for request: PreToolRequest, blocks: BudgetBlocks, now: Date = Date(),
                                realPath: (String) -> String?) -> HTTPResponse? {
        guard let block = blocks.block(for: request, now: now, realPath: realPath) else { return nil }
        return denyResponse(for: request.source, reason: block.reason)
    }
}

public struct BudgetBlock: Sendable, Equatable {
    public var budgetID: String
    public var scope: Budget.Scope
    public var reason: String
    public var until: Date

    public init(budgetID: String, scope: Budget.Scope, reason: String, until: Date) {
        self.budgetID = budgetID
        self.scope = scope
        self.reason = reason
        self.until = until
    }
}

public struct BudgetBlocks: Sendable, Equatable {
    public var blocks: [BudgetBlock]
    public var matcher: ProjectMatcher

    public static let none = BudgetBlocks(blocks: [], matcher: ProjectMatcher())

    public init(blocks: [BudgetBlock], matcher: ProjectMatcher) {
        self.blocks = blocks
        self.matcher = matcher
    }

    public init(statuses: [BudgetStatus], matcher: ProjectMatcher) {
        let blocks = statuses.filter(\.denies).map { status in
            var scope = status.budget.scope
            if case .project(let id) = scope { scope = .project(matcher.merged(id)) }
            return BudgetBlock(budgetID: status.budget.id, scope: scope, reason: status.denyReason,
                               until: status.period.end)
        }
        self.init(blocks: blocks, matcher: matcher)
    }

    public var isEmpty: Bool { blocks.isEmpty }

    public var needsProjects: Bool {
        blocks.contains { if case .project = $0.scope { return true } else { return false } }
    }

    public func block(for request: PreToolRequest, now: Date = Date(),
                      realPath: (String) -> String?) -> BudgetBlock? {
        let live = blocks.filter { now < $0.until }
        if let agent = live.first(where: { $0.scope == .agent(request.source) }) { return agent }
        let projects = live.filter { if case .project = $0.scope { return true } else { return false } }
        guard !projects.isEmpty,
              let project = matcher.projectID(session: request.session, cwd: request.cwd,
                                              realPath: request.cwd.flatMap(realPath)) else { return nil }
        return projects.first { $0.scope == .project(project) }
    }
}

// Mirrors how the ledger books a cwd (`ProjectRegistry.entry`): the session's stored project, else the user's folder
// rules, else the folder's stored automatic project, else the repository or scratch root holding it; then merges.
public struct ProjectMatcher: Sendable, Equatable {
    public struct Place: Sendable, Equatable {
        public var projectID: Int64
        public var repoAnchor: String?

        public init(projectID: Int64, repoAnchor: String? = nil) {
            self.projectID = projectID
            self.repoAnchor = repoAnchor
        }
    }

    public struct Root: Sendable, Equatable {
        public var path: String
        public var projectID: Int64
        public var containsSubfolders: Bool

        public init(path: String, projectID: Int64, containsSubfolders: Bool) {
            self.path = PathRules.standardized(path)
            self.projectID = projectID
            self.containsSubfolders = containsSubfolders
        }
    }

    public var sessions: [SessionKey: Int64]
    public var paths: [String: Place]
    public var roots: [Root]
    public var rules: PathRules
    public var mergedInto: [Int64: Int64]

    public init(sessions: [SessionKey: Int64] = [:], paths: [String: Place] = [:], roots: [Root] = [],
                rules: PathRules = PathRules(), mergedInto: [Int64: Int64] = [:]) {
        self.sessions = sessions
        self.paths = paths
        self.roots = roots.sorted { ($0.path.count, $0.path) > ($1.path.count, $1.path) }
        self.rules = rules
        self.mergedInto = mergedInto
    }

    public func merged(_ id: Int64) -> Int64 {
        var current = id
        var seen: Set<Int64> = [current]
        while let next = mergedInto[current], seen.insert(next).inserted { current = next }
        return current
    }

    public func projectID(session: SessionKey?, cwd: String?, realPath: String?) -> Int64? {
        if let session, let pinned = sessions[session] { return merged(pinned) }
        guard let cwd, !cwd.isEmpty else { return nil }
        let real = PathRules.standardized(realPath ?? cwd)
        let auto = paths[cwd] ?? paths[PathRules.standardized(cwd)] ?? root(containing: real)
        let assigned = rules.isEmpty ? nil : rules.projectID(forRealPath: real, repoAnchor: auto?.repoAnchor)
        return (assigned ?? auto?.projectID).map(merged)
    }

    private func root(containing path: String) -> Place? {
        for root in roots where root.path == path || (root.containsSubfolders && PathRules.contains(root.path, path)) {
            return Place(projectID: root.projectID, repoAnchor: root.containsSubfolders ? root.path : nil)
        }
        return nil
    }
}

public enum BudgetEnforcement: Sendable, Equatable {
    case denies
    case reconnectToEnforce
    case notConnected
    case notifyOnly

    public static func of(_ source: AgentSource, connection: ConnectionStatus?) -> BudgetEnforcement {
        guard PreToolRequest.sources.contains(source) else { return .notifyOnly }
        switch connection {
        case .connected: return .denies
        case .outdated: return .reconnectToEnforce
        case .notInstalled, .notConnected, .unreadable, nil: return .notConnected
        }
    }
}
