import AgentKit
import Foundation
import os

public actor Store {
    public static var defaultDatabaseURL: URL {
        URL.applicationSupportDirectory.appending(path: "Hoply/hoply.sqlite")
    }

    public nonisolated let databasePath: String
    let db: SQLiteConnection
    let registry: ProjectRegistry
    var spans = StateSpanTracker()
    public private(set) var pricing: PricingTable
    private var aggregator = SampleAggregator()
    private var seededCounters: Set<String> = []
    private var lastRollup: Date
    var historyChanges = RemoteHistoryChanges.all
    var localOrigins: [Int64: String?] = [:]
    var knownProjectMax: Int64 = 0

    public init(path: String = Store.defaultDatabaseURL.path, pricing: PricingTable = .bundled(),
                resolver: ProjectResolver = ProjectResolver(home: UserHome.path),
                fileSystem: any ProjectFileSystem & Sendable = LocalProjectFileSystem()) throws {
        let db: SQLiteConnection
        let opened = Date()
        let projectMax: Int64
        do {
            if Backups.isPersistent(path) {
                try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
            }
            db = try SQLiteConnection(path: path)
            try Schema.configure(db)
            try Schema.migrate(db, databasePath: path)
            try Self.closeLeftoverStateSpans(db, now: opened)
            if try db.queryOne("SELECT EXISTS (SELECT 1 FROM usage)", [], { $0.bool(0) }) == true {
                do {
                    try Backups.rotateIfDue(db, databasePath: path, keep: 2, interval: 7 * 86_400)
                } catch {
                    Log.store.error("Weekly ledger backup failed: \(Log.code(of: error), privacy: .public)")
                }
            }
            _ = try Self.reprice(db, pricing)
            _ = try Self.rollUpSamples(db, now: opened)
            projectMax = try db.queryOne("SELECT COALESCE(MAX(id), 0) FROM projects") { $0.int64(0) } ?? 0
        } catch {
            Log.store.error("""
                Opening the ledger failed: \(Log.code(of: error), privacy: .public) at \(path, privacy: .private) \
                (\(String(describing: error), privacy: .private))
                """)
            throw error
        }
        self.lastRollup = opened
        self.knownProjectMax = projectMax
        self.db = db
        self.databasePath = path
        self.pricing = pricing
        self.registry = ProjectRegistry(resolver: resolver, fileSystem: fileSystem)
    }

    public struct Applied: Sendable, Equatable {
        public var sessions: Set<SessionKey>
        public var previousLimits: [LimitKind: LimitSample]
    }

    @discardableResult
    public func apply(_ batch: LedgerBatch, cursor: IngestCursor? = nil) throws -> Set<SessionKey> {
        try commit(batch, cursor: cursor).sessions
    }

    public func commit(_ batch: LedgerBatch, cursor: IngestCursor? = nil) throws -> Applied {
        try db.transaction {
            var touched = Set<SessionKey>()
            let foreign = try sessionsOwnedElsewhere(batch)
            for update in batch.sessions where !foreign.contains(update.key) {
                try upsert(update)
                touched.insert(update.key)
            }
            var turns = Set<CopilotTurn>()
            for record in batch.usage where !foreign.contains(SessionKey(source: record.source, id: record.sessionID)) {
                try upsert(record)
                touched.insert(SessionKey(source: record.source, id: record.sessionID))
                if record.requestMultiplier != nil {
                    turns.insert(CopilotTurn(source: record.source, session: record.sessionID, turn: record.turnIndex))
                }
            }
            for turn in turns { try bookPremiumRequests(turn) }
            for subagent in batch.subagents {
                try db.run("""
                    INSERT INTO subagents (source, session_id, agent_id, agent_type, description) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(source, session_id, agent_id) DO UPDATE SET
                        agent_type = COALESCE(excluded.agent_type, subagents.agent_type),
                        description = COALESCE(excluded.description, subagents.description)
                    """, [subagent.session.source.rawValue, subagent.session.id, subagent.agentID, subagent.agentType,
                          subagent.description])
                touched.insert(subagent.session)
            }
            try record(batch.prompts, touched: &touched)
            let previous = batch.limits.isEmpty ? [:] : try insertLimitSamples(batch.limits)
            if let cursor { try save(cursor) }
            try noteHistory(batch, skipping: foreign)
            try rematchIfProjectsGrew()
            return Applied(sessions: touched, previousLimits: previous)
        }
    }

    @discardableResult
    public func applyTitles(_ titles: [String: String], source: AgentSource, rank: Int) throws -> Set<SessionKey> {
        let named = titles.filter { !$0.value.isEmpty }
        guard !named.isEmpty else { return [] }
        return try db.transaction {
            var touched = Set<SessionKey>()
            for (id, title) in named.sorted(by: { $0.key < $1.key }) {
                try db.run("""
                    UPDATE sessions SET title = ?3, title_rank = ?4
                    WHERE source = ?1 AND id = ?2 AND title_rank <= ?4 AND title IS NOT ?3
                    """, [source.rawValue, id, title, rank])
                if db.changes > 0 { touched.insert(SessionKey(source: source, id: id)) }
            }
            for key in touched { try noteHistorySpan(of: key) }
            return touched
        }
    }

    private func sessionsOwnedElsewhere(_ batch: LedgerBatch) throws -> Set<SessionKey> {
        guard let origin = batch.origin, !origin.isEmpty else { return [] }
        let keys = Set(batch.sessions.map(\.key) + batch.usage.map { SessionKey(source: $0.source, id: $0.sessionID) })
        return try keys.filter { key in
            try db.queryOne("""
                SELECT 1 FROM usage WHERE source = ? AND session_id = ? AND substr(dedupe_key, 1, ?) <> ? LIMIT 1
                """, [key.source.rawValue, key.id, origin.count, origin]) { _ in true } == true
        }
    }

    public func projects(forCwds cwds: [String]) throws -> [String: ProjectRef] {
        let wanted = Set(cwds.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return [:] }
        let ids = wanted.allSatisfy { registry.cachedEntry(for: $0) != nil }
            ? try projectIDs(wanted)
            : try db.transaction {
                let ids = try projectIDs(wanted)
                try rematchIfProjectsGrew()
                return ids
            }
        let rows = try db.query("""
            SELECT id, root, name, display_name, kind FROM projects WHERE id IN (SELECT value FROM json_each(?))
            """, [Self.jsonArray(Set(ids.values).map { $0 })]) { row in
            ProjectRef(id: row.int64(0), root: row.text(1), name: row.text(2), displayName: row.optionalText(3),
                       kind: ProjectKind(rawValue: row.text(4)) ?? .folder)
        }
        let refs = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMapValues { refs[$0] }
    }

    private func projectIDs(_ cwds: Set<String>) throws -> [String: Int64] {
        var ids: [String: Int64] = [:]
        for cwd in cwds { ids[cwd] = try registry.entry(for: cwd, db: db).projectID }
        return ids
    }

    public static let nativePricingRevision = "native"

    public func cursors(source: AgentSource) throws -> [String: FileCursor] {
        let rows = try db.query("SELECT path, inode, size, offset, head_hash FROM ingest_cursors WHERE source = ?",
                                [source.rawValue]) { row in
            (row.text(0), FileCursor(inode: UInt64(bitPattern: row.int64(1)), size: row.int64(2),
                                     offset: row.int64(3), headHash: UInt64(bitPattern: row.int64(4))))
        }
        return Dictionary(rows, uniquingKeysWith: { _, last in last })
    }

    public func resetCursors(source: AgentSource) throws {
        try db.run("UPDATE ingest_cursors SET offset = 0, size = 0, head_hash = 0 WHERE source = ?", [source.rawValue])
    }

    public func places(source: AgentSource) throws -> (cwds: [String: String], unplaced: Set<String>) {
        let rows = try db.query("SELECT id, cwd FROM sessions WHERE source = ? AND cwd IS NOT NULL AND cwd <> ''",
                                [source.rawValue]) { ($0.text(0), $0.text(1)) }
        let unplaced = try db.query("SELECT DISTINCT session_id FROM usage WHERE source = ? AND project_id IS NULL",
                                    [source.rawValue]) { $0.text(0) }
        return (Dictionary(rows, uniquingKeysWith: { _, last in last }), Set(unplaced))
    }

    @discardableResult
    public func setPricing(_ table: PricingTable) throws -> Int {
        pricing = table
        return try Self.reprice(db, table)
    }

    // MARK: - Limit samples

    public static let limitSampleInterval: TimeInterval = LimitSample.repeatInterval

    @discardableResult
    public func recordLimitSamples(_ samples: [LimitSample]) throws -> [LimitKind: LimitSample] {
        try db.transaction { try insertLimitSamples(samples) }
    }

    // Rollouts arrive newest file first and fork copies repeat old readings, so a reading is compared with its
    // stored neighbours on both sides: a repeat within `limitSampleInterval` of either adds no row.
    private func insertLimitSamples(_ samples: [LimitSample]) throws -> [LimitKind: LimitSample] {
        let previous = try StoreReader.latestLimitSamples(db)
        for sample in samples.sorted(by: { $0.ts < $1.ts }) {
            let kind = sample.kind.rawValue
            let ts = sample.ts.timeIntervalSince1970
            let before = try db.queryOne("""
                SELECT kind, ts, utilization, resets_at, plan FROM limit_samples WHERE kind = ? AND ts <= ?
                ORDER BY ts DESC LIMIT 1
                """, [kind, ts]) { StoreReader.limitSample($0) } ?? nil
            if let before, sample.ts.timeIntervalSince(before.ts) < Self.limitSampleInterval,
               before.isSameReading(as: sample) {
                continue
            }
            if before?.ts != sample.ts, let after = try db.queryOne("""
                SELECT kind, ts, utilization, resets_at, plan FROM limit_samples WHERE kind = ? AND ts > ?
                ORDER BY ts LIMIT 1
                """, [kind, ts], { StoreReader.limitSample($0) }) ?? nil,
               after.ts.timeIntervalSince(sample.ts) < Self.limitSampleInterval, after.isSameReading(as: sample) {
                continue
            }
            try db.run("""
                INSERT INTO limit_samples (kind, ts, utilization, resets_at, plan) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(kind, ts) DO UPDATE SET utilization = excluded.utilization, resets_at = excluded.resets_at,
                    plan = excluded.plan
                """, [kind, ts, sample.utilization, sample.resetsAt?.timeIntervalSince1970, sample.plan])
        }
        return previous
    }

    // MARK: - Samples

    public static let sampleRollupInterval: TimeInterval = 86_400

    @discardableResult
    public func recordSamples(_ observations: [SampleObservation], now: Date = Date()) throws -> [SampleBucket] {
        let saved = (aggregator, seededCounters)
        let buckets: [SampleBucket]
        do {
            for series in Set(observations.filter { $0.kind == .counter }.map(\.series)).sorted()
            where !seededCounters.contains(series) {
                if let latest = try db.queryOne("""
                    SELECT bucket, max FROM samples WHERE series = ? AND max IS NOT NULL ORDER BY bucket DESC LIMIT 1
                    """, [series], { (row: SQLiteRow) in
                        CounterReading(ts: Date(timeIntervalSince1970: row.double(0)), value: row.double(1))
                    }) {
                    aggregator.seed(series, latest)
                }
                seededCounters.insert(series)
            }
            let added = aggregator.add(observations)
            try db.transaction {
                for bucket in added { try Self.upsert(bucket, db) }
            }
            buckets = added
        } catch {
            (aggregator, seededCounters) = saved
            throw error
        }
        if now.timeIntervalSince(lastRollup) >= Self.sampleRollupInterval { _ = try? rollUpSamples(now: now) }
        return buckets
    }

    public func resetCounterBaselines(_ series: [String]) {
        for name in series {
            aggregator.forget(name)
            seededCounters.insert(name)
        }
    }

    @discardableResult
    public func rollUpSamples(now: Date = Date()) throws -> Int {
        let moved = try Self.rollUpSamples(db, now: now)
        lastRollup = now
        return moved
    }

    private static let mergeBucket = """
        ON CONFLICT(series, res, bucket) DO UPDATE SET
            n = samples.n + excluded.n,
            sum = samples.sum + excluded.sum,
            min = min(COALESCE(samples.min, excluded.min), COALESCE(excluded.min, samples.min)),
            max = max(COALESCE(samples.max, excluded.max), COALESCE(excluded.max, samples.max))
        """

    private static func upsert(_ bucket: SampleBucket, _ db: SQLiteConnection) throws {
        try db.run("INSERT INTO samples (series, res, bucket, n, sum, min, max) VALUES (?, ?, ?, ?, ?, ?, ?) "
                   + mergeBucket,
                   [bucket.series, bucket.resolution, bucket.start, bucket.n, bucket.sum, bucket.min, bucket.max])
    }

    private static func rollUpSamples(_ db: SQLiteConnection, now: Date) throws -> Int {
        let due = SampleAggregator.rollups.map { ($0, $0.cutoff(now: now)) }
        let pending = try due.contains { rollup, cutoff in
            try db.queryOne("SELECT 1 FROM samples WHERE res = ? AND bucket < ? LIMIT 1",
                            [rollup.from, cutoff]) { _ in true } == true
        }
        guard pending else { return 0 }
        return try db.transaction {
            var moved = 0
            for (rollup, cutoff) in due {
                // `WHERE true` keeps SQLite from reading the upsert's ON as a join constraint.
                try db.run("""
                    INSERT INTO samples (series, res, bucket, n, sum, min, max)
                    SELECT * FROM (
                        SELECT series, ?2, (bucket / ?2) * ?2, SUM(n), SUM(sum), MIN(min), MAX(max)
                        FROM samples WHERE res = ?1 AND bucket < ?3
                        GROUP BY series, bucket / ?2
                    ) WHERE true
                    """ + "\n" + mergeBucket, [rollup.from, rollup.to, cutoff])
                try db.run("DELETE FROM samples WHERE res = ? AND bucket < ?", [rollup.from, cutoff])
                moved += db.changes
            }
            return moved
        }
    }

    // MARK: - Writes

    private static let upsertSession = """
        INSERT INTO sessions (source, id, project_id, cwd, branch, worktree, title, title_rank, pr_url, first_at,
                              last_at, turns, native_cost, lines_added, lines_removed, transcript_path, context_window)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?19)
        ON CONFLICT(source, id) DO UPDATE SET
            project_id = CASE WHEN ?17 AND excluded.project_id IS NOT NULL THEN excluded.project_id
                              ELSE COALESCE(sessions.project_id, excluded.project_id) END,
            worktree = CASE WHEN (?17 AND excluded.cwd IS NOT NULL) OR sessions.cwd IS NULL THEN excluded.worktree
                            ELSE sessions.worktree END,
            cwd = CASE WHEN ?17 AND excluded.cwd IS NOT NULL THEN excluded.cwd ELSE COALESCE(sessions.cwd, excluded.cwd) END,
            branch = CASE WHEN ?17 AND excluded.branch IS NOT NULL THEN excluded.branch
                          ELSE COALESCE(sessions.branch, excluded.branch) END,
            title = CASE WHEN excluded.title IS NOT NULL AND excluded.title_rank >= sessions.title_rank
                         THEN excluded.title ELSE sessions.title END,
            title_rank = CASE WHEN excluded.title IS NOT NULL AND excluded.title_rank >= sessions.title_rank
                              THEN excluded.title_rank ELSE sessions.title_rank END,
            pr_url = COALESCE(excluded.pr_url, sessions.pr_url),
            first_at = min(COALESCE(excluded.first_at, sessions.first_at), COALESCE(sessions.first_at, excluded.first_at)),
            last_at = max(COALESCE(excluded.last_at, sessions.last_at), COALESCE(sessions.last_at, excluded.last_at)),
            turns = CASE WHEN ?18 THEN excluded.turns ELSE sessions.turns + excluded.turns END,
            native_cost = COALESCE(excluded.native_cost, sessions.native_cost),
            lines_added = COALESCE(excluded.lines_added, sessions.lines_added),
            lines_removed = COALESCE(excluded.lines_removed, sessions.lines_removed),
            transcript_path = COALESCE(excluded.transcript_path, sessions.transcript_path),
            context_window = COALESCE(excluded.context_window, sessions.context_window)
        """

    private func upsert(_ update: SessionUpdate) throws {
        let entry = try update.cwd.map { try registry.entry(for: $0, db: db) }
        let projectID = try registry.pin(for: update.key, db: db) ?? entry?.projectID
        try db.run(Self.upsertSession, [
            update.key.source.rawValue, update.key.id, projectID, update.cwd, update.branch, entry?.worktree,
            update.title, update.titleRank, update.prURL, update.firstAt?.timeIntervalSince1970,
            update.lastAt?.timeIntervalSince1970, update.prompts, update.nativeCostUSD, update.linesAdded,
            update.linesRemoved, update.transcriptPath, update.placeIsAuthoritative, update.resetsTurns,
            update.contextWindow,
        ])
        if let projectID, let lastAt = update.lastAt {
            try db.run("UPDATE projects SET last_active = max(COALESCE(last_active, 0), ?) WHERE id = ?",
                       [lastAt.timeIntervalSince1970, projectID])
        }
    }

    private static let upsertUsage = """
        INSERT INTO usage (dedupe_key, source, session_id, project_id, ts, model, is_local, sidechain, agent_id,
                           input, output, reasoning, cache_read, cache_write_5m, cache_write_1h, speed,
                           native_cost, request_multiplier, turn_index, native_usd)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20)
        ON CONFLICT(dedupe_key) DO UPDATE SET
            ts = min(usage.ts, excluded.ts),
            model = COALESCE(usage.model, excluded.model),
            agent_id = COALESCE(usage.agent_id, excluded.agent_id),
            input = max(usage.input, excluded.input),
            output = max(usage.output, excluded.output),
            reasoning = max(usage.reasoning, excluded.reasoning),
            cache_read = max(usage.cache_read, excluded.cache_read),
            cache_write_5m = max(usage.cache_write_5m, excluded.cache_write_5m),
            cache_write_1h = max(usage.cache_write_1h, excluded.cache_write_1h),
            speed = COALESCE(usage.speed, excluded.speed),
            native_cost = COALESCE(max(usage.native_cost, excluded.native_cost), usage.native_cost, excluded.native_cost),
            native_usd = COALESCE(max(usage.native_usd, excluded.native_usd), usage.native_usd, excluded.native_usd),
            request_multiplier = COALESCE(max(usage.request_multiplier, excluded.request_multiplier),
                                          usage.request_multiplier, excluded.request_multiplier),
            turn_index = COALESCE(usage.turn_index, excluded.turn_index),
            session_id = CASE WHEN \(startedEarlier) THEN excluded.session_id ELSE usage.session_id END,
            project_id = CASE WHEN \(startedEarlier) THEN excluded.project_id
                              ELSE COALESCE(usage.project_id, excluded.project_id) END
        RETURNING id, model, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h, speed,
                  native_usd, ts, cost_usd, api_equiv_usd, is_local, pricing_rev
        """

    private static let startedEarlier = """
        (SELECT first_at FROM sessions WHERE source = excluded.source AND id = excluded.session_id)
          < (SELECT first_at FROM sessions WHERE source = usage.source AND id = usage.session_id)
        """

    private func upsert(_ record: UsageRecord) throws {
        let projectID = try registry.pin(for: SessionKey(source: record.source, id: record.sessionID), db: db)
            ?? record.cwd.map { try registry.entry(for: $0, db: db).projectID }
        let tokens = record.tokens
        let stored = try db.queryOne(Self.upsertUsage, [
            record.dedupeKey, record.source.rawValue, record.sessionID, projectID, record.timestamp.timeIntervalSince1970,
            record.model, pricing.isLocal(record.model), record.isSidechain, record.agentID,
            tokens.input, tokens.output, tokens.reasoning, tokens.cacheRead, tokens.cacheWrite5m, tokens.cacheWrite1h,
            record.speed, record.nativeCost, record.requestMultiplier, record.turnIndex, record.nativeUSD,
        ]) { row in
            (id: row.int64(0), priced: Self.priced(row, pricing: pricing),
             cost: row.optionalDouble(11), apiEquiv: row.optionalDouble(12), isLocal: row.bool(13),
             revision: row.optionalText(14), native: !row.isNull(9))
        }
        guard let stored else { return }
        let priced = stored.priced
        let revision = stored.native ? Self.nativePricingRevision : pricing.revision
        if stored.revision != revision || stored.cost != priced.costUSD || stored.apiEquiv != priced.apiEquivUSD
            || stored.isLocal != priced.isLocal {
            try db.run("UPDATE usage SET cost_usd = ?, api_equiv_usd = ?, is_local = ?, pricing_rev = ? WHERE id = ?",
                       [priced.costUSD, priced.apiEquivUSD, priced.isLocal, revision, stored.id])
        }
    }

    private struct CopilotTurn: Hashable {
        var source: AgentSource
        var session: String
        var turn: Int?
    }

    private func bookPremiumRequests(_ turn: CopilotTurn) throws {
        guard let index = turn.turn else {
            try db.run("""
                UPDATE usage SET premium_requests = COALESCE(request_multiplier, 0)
                WHERE source = ? AND session_id = ? AND turn_index IS NULL AND request_multiplier IS NOT NULL
                """, [turn.source.rawValue, turn.session])
            return
        }
        try db.run("""
            UPDATE usage SET premium_requests = CASE
                WHEN id = (SELECT id FROM usage WHERE source = ?1 AND session_id = ?2 AND turn_index = ?3
                           AND request_multiplier IS NOT NULL ORDER BY ts, dedupe_key LIMIT 1)
                THEN (SELECT MAX(request_multiplier) FROM usage WHERE source = ?1 AND session_id = ?2
                      AND turn_index = ?3 AND request_multiplier IS NOT NULL)
                ELSE 0 END
            WHERE source = ?1 AND session_id = ?2 AND turn_index = ?3 AND request_multiplier IS NOT NULL
            """, [turn.source.rawValue, turn.session, index])
    }

    private func save(_ cursor: IngestCursor) throws {
        try db.run("""
            INSERT INTO ingest_cursors (source, path, inode, size, offset, head_hash) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(source, path) DO UPDATE SET
                inode = excluded.inode, size = excluded.size, offset = excluded.offset, head_hash = excluded.head_hash
            """, [cursor.source.rawValue, cursor.path, Int64(bitPattern: cursor.file.inode), cursor.file.size,
                  cursor.file.offset, Int64(bitPattern: cursor.file.headHash)])
    }

    private static func priced(_ row: SQLiteRow, pricing: PricingTable) -> PricedUsage {
        if let native = row.optionalDouble(9) {
            return PricedUsage(costUSD: native, apiEquivUSD: native, isLocal: false)
        }
        let tokens = TokenCounts(input: row.int(2), output: row.int(3), reasoning: row.int(4), cacheRead: row.int(5),
                                 cacheWrite5m: row.int(6), cacheWrite1h: row.int(7))
        return pricing.price(model: row.optionalText(1), tokens: tokens, speed: row.optionalText(8),
                             at: Date(timeIntervalSince1970: row.double(10)))
    }

    private static func reprice(_ db: SQLiteConnection, _ pricing: PricingTable) throws -> Int {
        try repriceLocal(db, pricing) + repriceRemote(db, pricing)
    }

    private static func repriceLocal(_ db: SQLiteConnection, _ pricing: PricingTable) throws -> Int {
        let stale = try db.queryOne("SELECT 1 FROM usage WHERE pricing_rev IS NOT ? AND native_usd IS NULL LIMIT 1",
                                    [pricing.revision]) { _ in true }
        guard stale == true else { return 0 }
        return try db.transaction {
            let rows = try db.query("""
                SELECT id, model, input, output, reasoning, cache_read, cache_write_5m, cache_write_1h, speed,
                       native_usd, ts
                FROM usage WHERE pricing_rev IS NOT ? AND native_usd IS NULL
                """, [pricing.revision]) { row in (row.int64(0), priced(row, pricing: pricing)) }
            for (id, priced) in rows {
                try db.run("UPDATE usage SET cost_usd = ?, api_equiv_usd = ?, is_local = ?, pricing_rev = ? WHERE id = ?",
                           [priced.costUSD, priced.apiEquivUSD, priced.isLocal, pricing.revision, id])
            }
            return rows.count
        }
    }
}

extension Store {
    static func jsonArray(_ values: [Int64]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: values)) ?? Data("[]".utf8), as: UTF8.self)
    }
}

public struct IngestCursor: Sendable, Equatable {
    public var source: AgentSource
    public var path: String
    public var file: FileCursor

    public init(source: AgentSource, path: String, file: FileCursor) {
        self.source = source
        self.path = path
        self.file = file
    }
}
