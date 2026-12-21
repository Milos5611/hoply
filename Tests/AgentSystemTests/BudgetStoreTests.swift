import AgentKit
import AgentSystem
import Foundation
import XCTest

final class BudgetStoreTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func batch(_ id: String, cwd: String, at time: Date, model: String = "claude-opus-5-5",
                       source: AgentSource = .claudeCode, key: String? = nil) -> LedgerBatch {
        LedgerBatch(usage: [UsageRecord(dedupeKey: key ?? "k:\(id):\(time.timeIntervalSince1970)", source: source,
                                        sessionID: id, timestamp: time, model: model,
                                        tokens: TokenCounts(input: 1_000, output: 2_000), cwd: cwd)],
                    sessions: [SessionUpdate(key: SessionKey(source: source, id: id), firstAt: time, lastAt: time,
                                             cwd: cwd, placeIsAuthoritative: true)])
    }

    func testTheMatcherBooksACwdWhereTheLedgerDoes() async throws {
        let directory = try TempDirectory()
        let home = directory.path("home")
        for repo in ["home/app/.git", "home/app/vendor/lib/.git", "home/web/.git", "home/old/.git"] {
            try directory.mkdir(repo)
        }
        for folder in ["home/app/src/deep", "home/app/vendor/lib/x", "home/web/docs/a", "home/notes/sub",
                       "home/old/src"] {
            try directory.mkdir(folder)
        }
        let path = directory.path("hoply.sqlite")
        let store = try Store(path: path, resolver: ProjectResolver(home: home))
        let reader = try StoreReader(path: path)
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        try await store.apply(batch("s1", cwd: "\(home)/app", at: t0))
        try await store.apply(batch("s2", cwd: "\(home)/app/vendor/lib", at: t0))
        try await store.apply(batch("s3", cwd: "\(home)/web", at: t0))
        try await store.apply(batch("s4", cwd: "\(home)/notes", at: t0))
        try await store.apply(batch("s5", cwd: "\(home)/old", at: t0))
        try await store.apply(batch("s6", cwd: "\(home)/web", at: t0))
        let ids = try await store.projects(forCwds: ["\(home)/app", "\(home)/notes", "\(home)/old"])
        let app = try XCTUnwrap(ids["\(home)/app"]).id
        let notes = try XCTUnwrap(ids["\(home)/notes"]).id
        _ = try await store.assign(path: "\(home)/web/docs", toProject: notes)
        _ = try await store.mergeProject(try XCTUnwrap(ids["\(home)/old"]).id, into: app)
        _ = try await store.assign(session: SessionKey(source: .claudeCode, id: "s6"), toProject: app)

        let matcher = try await reader.projectMatcher(sessionsActiveSince: t0.addingTimeInterval(-60), home: home)
        let cwds = ["\(home)/app", "\(home)/app/src/deep", "\(home)/app/vendor/lib", "\(home)/app/vendor/lib/x",
                    "\(home)/web", "\(home)/web/docs/a", "\(home)/notes", "\(home)/old/src"]
        let real = LocalProjectFileSystem()
        let matched = cwds.map { matcher.projectID(session: nil, cwd: $0, realPath: real.realPath($0)) }
        let booked = try await store.projects(forCwds: cwds)
        XCTAssertEqual(matched, cwds.map { booked[$0]?.id }, "the same project the ledger would book")
        XCTAssertEqual(matched[1], app, "a subfolder never seen before")
        XCTAssertEqual(matched[7], app, "merged")
        XCTAssertEqual(matched[5], notes, "the user's folder rule")
        XCTAssertEqual(matcher.projectID(session: SessionKey(source: .claudeCode, id: "s6"), cwd: "\(home)/web",
                                         realPath: real.realPath("\(home)/web")), app, "the session's own project")
        XCTAssertNotEqual(matcher.projectID(session: nil, cwd: "\(home)/web", realPath: real.realPath("\(home)/web")),
                          app)
    }

    func testBudgetLedgerSumsTodayAndThisMonthLikeThePanel() async throws {
        let directory = try TempDirectory()
        try directory.mkdir("home/app/.git")
        let home = directory.path("home")
        let path = directory.path("hoply.sqlite")
        let store = try Store(path: path, resolver: ProjectResolver(home: home))
        let reader = try StoreReader(path: path)
        let now = ISO8601DateFormatter().date(from: "2026-12-15T12:00:00Z")!
        let earlier = ISO8601DateFormatter().date(from: "2026-12-03T09:00:00Z")!
        let lastMonth = ISO8601DateFormatter().date(from: "2026-11-30T23:00:00Z")!
        try await store.apply(batch("s1", cwd: "\(home)/app", at: now.addingTimeInterval(-3_600)))
        try await store.apply(batch("s1", cwd: "\(home)/app", at: earlier))
        try await store.apply(batch("s1", cwd: "\(home)/app", at: lastMonth))
        try await store.apply(batch("c1", cwd: "\(home)/app", at: earlier, model: "mystery-model-9",
                                    source: .codexCLI))
        try await store.apply(batch("q1", cwd: "\(home)/app", at: now.addingTimeInterval(-60), model: "qwen3-coder-plus",
                                    source: .qwenCode))

        let ledger = try await reader.budgetLedger(now: now, calendar: utc)
        XCTAssertEqual(ledger.day, Budget.Period.daily.interval(containing: now, calendar: utc))
        XCTAssertEqual(ledger.month, Budget.Period.monthly.interval(containing: now, calendar: utc))
        let today = try await reader.totalsBySource(in: ledger.day)
        let month = try await reader.totalsBySource(in: ledger.month)
        for source in [AgentSource.claudeCode, .codexCLI, .qwenCode] {
            XCTAssertEqual(ledger.spend(.agent(source), .daily).usd, today[source]?.apiEquivUSD ?? 0, accuracy: 1e-9)
            XCTAssertEqual(ledger.spend(.agent(source), .monthly).usd, month[source]?.apiEquivUSD ?? 0, accuracy: 1e-9)
        }
        XCTAssertGreaterThan(ledger.spend(.agent(.claudeCode), .monthly).usd,
                             ledger.spend(.agent(.claudeCode), .daily).usd)
        XCTAssertTrue(ledger.spend(.agent(.codexCLI), .monthly).hasUnpriced, "unpriced is never $0")
        XCTAssertFalse(ledger.spend(.agent(.codexCLI), .daily).hasUnpriced)
        let app = try await store.projects(forCwds: ["\(home)/app"])["\(home)/app"]?.id
        let all = try await reader.projects(in: ledger.month)
        XCTAssertEqual(ledger.spend(.project(try XCTUnwrap(app)), .monthly).usd,
                       all.first { $0.project?.id == app }?.totals.apiEquivUSD ?? -1, accuracy: 1e-9)
        XCTAssertTrue(ledger.spend(.project(try XCTUnwrap(app)), .monthly).hasUnpriced)
    }
}
