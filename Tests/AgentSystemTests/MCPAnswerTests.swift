import AgentKit
@testable import AgentSystem
import Foundation
import XCTest

final class MCPAnswerTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-21T12:00:00Z")!
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private struct Ledger {
        var home: String
        var store: Store
        var reader: StoreReader
    }

    private func ledger() async throws -> Ledger {
        let directory = try TempDirectory()
        for folder in ["home/app/.git", "home/app/src", "home/web/.git", "home/new"] { try directory.mkdir(folder) }
        let home = directory.path("home")
        let path = directory.path("hoply.sqlite")
        let store = try Store(path: path, resolver: ProjectResolver(home: home))
        let day: TimeInterval = 86_400
        try await store.apply(batch("a", cwd: "\(home)/app", at: now.addingTimeInterval(-3_600), title: "Fix login",
                                    branch: "main"))
        try await store.apply(batch("a", cwd: "\(home)/app", at: now.addingTimeInterval(-3 * day)))
        try await store.apply(batch("b", cwd: "\(home)/web", at: now.addingTimeInterval(-60), source: .codexCLI,
                                    model: "mystery-model-9"))
        return Ledger(home: home, store: store, reader: try StoreReader(path: path))
    }

    private func batch(_ id: String, cwd: String, at time: Date, source: AgentSource = .claudeCode,
                       model: String = "claude-opus-5-5", title: String? = nil, branch: String? = nil) -> LedgerBatch {
        LedgerBatch(usage: [UsageRecord(dedupeKey: "k:\(source.rawValue):\(id):\(time.timeIntervalSince1970)",
                                        source: source, sessionID: id, timestamp: time, model: model,
                                        tokens: TokenCounts(input: 1_000, output: 2_000), cwd: cwd)],
                    sessions: [SessionUpdate(key: SessionKey(source: source, id: id), firstAt: time, lastAt: time,
                                             cwd: cwd, branch: branch, placeIsAuthoritative: true, title: title,
                                             titleRank: title == nil ? 0 : 2)])
    }

    private func live(_ ledger: Ledger) -> [AgentSession] {
        var board = SessionBoard()
        for (source, id, folder) in [(AgentSource.claudeCode, "a", "app/src"), (.codexCLI, "b", "web"),
                                     (.copilotCLI, "c", "new")] {
            board.apply(AgentEvent(key: SessionKey(source: source, id: id), kind: .promptSubmitted("SECRET"), time: now,
                                   cwd: "\(ledger.home)/\(folder)", fromHook: true))
        }
        return board.ordered
    }

    private func answer(_ ledger: Ledger, _ call: MCPToolCall, budgets: [Budget] = [],
                        limits: [LimitSample] = []) async -> MCPToolResult {
        await ledger.reader.answer(call, live: MCPLiveState(sessions: live(ledger), limits: limits, budgets: budgets),
                                   now: now, calendar: utc, home: ledger.home)
    }

    private func data(_ result: MCPToolResult, line: UInt = #line) throws -> MCPValue {
        guard case .data(let value) = result else {
            XCTFail("\(result)", line: line)
            return .null
        }
        return value
    }

    private func rows(_ value: MCPValue, _ key: String) -> [MCPValue] {
        if case .array(let rows)? = value[key] { return rows }
        return []
    }

    private func usd(_ value: MCPValue?) -> Double {
        if case .double(let usd)? = value { return usd }
        return .nan
    }

    func testSessionsJoinTheBoardWithTheLedger() async throws {
        let ledger = try await ledger()
        let all = try data(await answer(ledger, .sessions(folder: nil)))
        XCTAssertEqual(rows(all, "sessions").count, 3)
        XCTAssertFalse(String(decoding: all.encoded(), as: UTF8.self).contains("SECRET"))
        let here = rows(try data(await answer(ledger, .sessions(folder: "\(ledger.home)/app"))), "sessions")
        XCTAssertEqual(here.map { $0["session_id"] }, ["a"])
        XCTAssertEqual(here[0]["title"], "Fix login")
        XCTAssertEqual(here[0]["branch"], "main")
        XCTAssertEqual(here[0]["project"], "app")
        let total = try await ledger.reader.sessionTotals(for: [SessionKey(source: .claudeCode, id: "a")])
        XCTAssertEqual(usd(here[0]["api_equivalent_usd"]), try XCTUnwrap(total.values.first?.apiEquivUSD),
                       accuracy: 1e-4)
        let unpriced = rows(try data(await answer(ledger, .sessions(folder: "\(ledger.home)/web"))), "sessions")
        XCTAssertEqual(unpriced[0]["api_equivalent_usd"], .null)
        XCTAssertEqual(unpriced[0]["has_unpriced"], true)
        let new = rows(try data(await answer(ledger, .sessions(folder: "\(ledger.home)/new"))), "sessions")
        XCTAssertEqual(new.map { $0["title"] }, [.null], "not in the ledger yet, and the prompt is not a title")
    }

    func testNeitherToolReturnsATitleThatMayBeThePrompt() async throws {
        let prompt = "SECRET please rewrite the whole billing page and"
        let directory = try TempDirectory()
        let path = directory.path("hoply.sqlite")
        let store = try Store(path: path, resolver: ProjectResolver(home: directory.path("home")))

        let summary = CopilotSession(id: "cp-store", summary: prompt, createdAt: "2026-12-21T10:00:00Z")
        let copilot = CopilotUsageMapper.sessionUpdate(summary)
        XCTAssertEqual(copilot.title, prompt, "Copilot's stored summary is the prompt's start")
        try await store.apply(LedgerBatch(sessions: [copilot], origin: CopilotUsageMapper.keyPrefix))

        let workspace = CopilotWorkspace(yaml: "id: cp-named\nname: SECRET typed name\nuser_named: true\n")
        try await store.apply(LedgerBatch(sessions: [SessionUpdate(
            key: SessionKey(source: .copilotCLI, id: "cp-named"), firstAt: now, lastAt: now,
            title: CopilotUsageMapper.title(workspace.name), titleRank: CopilotUsageMapper.titleRank)]))

        for (id, record) in [("cc-ai", #""type":"ai-title","aiTitle":"Generated title""#),
                             ("cc-branch", #""type":"custom-title","customTitle":"SECRET prompt (Branch)""#),
                             ("cc-agent", #""type":"agent-name","agentName":"SECRET name""#)] {
            var transcript = ClaudeTranscriptBatch()
            for item in ClaudeTranscriptParser.items(from: Data(#"{"sessionId":"\#(id)",\#(record)}"#.utf8)) {
                transcript.add(item)
            }
            try await store.apply(transcript.ledgerBatch(transcriptPath: "/p/\(id).jsonl", startsAtFileStart: true))
        }
        for (source, id) in [(AgentSource.codexCLI, "cx"), (.antigravityCLI, "ag"), (.qwenCode, "qw"),
                             (.copilotIDE, "ide")] {
            try await store.apply(batch(id, cwd: directory.path("home"), at: now, source: source))
        }
        var names: [String: String] = [:]
        CodexSessionIndex.apply(lines: [Data(#"{"id":"cx","thread_name":"SECRET thread name"}"#.utf8)], to: &names)
        try await store.applyTitles(names, source: .codexCLI, rank: CodexSessionIndex.titleRank)
        let metadata = #"{"conversations":{"ag":{"summary":{"Title":"Generated title","Preview":"SECRET"}}}}"#
        let conversations = try XCTUnwrap(AntigravityConversationIndex.parse(Data(metadata.utf8)))
        try await store.applyTitles(conversations.compactMapValues(\.title), source: .antigravityCLI,
                                    rank: AntigravityTranscriptParser.titleRank)

        let expected: [(AgentSource, String, MCPValue)] = [
            (.copilotCLI, "cp-store", .null), (.copilotCLI, "cp-named", .null),
            (.claudeCode, "cc-ai", "Generated title"), (.claudeCode, "cc-branch", .null),
            (.claudeCode, "cc-agent", .null), (.codexCLI, "cx", .null), (.antigravityCLI, "ag", "Generated title"),
            (.qwenCode, "qw", .null), (.copilotIDE, "ide", .null),
        ]
        var board = SessionBoard()
        for (source, id, _) in expected {
            board.apply(AgentEvent(key: SessionKey(source: source, id: id), kind: .promptSubmitted(prompt), time: now,
                                   fromHook: true))
        }
        let reader = try StoreReader(path: path)
        let live = MCPLiveState(sessions: board.ordered)
        let sessions = try data(await reader.answer(.sessions(folder: nil), live: live, now: now, calendar: utc,
                                                    home: directory.path("home")))
        XCTAssertFalse(String(decoding: sessions.encoded(), as: UTF8.self).contains("SECRET"))
        for (source, id, title) in expected {
            let row = rows(sessions, "sessions").first { $0["session_id"] == .string(id) }
            XCTAssertEqual(row?["title"], title, "sessions: \(id)")
            let spend = try data(await reader.answer(.spend(MCPSpendQuery(target: .session(id), agent: source)),
                                                     live: live, now: now, calendar: utc,
                                                     home: directory.path("home")))
            XCTAssertEqual(spend["session"]?["title"], title, "spend: \(id)")
            XCTAssertFalse(String(decoding: spend.encoded(), as: UTF8.self).contains("SECRET"), id)
        }
    }

    func testSpendMatchesTheLedgersTotals() async throws {
        let ledger = try await ledger()
        let today = try data(await answer(ledger, .spend(MCPSpendQuery())))
        let panel = try await ledger.reader.totalsBySource(in: StoreReader.days(1, endingAt: now, calendar: utc))
        XCTAssertEqual(usd(today["api_equivalent_usd"]), panel.values.reduce(0) { $0 + $1.apiEquivUSD }, accuracy: 1e-4)
        XCTAssertEqual(today["calls"], 2)
        XCTAssertEqual(today["has_unpriced"], true)

        let app = MCPSpendQuery(target: .folder("\(ledger.home)/app/src"), range: .period(.last7Days))
        let week = try data(await answer(ledger, .spend(app)))
        let projects = try await ledger.reader.projects(in: StoreReader.days(7, endingAt: now, calendar: utc))
        let project = try XCTUnwrap(projects.first { $0.title == "app" })
        XCTAssertEqual(usd(week["api_equivalent_usd"]), project.totals.apiEquivUSD, accuracy: 1e-4)
        XCTAssertEqual(week["calls"], 2)
        XCTAssertEqual(week["project"]?["name"], "app")
        let named = try data(await answer(ledger, .spend(MCPSpendQuery(target: .project("APP"),
                                                                       range: .period(.last7Days)))))
        XCTAssertEqual(named, week)

        let session = try data(await answer(ledger, .spend(MCPSpendQuery(target: .session("A")))))
        XCTAssertEqual(session["scope"], "session")
        XCTAssertEqual(session["calls"], 2, "the whole session, not today")
        XCTAssertEqual(session["session"]?["title"], "Fix login")
        XCTAssertEqual(session["period"], .null)
        let codex = try data(await answer(ledger, .spend(MCPSpendQuery(agent: .codexCLI, range: .period(.allTime)))))
        XCTAssertEqual(codex["api_equivalent_usd"], .null, "unpriced is never $0")
        XCTAssertEqual(rows(codex, "by_model").map { $0["model"] }, ["mystery-model-9"])
    }

    func testUnknownPlacesAreSentencesNotZeros() async throws {
        let ledger = try await ledger()
        for target in [MCPSpendQuery.Target.session("nope"), .project("nope"), .folder("\(ledger.home)/new")] {
            guard case .failure(let message) = await answer(ledger, .spend(MCPSpendQuery(target: target))) else {
                XCTFail("\(target) must fail")
                continue
            }
            XCTAssertTrue(message.hasPrefix("Hoply "), message)
        }
        try await ledger.store.apply(batch("a", cwd: "\(ledger.home)/web", at: now, source: .copilotCLI))
        let twice = await answer(ledger, .spend(MCPSpendQuery(target: .session("a"))))
        XCTAssertEqual(twice, .failure("More than one agent has a session a: add `agent`."))
        let one = await answer(ledger, .spend(MCPSpendQuery(target: .session("a"), agent: .copilotCLI)))
        XCTAssertEqual(try data(one)["calls"], 1)
    }

    func testLimitsUseStoredReadingsForTheProjection() async throws {
        let ledger = try await ledger()
        let reset = now.addingTimeInterval(3 * 3_600)
        _ = try await ledger.store.recordLimitSamples([LimitSample(kind: .fiveHour, ts: now.addingTimeInterval(-1_800),
                                                                   utilization: 10, resetsAt: reset)])
        let live = LimitSample(kind: .fiveHour, ts: now, utilization: 20, resetsAt: reset)
        let limits = rows(try data(await answer(ledger, .limits, limits: [live])), "limits")
        XCTAssertEqual(limits.count, 1)
        XCTAssertEqual(limits[0]["used_percent"], .double(20))
        XCTAssertEqual(limits[0]["projected_percent_at_reset"], .double(80))
        let none = try data(await answer(ledger, .limits))
        XCTAssertEqual(rows(none, "limits"), [], "stored readings alone show nothing")
    }

    func testBudgetsAreEvaluatedFromTheLedgerNow() async throws {
        let ledger = try await ledger()
        let ids = try await ledger.store.projects(forCwds: ["\(ledger.home)/app", "\(ledger.home)/web"])
        let app = try XCTUnwrap(ids["\(ledger.home)/app"]).id
        let web = try XCTUnwrap(ids["\(ledger.home)/web"]).id
        let budgets = [Budget(id: "1", scope: .project(app), period: .monthly, capUSD: 100),
                       Budget(id: "2", scope: .project(web), period: .daily, capUSD: 1)]
        let here = rows(try data(await answer(ledger, .budget(folder: "\(ledger.home)/app/src"), budgets: budgets)),
                        "budgets")
        XCTAssertEqual(here.map { $0["name"] }, ["app monthly"])
        let spent = try await ledger.reader.budgetLedger(now: now, calendar: utc).spend(.project(app), .monthly).usd
        XCTAssertGreaterThan(spent, 0)
        XCTAssertEqual(usd(here[0]["left_usd"]), 100 - spent, accuracy: 1e-4)
        let all = try data(await answer(ledger, .budget(folder: nil), budgets: budgets))
        XCTAssertEqual(rows(all, "budgets").count, 2)
        let deny = [Budget(id: "3", scope: .agent(.claudeCode), period: .monthly, capUSD: spent / 2, action: .deny)]
        for (state, denies) in [(BudgetEnforcement.denies, MCPValue(true)), (.reconnectToEnforce, false)] {
            let live = MCPLiveState(budgets: deny, enforcement: [.claudeCode: state])
            let result = await ledger.reader.answer(.budget(folder: nil), live: live, now: now, calendar: utc,
                                                    home: ledger.home)
            XCTAssertEqual(rows(try data(result), "budgets").map { $0["denies_now"] }, [denies])
        }
        let none = try data(await answer(ledger, .budget(folder: nil)))
        XCTAssertEqual(none, ["folder": nil, "budgets": []])
    }
}
