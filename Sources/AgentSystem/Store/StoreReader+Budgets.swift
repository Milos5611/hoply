import AgentKit
import Foundation

extension StoreReader {
    public func budgetLedger(now: Date = Date(), calendar: Calendar = .current) throws -> BudgetLedger {
        let day = Budget.Period.daily.interval(containing: now, calendar: calendar)
        let month = Budget.Period.monthly.interval(containing: now, calendar: calendar)
        let inDay = "ts >= \(day.start.timeIntervalSince1970) AND ts < \(day.end.timeIntervalSince1970)"
        let rows = try db.query("""
            SELECT project_id, source,
                   COALESCE(SUM(CASE WHEN \(inDay) THEN api_equiv_usd END), 0),
                   COALESCE(MAX(CASE WHEN \(inDay) THEN api_equiv_usd IS NULL END), 0),
                   COALESCE(SUM(api_equiv_usd), 0), COALESCE(MAX(api_equiv_usd IS NULL), 0)
            FROM usage WHERE ts >= ? AND ts < ? GROUP BY project_id, source
            """, [month.start.timeIntervalSince1970, month.end.timeIntervalSince1970]) { row -> BudgetLedger.Row? in
            guard let source = AgentSource(rawValue: row.text(1)) else { return nil }
            return BudgetLedger.Row(projectID: row.optionalInt64(0), source: source,
                                    day: BudgetSpend(usd: row.double(2), hasUnpriced: row.bool(3)),
                                    month: BudgetSpend(usd: row.double(4), hasUnpriced: row.bool(5)))
        }.compactMap { $0 }
        return BudgetLedger(day: day, month: month, rows: rows, mergedInto: try mergeMap())
    }

    public func projectMatcher(sessionsActiveSince since: Date, home: String = UserHome.path,
                               fileSystem: some ProjectFileSystem = LocalProjectFileSystem()) throws -> ProjectMatcher {
        let sessionRows = try db.query("""
            SELECT source, id, project_id FROM sessions WHERE project_id IS NOT NULL AND last_at >= ?
            """, [since.timeIntervalSince1970]) { row in
            (AgentSource(rawValue: row.text(0)), row.text(1), row.int64(2))
        }
        var sessions: [SessionKey: Int64] = [:]
        for case let (source?, id, project) in sessionRows { sessions[SessionKey(source: source, id: id)] = project }

        var paths: [String: ProjectMatcher.Place] = [:]
        var roots: [ProjectMatcher.Root] = []
        for (cwd, project, worktree, root, kind) in try db.query("""
            SELECT m.cwd, m.project_id, m.worktree, p.root, p.kind
            FROM path_map m JOIN projects p ON p.id = m.project_id WHERE m.origin = 'auto'
            """, [], { row in (row.text(0), row.int64(1), row.optionalText(2), row.text(3), row.text(4)) }) {
            let isRepo = kind == ProjectKind.repo.rawValue
            paths[cwd] = ProjectMatcher.Place(projectID: project, repoAnchor: isRepo ? worktree ?? root : nil)
            if isRepo, let worktree { roots.append(ProjectMatcher.Root(path: worktree, projectID: project,
                                                                      containsSubfolders: true)) }
        }
        let prefix = ProjectRef.remoteRootPrefix
        for (id, root, kind) in try db.query("""
            SELECT id, root, kind FROM projects WHERE substr(root, 1, \(prefix.count)) <> '\(prefix)'
            """, [], { row in (row.int64(0), row.text(1), ProjectKind(rawValue: row.text(2))) }) {
            roots.append(ProjectMatcher.Root(path: root, projectID: id,
                                             containsSubfolders: kind == .repo || kind == .scratch))
        }
        let rules = try db.query("SELECT cwd, project_id FROM path_map WHERE origin = 'user'") {
            PathRules.Rule(path: $0.text(0), projectID: $0.int64(1))
        }
        let realHome = PathRules.standardized(fileSystem.realPath(home) ?? home)
        return ProjectMatcher(sessions: sessions, paths: paths, roots: roots,
                              rules: PathRules(rules, exactOnly: [realHome]), mergedInto: try mergeMap())
    }

    private func mergeMap() throws -> [Int64: Int64] {
        let rows = try db.query("SELECT id, merged_into FROM projects WHERE merged_into IS NOT NULL") {
            ($0.int64(0), $0.int64(1))
        }
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }
}
