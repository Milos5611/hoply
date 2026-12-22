@testable import AgentKit
import Foundation
import XCTest

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func date(_ text: String) -> Date {
    ISO8601DateFormatter().date(from: text)!
}

final class PreToolRequestTests: XCTestCase {
    private let router = HubRouter()

    private func outcome(_ path: String, _ payload: [String: Any]?) throws -> HubRouter.Outcome {
        let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(payload))
        return router.handle(HTTPRequest(method: "POST", path: path, headers: [:], body: body))
    }

    func testEachAgentsCapturedPreToolHookIsMarkedAndAnsweredWithNoDecision() throws {
        let claude = try outcome("/hooks/claude-code", Fixture.hookPayloads("claude_hooks.json")["PreToolUseBash"])
        XCTAssertEqual(claude.preTool, PreToolRequest(source: .claudeCode, sessionID: "abc123", cwd: "/Users/x/project",
                                                      tool: "Bash"))
        let copilot = try outcome("/hooks/copilot-cli/preToolUse",
                                  Fixture.hookPayloads("copilot_cli_hooks.json")["preToolUseArgsObject"])
        XCTAssertEqual(copilot.preTool, PreToolRequest(source: .copilotCLI, sessionID: "cp-9", cwd: "/Users/x/project",
                                                       tool: "bash"))
        let older = try outcome("/hooks/copilot-cli/preToolUse",
                                Fixture.hookPayloads("copilot_cli_hooks.json")["preToolUse"])
        XCTAssertEqual(older.preTool?.sessionID, "cp-9", "toolArgs as a string, before 1.0.112")
        let agy = try outcome("/hooks/antigravity-cli", Fixture.hookPayloads("antigravity_hooks.json")["PreToolUse"])
        XCTAssertEqual(agy.preTool, PreToolRequest(source: .antigravityCLI,
                                                   sessionID: "0f6b2c1e-7a3d-4c55-9e21-5b8d3f0a9c47",
                                                   cwd: "/Users/x/project", tool: "run_command"))
        for answer in [claude, copilot, older, agy] {
            XCTAssertEqual(answer.response, .json("{}"), "no budget: the agent's own permission flow decides")
        }
        XCTAssertFalse(claude.events.isEmpty, "the Claude hook still feeds the board")
    }

    func testOtherEventsAndAgentsAreNotPreToolRequests() throws {
        let claude = try Fixture.hookPayloads("claude_hooks.json")
        XCTAssertNil(try outcome("/hooks/claude-code", claude["PostToolUse"]).preTool)
        XCTAssertNil(try outcome("/hooks/claude-code", claude["PermissionRequest"]).preTool)
        XCTAssertNil(try outcome("/hooks/codex-cli", claude["PreToolUseBash"]).preTool, "Codex stays notify only")
        let copilot = try Fixture.hookPayloads("copilot_cli_hooks.json")
        XCTAssertNil(try outcome("/hooks/copilot-cli/postToolUse", copilot["preToolUseArgsObject"]).preTool,
                     "Copilot's event comes from the path")
        XCTAssertNil(try outcome("/hooks/antigravity-cli",
                                 Fixture.hookPayloads("antigravity_hooks.json")["PostToolUse"]).preTool)
        var cursor = try XCTUnwrap(claude["PreToolUseBash"])
        cursor["cursor_version"] = "1.0"
        XCTAssertNil(try outcome("/hooks/claude-code", cursor).preTool, "Cursor's calls are dropped")
    }
}

final class BudgetGateTests: XCTestCase {
    private let reason = "Hoply budget reached: Claude Code daily ($10.00 per day)."

