import AgentKit
import Foundation

public struct MCPLiveState: Sendable {
    public var sessions: [AgentSession]
    public var limits: [LimitSample]
    public var budgets: [Budget]
    public var localModelPatterns: [String]
    public var enforcement: [AgentSource: BudgetEnforcement]

    public init(sessions: [AgentSession] = [], limits: [LimitSample] = [], budgets: [Budget] = [],
                localModelPatterns: [String] = [], enforcement: [AgentSource: BudgetEnforcement] = [:]) {
        self.sessions = sessions
        self.limits = limits
        self.budgets = budgets
        self.localModelPatterns = localModelPatterns
        self.enforcement = enforcement
    }
}

extension StoreReader {
    static let mcpSessionWindow: TimeInterval = 2 * 86_400

    public func answer(_ call: MCPToolCall, live: MCPLiveState, now: Date = Date(), calendar: Calendar = .current,
                       home: String = UserHome.path) -> MCPToolResult {
        do {
            return .data(try output(of: call, live: live, now: now, calendar: calendar, home: home))
        } catch let error as MCPArgumentError {
            return .failure(error.message)
        } catch {
            Log.store.error("MCP tool call failed: \(Log.code(of: error), privacy: .public)")
            return .failure("Hoply couldn't read its usage history. Try again in a few seconds.")
        }
    }

    private func output(of call: MCPToolCall, live: MCPLiveState, now: Date, calendar: Calendar,
                        home: String) throws -> MCPValue {
        let realPath = LocalProjectFileSystem().realPath
        func projects() throws -> MCPProjects {
            MCPProjects(matcher: try projectMatcher(sessionsActiveSince: now.addingTimeInterval(-Self.mcpSessionWindow),
                                                    home: home), refs: try projectList())
        }
        switch call {
        case .sessions(let folder):
            return MCPOutput.sessions(live.sessions, facts: try sessionFacts(for: live.sessions.map(\.key)),
                                      projects: try projects(), folder: folder, limits: live.limits,
                                      localModelPatterns: live.localModelPatterns, now: now, realPath: realPath)
        case .limits:
            return MCPOutput.limits(current: live.limits, history: try limitProjections(now: now), now: now)
        case .budget(let folder):
            guard !live.budgets.isEmpty else {
                return MCPOutput.budgets([], projects: MCPProjects(), folder: folder, realPath: realPath)
            }
            let projects = try projects()
            let statuses = BudgetStatus.evaluate(live.budgets, ledger: try budgetLedger(now: now, calendar: calendar),
                                                 projectNames: projects.refs.mapValues(\.title), now: now,
                                                 calendar: calendar)
            return MCPOutput.budgets(statuses, projects: projects, folder: folder, enforcement: live.enforcement,
                                     realPath: realPath)
        case .spend(let query):
            if case .session(let id) = query.target {
                let session = try storedSession(id, agent: query.agent)
                return MCPOutput.spend(try spendRows(session: session.key), span: nil, session: session,
                                       facts: try sessionFacts(for: [session.key])[session.key], agent: query.agent)
            }
            let span = try query.span(now: now, calendar: calendar)
            var project: ProjectRef?
            switch query.target {
            case .folder(let folder): project = try projects().ref(folder: folder, realPath: realPath)
            case .project(let name): project = try projects().ref(name: name)
            case .everything, .session: break
            }
            return MCPOutput.spend(try spendRows(in: span.interval, project: project?.id, source: query.agent),
                                   span: span, project: project, agent: query.agent)
        }
    }

    private func storedSession(_ id: String, agent: AgentSource?) throws -> SessionSummary {
        let keys = try db.query("SELECT source, id FROM sessions WHERE id = ? COLLATE NOCASE ORDER BY source", [id]) {
            row in AgentSource(rawValue: row.text(0)).map { SessionKey(source: $0, id: row.text(1)) }
        }.compactMap { $0 }.filter { agent == nil || $0.source == agent }
        guard keys.count < 2 else {
            throw MCPArgumentError("More than one agent has a session \(id): add `agent`.")
        }
        guard let key = keys.first, let session = try session(key) else {
            throw MCPArgumentError("Hoply has no usage recorded for session \(id) on this Mac.")
        }
        return session
    }

    func sessionFacts(for keys: [SessionKey]) throws -> [SessionKey: MCPSessionFacts] {
        var result: [SessionKey: MCPSessionFacts] = [:]
        for (source, ids) in Dictionary(grouping: keys, by: \.source) {
            let rows = try db.query("""
                SELECT s.id, NULLIF(s.title, ''), s.title_rank, NULLIF(s.branch, ''), COALESCE(SUM(u.api_equiv_usd), 0), COUNT(u.id),
                       COALESCE(SUM(u.id IS NOT NULL AND u.api_equiv_usd IS NULL), 0)
                FROM sessions s LEFT JOIN usage u ON u.source = s.source AND u.session_id = s.id
                WHERE s.source = ? AND s.id IN (SELECT value FROM json_each(?))
                GROUP BY s.id
                """, [source.rawValue, Self.jsonArray(ids.map(\.id))]) { row in
                (SessionKey(source: source, id: row.text(0)),
                 MCPSessionFacts(storedTitle: row.optionalText(1), titleRank: row.int(2), branch: row.optionalText(3),
                                 usd: row.double(4), calls: row.int(5), unpricedCalls: row.int(6)))
            }
            for (key, facts) in rows { result[key] = facts }
        }
        return result
    }

    func spendRows(in range: DateInterval? = nil, project: Int64? = nil, session: SessionKey? = nil,
                   source: AgentSource? = nil) throws -> [MCPSpendRow] {
        var filters: [String] = []
        var values: [any SQLiteBindable] = []
        if let range {
            filters.append("ts >= ? AND ts < ?")
            values += [range.start.timeIntervalSince1970, range.end.timeIntervalSince1970]
        }
        if let project {
            filters.append("project_id = ?")
            values.append(project)
        }
        if let session {
            filters.append("source = ? AND session_id = ?")
            values += [session.source.rawValue, session.id]
        }
        if let source {
            filters.append("source = ?")
            values.append(source.rawValue)
        }
        return try db.query("""
            SELECT source, NULLIF(model, ''), COALESCE(SUM(api_equiv_usd), 0), COUNT(*), SUM(api_equiv_usd IS NULL),
                   SUM(input), SUM(output), SUM(reasoning), SUM(cache_read), SUM(cache_write_5m), SUM(cache_write_1h)
            FROM usage \(filters.isEmpty ? "" : "WHERE " + filters.joined(separator: " AND "))
            GROUP BY source, NULLIF(model, '')
            """, values) { row -> MCPSpendRow? in
            guard let source = AgentSource(rawValue: row.text(0)) else { return nil }
            return MCPSpendRow(source: source, model: row.optionalText(1), usd: row.double(2), calls: row.int(3),
                               unpricedCalls: row.int(4),
                               tokens: TokenCounts(input: row.int(5), output: row.int(6), reasoning: row.int(7),
                                                   cacheRead: row.int(8), cacheWrite5m: row.int(9),
                                                   cacheWrite1h: row.int(10)))
        }.compactMap { $0 }
    }
}