    private func body(_ source: AgentSource) throws -> [String: Any] {
        let response = try XCTUnwrap(BudgetGate.denyResponse(for: source, reason: reason))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.contentType, "application/json")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    func testDenyShapesAreTheOnesEachAgentHonoured() throws {
        XCTAssertTrue(SettingsJSON.same(try body(.claudeCode), ["hookSpecificOutput": [
            "hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": reason]]))
        XCTAssertTrue(SettingsJSON.same(try body(.copilotCLI),
                                        ["permissionDecision": "deny", "permissionDecisionReason": reason]))
        XCTAssertTrue(SettingsJSON.same(try body(.antigravityCLI), ["decision": "deny", "reason": reason]))
        for source in [AgentSource.codexCLI, .qwenCode, .copilotIDE] {
            XCTAssertNil(BudgetGate.denyResponse(for: source, reason: reason), source.rawValue)
        }
        for source in PreToolRequest.sources {
            let text = String(decoding: try XCTUnwrap(BudgetGate.denyResponse(for: source, reason: reason)).body,
                              as: UTF8.self)
            XCTAssertFalse(text.contains("allow") || text.contains("ask"), "never allow or ask: \(text)")
        }
    }

    func testEnforcementPerAgent() {
        XCTAssertEqual(BudgetEnforcement.of(.claudeCode, connection: .connected), .denies)
        XCTAssertEqual(BudgetEnforcement.of(.copilotCLI, connection: .connected), .denies)
        XCTAssertEqual(BudgetEnforcement.of(.antigravityCLI, connection: .outdated), .reconnectToEnforce)
        XCTAssertEqual(BudgetEnforcement.of(.claudeCode, connection: .notConnected), .notConnected)
        XCTAssertEqual(BudgetEnforcement.of(.codexCLI, connection: .connected), .notifyOnly)
        XCTAssertEqual(BudgetEnforcement.of(.qwenCode, connection: nil), .notifyOnly)
        XCTAssertEqual(BudgetEnforcement.of(.copilotIDE, connection: nil), .notifyOnly)
    }
}

final class BudgetEvaluationTests: XCTestCase {
    private let now = date("2026-12-15T12:00:00Z")

    private func ledger(at now: Date, rows: [BudgetLedger.Row], merged: [Int64: Int64] = [:]) -> BudgetLedger {
        BudgetLedger(day: Budget.Period.daily.interval(containing: now, calendar: utc),
                     month: Budget.Period.monthly.interval(containing: now, calendar: utc), rows: rows,
                     mergedInto: merged)
    }

    private func row(_ project: Int64?, _ source: AgentSource, day: Double, month: Double,
                     unpricedToday: Bool = false, unpricedMonth: Bool = false) -> BudgetLedger.Row {
        BudgetLedger.Row(projectID: project, source: source, day: BudgetSpend(usd: day, hasUnpriced: unpricedToday),
                         month: BudgetSpend(usd: month, hasUnpriced: unpricedToday || unpricedMonth))
    }

    func testPeriodsAreTheLocalCalendarDayAndMonth() {
        XCTAssertEqual(Budget.Period.daily.interval(containing: now, calendar: utc),
                       DateInterval(start: date("2026-12-15T00:00:00Z"), end: date("2026-12-16T00:00:00Z")))
        XCTAssertEqual(Budget.Period.monthly.interval(containing: now, calendar: utc),
                       DateInterval(start: date("2026-12-01T00:00:00Z"), end: date("2027-01-01T00:00:00Z")))
        var tokyo = utc
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertEqual(Budget.Period.daily.interval(containing: now, calendar: tokyo).start,
                       date("2026-12-14T15:00:00Z"), "21:00 in Tokyo: its day began at its own midnight")
    }

    func testSpentShareStateAndPace() {
        let data = ledger(at: now, rows: [row(1, .claudeCode, day: 6, month: 40), row(2, .claudeCode, day: 2, month: 5),
                                          row(1, .copilotCLI, day: 1, month: 3), row(nil, .claudeCode, day: 1, month: 1)])
        let agent = BudgetStatus.evaluate(Budget(id: "a", scope: .agent(.claudeCode), period: .daily, capUSD: 10),
                                          ledger: data, now: now, calendar: utc)
        XCTAssertEqual(agent.spent, BudgetSpend(usd: 9))
        XCTAssertEqual(agent.share, 0.9, accuracy: 1e-9)
        XCTAssertEqual(agent.state, .warned)
        XCTAssertEqual(agent.projectedUSD ?? 0, 18, accuracy: 1e-9, "half the day gone, $9 spent")
        XCTAssertEqual(agent.title, "Claude Code daily")
        XCTAssertFalse(agent.denies)

        let project = BudgetStatus.evaluate(Budget(id: "p", name: " Hoply app ", scope: .project(1), period: .monthly,
                                                   capUSD: 40, action: .deny),
                                            ledger: data, now: now, calendar: utc)
        XCTAssertEqual(project.spent.usd, 43, "both agents in the project")
        XCTAssertEqual(project.state, .reached)
        XCTAssertTrue(project.denies)
        XCTAssertEqual(project.title, "Hoply app")
        XCTAssertTrue(project.denyReason.hasPrefix("Hoply budget reached: Hoply app"), project.denyReason)

        let under = BudgetStatus.evaluate(Budget(id: "u", scope: .agent(.copilotCLI), period: .daily, capUSD: 10,
                                                 warnShare: 0.5), ledger: data, now: now, calendar: utc)
        XCTAssertEqual(under.state, .under)

        let early = date("2026-12-15T00:30:00Z")
        let first = BudgetStatus.evaluate(Budget(id: "e", scope: .agent(.claudeCode), period: .daily, capUSD: 10),
                                          ledger: ledger(at: early, rows: [row(1, .claudeCode, day: 1, month: 1)]),
                                          now: early, calendar: utc)
        XCTAssertNil(first.projectedUSD, "no pace in the first hour of a day")
        XCTAssertNil(BudgetStatus.evaluate(Budget(id: "z", scope: .agent(.codexCLI), period: .monthly, capUSD: 10),
                                           ledger: data, now: now, calendar: utc).projectedUSD, "nothing spent")
    }

    func testUnpricedUsageIsReportedNeverZero() {
        let data = ledger(at: now, rows: [row(3, .codexCLI, day: 0, month: 2, unpricedMonth: true)])
        let daily = BudgetStatus.evaluate(Budget(id: "d", scope: .project(3), period: .daily, capUSD: 5),
                                          ledger: data, now: now, calendar: utc)
        XCTAssertFalse(daily.hasUnpriced, "the unpriced call was earlier this month")
        let monthly = BudgetStatus.evaluate(Budget(id: "m", scope: .project(3), period: .monthly, capUSD: 5),
                                            ledger: data, now: now, calendar: utc)
        XCTAssertTrue(monthly.hasUnpriced)
        XCTAssertEqual(monthly.spent.usd, 2)
    }

    func testRolloverStartsANewPeriodAndLiftsTheDeny() {
        let data = ledger(at: now, rows: [row(1, .claudeCode, day: 12, month: 12)])
        let budget = Budget(id: "r", scope: .agent(.claudeCode), period: .daily, capUSD: 10, action: .deny)
        XCTAssertTrue(BudgetStatus.evaluate(budget, ledger: data, now: now, calendar: utc).denies)
        let tomorrow = date("2026-12-16T00:00:01Z")
        let next = BudgetStatus.evaluate(budget, ledger: data, now: tomorrow, calendar: utc)
        XCTAssertEqual(next.spent, .zero, "yesterday's ledger says nothing about today")
        XCTAssertEqual(next.state, .under)
        XCTAssertEqual(next.period.start, date("2026-12-16T00:00:00Z"))
        var raised = budget
        raised.capUSD = 20
        XCTAssertFalse(BudgetStatus.evaluate(raised, ledger: data, now: now, calendar: utc).denies)
        var notify = budget
        notify.action = .notify
        XCTAssertFalse(BudgetStatus.evaluate(notify, ledger: data, now: now, calendar: utc).denies)
    }

    func testMergedProjectsCountTogether() {
        let data = ledger(at: now, rows: [row(5, .claudeCode, day: 4, month: 4), row(6, .claudeCode, day: 3, month: 3)],
                          merged: [6: 5])
        let statuses = BudgetStatus.evaluate([Budget(id: "x", scope: .project(6), period: .daily, capUSD: 7),
                                              Budget(id: "bad", scope: .project(5), period: .daily, capUSD: 0)],
                                             ledger: data, projectNames: [5: "app"], now: now, calendar: utc)
        XCTAssertEqual(statuses.map(\.id), ["x"], "an invalid budget is skipped")
        XCTAssertEqual(statuses.first?.spent.usd, 7, "a budget on the merged project follows it into its target")
        XCTAssertEqual(statuses.first?.title, "app daily")
    }
}

final class BudgetBlockTests: XCTestCase {
    private let now = date("2026-12-15T12:00:00Z")
    private let until = date("2026-12-16T00:00:00Z")

    private var matcher: ProjectMatcher {
        ProjectMatcher(
            sessions: [SessionKey(source: .claudeCode, id: "pinned"): 2],
            paths: ["/Users/x/app": .init(projectID: 1, repoAnchor: "/Users/x/app"),
                    "/Users/x/app/vendor/lib": .init(projectID: 3, repoAnchor: "/Users/x/app/vendor/lib"),
                    "/Users/x/notes": .init(projectID: 4)],
            roots: [.init(path: "/Users/x/app", projectID: 1, containsSubfolders: true),
                    .init(path: "/Users/x/app/vendor/lib", projectID: 3, containsSubfolders: true),
                    .init(path: "/Users/x/notes", projectID: 4, containsSubfolders: false),
                    .init(path: "/Users/x/old", projectID: 7, containsSubfolders: true)],
            rules: PathRules([.init(path: "/Users/x/app/docs", projectID: 4)]),
            mergedInto: [7: 1])
    }

    private func request(_ cwd: String?, source: AgentSource = .claudeCode, session: String = "s") -> PreToolRequest {
        PreToolRequest(source: source, sessionID: session, cwd: cwd, tool: "Bash")
    }

    private func blocked(_ blocks: BudgetBlocks, _ request: PreToolRequest, at time: Date? = nil,
                         realPath: @escaping (String) -> String? = { $0 }) -> String? {
        blocks.block(for: request, now: time ?? now, realPath: realPath)?.budgetID
    }

    func testProjectMatchingFollowsTheLedgersRules() {
        let m = matcher
        XCTAssertEqual(m.projectID(session: nil, cwd: "/Users/x/app", realPath: nil), 1)
        XCTAssertEqual(m.projectID(session: nil, cwd: "/Users/x/app/src/deep", realPath: nil), 1, "a new subfolder")
        XCTAssertEqual(m.projectID(session: nil, cwd: "/Users/x/app/vendor/lib/x", realPath: nil), 3, "nested repo")
        XCTAssertEqual(m.projectID(session: nil, cwd: "/Users/x/app/docs/a", realPath: nil), 4, "the user's rule")
        XCTAssertEqual(m.projectID(session: nil, cwd: "/Users/x/notes", realPath: nil), 4)
        XCTAssertNil(m.projectID(session: nil, cwd: "/Users/x/notes/sub", realPath: nil), "a folder is its own project")
        XCTAssertEqual(m.projectID(session: nil, cwd: "/Users/x/old/a", realPath: nil), 1, "merged")
        XCTAssertEqual(m.projectID(session: SessionKey(source: .claudeCode, id: "pinned"), cwd: "/Users/x/app",
                                   realPath: nil), 2, "the session's stored project wins")
        XCTAssertEqual(m.projectID(session: nil, cwd: "/tmp/link", realPath: "/Users/x/app/src"), 1, "the real path")
        XCTAssertNil(m.projectID(session: nil, cwd: nil, realPath: nil))
    }

    func testOnlyReachedDenyBudgetsBlockAndOnlyTheirScope() {
        func status(_ budget: Budget, spent: Double) -> BudgetStatus {
            let interval = DateInterval(start: date("2026-12-15T00:00:00Z"), end: until)
            return BudgetStatus.evaluate(budget, ledger: BudgetLedger(day: interval, month: interval, rows: [
                BudgetLedger.Row(projectID: 1, source: .copilotCLI, day: BudgetSpend(usd: spent),
                                 month: BudgetSpend(usd: spent)),
            ], mergedInto: [7: 1]), now: now, calendar: utc)
        }
        let blocks = BudgetBlocks(statuses: [
            status(Budget(id: "agent", scope: .agent(.copilotCLI), period: .daily, capUSD: 5, action: .deny), spent: 6),
            status(Budget(id: "notify", scope: .agent(.claudeCode), period: .daily, capUSD: 5), spent: 6),
            status(Budget(id: "project", scope: .project(7), period: .daily, capUSD: 5, action: .deny), spent: 6),
            status(Budget(id: "under", scope: .agent(.antigravityCLI), period: .daily, capUSD: 50, action: .deny),
                   spent: 6),
        ], matcher: matcher)
        XCTAssertEqual(blocks.blocks.map(\.budgetID), ["agent", "project"])
        XCTAssertEqual(blocks.blocks.last?.scope, .project(1), "a merged project's block is on its target")
        XCTAssertEqual(blocked(blocks, request("/elsewhere", source: .copilotCLI)), "agent")
        XCTAssertEqual(blocked(blocks, request("/Users/x/app/src")), "project")
        XCTAssertNil(blocked(blocks, request("/Users/x/notes")), "another project")
        XCTAssertNil(blocked(blocks, request("/Users/x/app", session: "pinned")), "pinned elsewhere")
        XCTAssertNil(blocked(blocks, request("/elsewhere", source: .antigravityCLI)))
        XCTAssertNil(blocked(blocks, request("/Users/x/app/src"), at: until), "the period rolled over")
        XCTAssertNil(blocked(.none, request("/Users/x/app")))

        let deny = BudgetGate.response(for: request("/Users/x/app", source: .antigravityCLI), blocks: blocks,
                                       now: now, realPath: { $0 })
        XCTAssertTrue(String(decoding: deny?.body ?? Data(), as: UTF8.self)
            .contains(#""reason":"Hoply budget reached: "#))
    }

    func testRealPathIsOnlyAskedForProjectBlocks() {
        var asked = 0
        let agentOnly = BudgetBlocks(blocks: [BudgetBlock(budgetID: "a", scope: .agent(.claudeCode), reason: "r",
                                                          until: until)], matcher: matcher)
        XCTAssertEqual(blocked(agentOnly, request("/Users/x/app"), realPath: { asked += 1; return $0 }), "a")
        XCTAssertNil(blocked(agentOnly, request("/Users/x/app", source: .copilotCLI),
                             realPath: { asked += 1; return $0 }))
        XCTAssertEqual(asked, 0)
    }
}

final class BudgetAlertTests: XCTestCase {
    private let now = date("2026-12-15T12:00:00Z")

    private let connected: [AgentSource: BudgetEnforcement] = [.claudeCode: .denies, .copilotCLI: .denies,
                                                               .antigravityCLI: .denies, .codexCLI: .notifyOnly]

    private func status(_ spent: Double, cap: Double = 10, unpriced: Bool = false, action: Budget.Action = .notify,
                        at time: Date? = nil, scope: Budget.Scope = .agent(.claudeCode),
                        period: Budget.Period = .daily) -> BudgetStatus {
        let time = time ?? now
        let day = Budget.Period.daily.interval(containing: time, calendar: utc)
        let source: AgentSource = if case .agent(let source) = scope { source } else { .claudeCode }
        let ledger = BudgetLedger(day: day, month: Budget.Period.monthly.interval(containing: time, calendar: utc),
                                  rows: [BudgetLedger.Row(projectID: 1, source: source,
                                                          day: BudgetSpend(usd: spent, hasUnpriced: unpriced),
                                                          month: BudgetSpend(usd: spent, hasUnpriced: unpriced))])
        return BudgetStatus.evaluate(Budget(id: "b1", scope: scope, period: period, capUSD: cap, action: action),
                                     ledger: ledger, projectName: "app", now: time, calendar: utc)
    }

    private func capBody(_ status: BudgetStatus, _ enforcement: [AgentSource: BudgetEnforcement]) -> String? {
        var policy = NotificationPolicy(calendar: utc)
        return policy.budgetsUpdated([status], enforcement: enforcement, now: now).post.first?.body
    }

    func testTheCapAlertClaimsADenyOnlyWhereOneHappens() throws {
        let codex = status(11, action: .deny, scope: .agent(.codexCLI))
        XCTAssertEqual(codex.budget.action, .notify, "Codex has no hook that can deny")
        XCTAssertFalse(codex.denies)
        XCTAssertTrue(BudgetBlocks(statuses: [codex], matcher: ProjectMatcher()).isEmpty)
        XCTAssertEqual(capBody(codex, connected), "$11.00 of $10.00 today.")
        let qwen = status(11, action: .deny, scope: .agent(.qwenCode))
        XCTAssertFalse(qwen.denies)
        XCTAssertEqual(capBody(qwen, connected), "$11.00 of $10.00 today.")

        let project = status(11, action: .deny, scope: .project(1))
        XCTAssertEqual(capBody(project, connected),
                       "$11.00 of $10.00 today. New Claude Code, Copilot CLI and Antigravity CLI tool calls are denied "
                           + "until tomorrow.")
        XCTAssertEqual(capBody(project, [.claudeCode: .denies, .copilotCLI: .reconnectToEnforce,
                                         .antigravityCLI: .notConnected]),
                       "$11.00 of $10.00 today. New Claude Code tool calls are denied until tomorrow. Update Copilot "
                           + "CLI in Settings → Agents to deny its tool calls.")

        let outdated = status(11, action: .deny)
        XCTAssertEqual(capBody(outdated, [.claudeCode: .reconnectToEnforce]),
                       "$11.00 of $10.00 today. Update Claude Code in Settings → Agents to deny its tool calls.")
        XCTAssertEqual(capBody(outdated, [.claudeCode: .notConnected]), "$11.00 of $10.00 today.")
        XCTAssertEqual(capBody(outdated, [:]), "$11.00 of $10.00 today.", "nothing known, nothing claimed")

        let monthly = status(41, cap: 40, action: .deny, period: .monthly)
        XCTAssertEqual(capBody(monthly, connected),
                       "$41.00 of $40.00 this month. New tool calls are denied until next month.")
        XCTAssertTrue(monthly.denyReason.contains("($40.00 per month)") && monthly.denyReason.contains("next month"),
                      monthly.denyReason)
    }

    func testWarnAndCapOncePerPeriod() {
        var policy = NotificationPolicy(calendar: utc)
        XCTAssertTrue(policy.budgetsUpdated([status(5)], now: now).isEmpty)
        let warn = policy.budgetsUpdated([status(8.5)], now: now).post
        XCTAssertEqual(warn.map(\.title), ["Claude Code daily budget at 85%"])
        XCTAssertEqual(warn.first?.body, "$8.50 of $10.00 today, on pace for $17.00.")
        XCTAssertEqual(warn.first?.cause, .budget)
        XCTAssertEqual(warn.first?.kind, .budget, "a tap opens Spending, not Limits")
        XCTAssertEqual(NotificationCause.budget.kind, .budget)
        XCTAssertEqual(NotificationCause(.budget), .budget)
        XCTAssertEqual(warn.first?.interruption, .passive)
        XCTAssertEqual(warn.first?.threadID, NotificationPolicy.budgetsThreadID)
        XCTAssertTrue(policy.budgetsUpdated([status(9)], now: now).isEmpty, "once per period")
        let cap = policy.budgetsUpdated([status(10.5, action: .deny)], enforcement: connected, now: now).post
        XCTAssertEqual(cap.map(\.title), ["Claude Code daily budget reached"])
        XCTAssertEqual(cap.first?.body, "$10.50 of $10.00 today. New tool calls are denied until tomorrow.")
        XCTAssertEqual(cap.first?.interruption, .active)
        XCTAssertTrue(policy.budgetsUpdated([status(12)], now: now).isEmpty)

        let raised = policy.budgetsUpdated([status(17, cap: 20)], now: now).post
        XCTAssertEqual(raised.count, 1, "a raised cap is a new budget")
        let tomorrow = date("2026-12-16T13:00:00Z")
        XCTAssertEqual(policy.budgetsUpdated([status(11, at: tomorrow)], now: tomorrow).post.map(\.title),
                       ["Claude Code daily budget reached"], "a new period alerts again, straight at the cap")
        XCTAssertTrue(policy.budgetsUpdated([status(11, at: tomorrow)], now: tomorrow).isEmpty)
    }

    func testUnpricedMasterSwitchAndQuietHours() {
        var policy = NotificationPolicy(calendar: utc)
        let body = policy.budgetsUpdated([status(8, unpriced: true)], now: now).post.first?.body
        XCTAssertEqual(body, "$8.00+ of $10.00 today, on pace for $16.00. Includes unpriced usage, so the real spend "
                       + "is higher.")
        var off = NotificationPolicy(preferences: NotificationPreferences(enabled: false), calendar: utc)
        XCTAssertTrue(off.budgetsUpdated([status(11)], now: now).isEmpty)
        var quiet = NotificationPolicy(preferences: NotificationPreferences(quietHours: QuietHours(start: 11 * 60,
                                                                                                   end: 13 * 60)),
                                       calendar: utc)
        XCTAssertTrue(quiet.budgetsUpdated([status(11)], now: now).isEmpty)
        let later = date("2026-12-15T14:00:00Z")
        XCTAssertEqual(quiet.budgetsUpdated([status(11, at: later)], now: later).post.count, 1,
                       "held back by quiet hours, not lost")
    }
}

final class BudgetSettingsTests: XCTestCase {
    func testChangingScopeToAnAgentThatCantDenyResetsDeny() {
        let denying = Budget(scope: .project(1), period: .daily, capUSD: 10, action: .deny)
        for source in [AgentSource.codexCLI, .qwenCode] {
            var budget = denying
            budget.scope = .agent(source)
            XCTAssertEqual(budget.action, .notify, source.rawValue)
            budget.scope = .project(1)
            XCTAssertEqual(budget.action, .notify, "deny does not come back")
        }
        var budget = denying
        budget.scope = .agent(.claudeCode)
        XCTAssertEqual(budget.action, .deny)
    }

    func testBudgetsDecodeLeniently() throws {
        let json = """
            {"budgets": [
              {"id": "a", "scope": "agent", "agent": "claude-code", "period": "daily", "capUSD": 10},
              {"id": "p", "name": "App", "scope": "project", "project": 4, "period": "monthly", "capUSD": 200,
               "warnShare": 0.5, "action": "deny"},
              {"id": "a", "scope": "agent", "agent": "codex-cli", "period": "daily", "capUSD": 3},
              {"id": "c", "scope": "agent", "agent": "codex-cli", "period": "daily", "capUSD": 3, "action": "deny"},
              {"id": "x", "scope": "agent", "agent": "nope", "period": "daily", "capUSD": 3},
              {"id": "y", "scope": "agent", "agent": "qwen-code", "period": "weekly", "capUSD": 3},
              {"id": "z", "scope": "agent", "agent": "qwen-code", "period": "daily", "capUSD": -1},
              {"id": "w", "scope": "agent", "agent": "qwen-code", "period": "daily", "capUSD": 1, "warnShare": 2,
               "action": "explode"},
              42
            ], "port": 4319}
            """
        let settings = AppSettings.decode(Data(json.utf8))
        XCTAssertEqual(settings.port, 4319)
        XCTAssertEqual(settings.budgets.map(\.id), ["a", "p", "c"])
        XCTAssertEqual(settings.budgets.last?.action, .notify, "a hand-edited deny for Codex reads as notify")
        XCTAssertEqual(settings.budgets.first, Budget(id: "a", scope: .agent(.claudeCode), period: .daily, capUSD: 10))
        XCTAssertEqual(settings.budgets[1], Budget(id: "p", name: "App", scope: .project(4), period: .monthly,
                                                   capUSD: 200, warnShare: 0.5, action: .deny))
        XCTAssertEqual(AppSettings.decode(settings.encoded()), settings)
        XCTAssertEqual(AppSettings.decode(Data(#"{"budgets": "x"}"#.utf8)).budgets, [], "none by default")
        XCTAssertEqual(AppSettings().budgets, [])
    }
}

final class BudgetHubTests: XCTestCase {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [AgentEvent] = []
        func add(_ events: [AgentEvent]) { lock.withLock { all += events } }
        var count: Int { lock.withLock { all.count } }
    }

    private var server: HubServer!
    private var port: UInt16 = 0
    private let events = Events()

    override func setUp() async throws {
        server = HubServer()
        port = UInt16.random(in: 38_000...39_999)
        let listening = expectation(description: "listening")
        let events = events
        server.onStatus = { status in if case .listening = status { listening.fulfill() } }
        server.onEvents = { events.add($0) }
        server.start(port: port)
        await fulfillment(of: [listening], timeout: 5)
    }

    override func tearDown() async throws {
        server.stop()
    }

    private static func shell(_ command: String, input: Data) throws -> (output: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(input)
        try stdin.fileHandleForWriting.close()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }

    private static func commands(port: Int) throws -> [(AgentSource, String, Data)] {
        func body(_ file: String, _ key: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: try XCTUnwrap(try Fixture.hookPayloads(file)[key]))
        }
        return [(.claudeCode, ClaudeCodeHooks(port: port).preToolCommand, try body("claude_hooks.json", "PreToolUseBash")),
                (.copilotCLI, CopilotCLIHooks(port: port).preToolCommand,
                 try body("copilot_cli_hooks.json", "preToolUseArgsObject")),
                (.antigravityCLI, AntigravityHooks(port: port).preToolCommand,
                 try body("antigravity_hooks.json", "PreToolUse"))]
    }

    private func run(port: Int) async throws -> [(AgentSource, String, Int32)] {
        let commands = try Self.commands(port: port)
        return try await Task.detached {
            try commands.map { source, command, body in
                let (output, status) = try Self.shell(command, input: body)
                return (source, output, status)
            }
        }.value
    }

    func testABlockedAgentsHookPrintsItsDenyAndTheEventsStillArrive() async throws {
        let until = Date().addingTimeInterval(3_600)
        server.setBudgetBlocks(BudgetBlocks(blocks: PreToolRequest.sources.map {
            BudgetBlock(budgetID: $0.rawValue, scope: .agent($0), reason: "Hoply budget reached: test", until: until)
        }, matcher: ProjectMatcher()))
        for (source, output, status) in try await run(port: Int(port)) {
            XCTAssertEqual(status, 0, source.rawValue)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
                                     output)
            let expected = try XCTUnwrap(BudgetGate.denyResponse(for: source, reason: "Hoply budget reached: test"))
            XCTAssertTrue(SettingsJSON.same(json, try JSONSerialization.jsonObject(with: expected.body)), output)
        }
        XCTAssertGreaterThan(events.count, 0, "a denied call still reaches the board")
    }

    func testNoBlockAnswersNoDecision() async throws {
        server.setBudgetBlocks(BudgetBlocks(blocks: [BudgetBlock(budgetID: "x", scope: .agent(.codexCLI), reason: "r",
                                                                 until: .distantFuture)], matcher: ProjectMatcher()))
        let outputs = try await run(port: Int(port))
        XCTAssertEqual(outputs.map(\.1), ["{}", "{}", "{}\n"])
        XCTAssertEqual(outputs.map(\.2), [0, 0, 0])
    }

    func testHoplyDownLetsTheToolRunAndExitsZero() async throws {
        server.stop()
        let started = Date()
        let outputs = try await run(port: Int(port))
        XCTAssertEqual(outputs.map(\.1), ["", "", "{}\n"], "nothing, or agy's documented no decision")
        XCTAssertEqual(outputs.map(\.2), [0, 0, 0], "Copilot denies the tool on a non-zero exit")
        XCTAssertLessThan(Date().timeIntervalSince(started), 7)
    }
}
