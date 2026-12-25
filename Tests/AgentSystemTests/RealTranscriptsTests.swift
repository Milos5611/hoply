import AgentKit
import AgentSystem
import Foundation
import XCTest

/// Opt-in: `HOPLY_REAL_TRANSCRIPTS=1 swift test --filter RealTranscriptsTests`. Reads the real `~/.claude`
/// (read-only) into a temporary database and compares ledger totals with Claude Code's own `cost-state`.
final class RealTranscriptsTests: XCTestCase {
    func testConversationsFromRealTranscriptsFitTheirRecord() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOPLY_REAL_TRANSCRIPTS"] == "1",
                          "Set HOPLY_REAL_TRANSCRIPTS=1 to read the real ~/.claude")
        let directory = try TempDirectory()
        let reader = ConversationReader(configuration: LedgerConfiguration(databasePath: directory.path("hoply.sqlite"),
                                                                           copilotHome: directory.path("copilot"),
                                                                           pricingOverridesURL: nil,
                                                                           watchForChanges: false,
                                                                           codexHome: directory.path("codex"),
                                                                           folders: [.claude]))
        let files = ClaudeTranscriptIngester().discover().filter { !$0.path.contains("/subagents/") }.prefix(40)
        var roles: [RemoteTranscript.Role: Int] = [:]
        var markup = 0
        var truncated = 0
        var slowest: TimeInterval = 0
        for file in files {
            let id = URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
            let started = Date()
            let transcript = await reader.transcript(for: "claude-code:" + id, device: "real", answerID: nil)
            slowest = max(slowest, Date().timeIntervalSince(started))
            XCTAssertNil(transcript.problem, id)
            XCTAssertLessThanOrEqual(try RemoteSchema.record(transcript).payload.count, RemoteTranscriptPolicy.byteLimit)
            for message in transcript.messages { roles[message.role, default: 0] += 1 }
            markup += transcript.messages.filter { $0.role == .user && $0.text.hasPrefix("<") }.count
            if transcript.truncated { truncated += 1 }
        }
        print("Conversations from \(files.count) transcripts (\(truncated) truncated): \(roles.sorted { $0.key.rawValue < $1.key.rawValue }), \(markup) user messages starting with markup; slowest \(String(format: "%.2f", slowest)) s")
        XCTAssertLessThan(slowest, 2)
    }

    func testLedgerMatchesCostState() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOPLY_REAL_TRANSCRIPTS"] == "1",
                          "Set HOPLY_REAL_TRANSCRIPTS=1 to ingest the real ~/.claude")
        let directory = try TempDirectory()
        let databasePath = directory.path("hoply.sqlite")
        let ledger = try Ledger(configuration: LedgerConfiguration(databasePath: databasePath,
                                                                   copilotHome: directory.path("copilot"),
                                                                   pricingOverridesURL: nil,
                                                                   watchForChanges: false))
        let started = Date()
        await ledger.ingest.start()
        let elapsed = Date().timeIntervalSince(started)
        let progress = await ledger.ingest.progress
        print("Ingested \(progress.filesDone)/\(progress.filesTotal) files, \(progress.bytesTotal / 1_000_000) MB in \(String(format: "%.1f", elapsed)) s; error: \(progress.lastError ?? "none")")
        XCTAssertNil(progress.lastError)
        XCTAssertFalse(progress.isBackfilling)

        let costStates = Self.lastCostStates(ClaudeTranscriptIngester())
        let table = PricingTable.bundled()
        let keys = costStates.keys.map { SessionKey(source: .claudeCode, id: $0) }
        let totals = try await ledger.reader.sessionTotals(for: keys)
        let inspector = try SQLiteConnection(path: databasePath, readOnly: true)

        var within = 0
        var compared = 0
        var lines: [String] = []
        for (id, state) in costStates.sorted(by: { $0.key < $1.key }) {
            let localReported = state.models.filter { table.isLocal($0.key) }.reduce(0) { $0 + $1.value.costUSD }
            let reported = state.totalCostUSD - localReported
            guard reported > 0.0001 else { continue }
            compared += 1
            let key = SessionKey(source: .claudeCode, id: id)
            let ledgerCost = totals[key]?.costUSD ?? 0
            let error = (ledgerCost - reported) / reported
            if abs(error) <= 0.02 {
                within += 1
                continue
            }
            let summary = try await ledger.reader.session(key)
            let subagentCost = try inspector.queryOne(
                "SELECT COALESCE(SUM(cost_usd), 0) FROM usage WHERE source = 'claude-code' AND session_id = ? AND sidechain = 1",
                [id]) { $0.double(0) } ?? 0
            lines.append(String(format: "%@  reported %8.4f  ledger %8.4f  %+6.1f%%  subagents %7.4f  %@",
                                String(id.prefix(8)), reported, ledgerCost, error * 100, subagentCost,
                                Self.reason(state: state, summary: summary, table: table, ledgerCost: ledgerCost,
                                            reported: reported)))
        }
        var flagged: [String] = []
        for (id, state) in costStates {
            let summary = try await ledger.reader.session(SessionKey(source: .claudeCode, id: id))
            for row in PricingCalibration.check(state, table: table, at: summary?.lastAt ?? started) where row.isOff {
                flagged.append("\(row.model) reported \(row.reportedUSD) computed \(row.computedUSD.map { String($0) } ?? "unpriced")")
            }
        }

        // Live sessions (including the one running this test) keep writing, so compare settled history only.
        let settled = DateInterval(start: .distantPast, end: started.addingTimeInterval(-600))
        let firstPass = try await ledger.reader.overview()
        let firstSettled = try await ledger.reader.totalsBySource(in: settled)
        await ledger.ingest.reindex()
        let secondSettled = try await ledger.reader.totalsBySource(in: settled)
        XCTAssertEqual(firstSettled[.claudeCode]?.tokens, secondSettled[.claudeCode]?.tokens)
        XCTAssertEqual(firstSettled[.claudeCode]?.calls, secondSettled[.claudeCode]?.calls)
        XCTAssertEqual(firstSettled[.claudeCode]?.costUSD ?? 0, secondSettled[.claudeCode]?.costUSD ?? -1, accuracy: 1e-6)

        print("Sessions with a cost-state: \(compared); ledger within 2%: \(within)")
        print("Outliers:\n" + lines.joined(separator: "\n"))
        print("Price-level calibration flags: \(flagged.isEmpty ? "none" : flagged.joined(separator: "; "))")
        print("All time: \(String(format: "$%.2f", firstPass.allTime.costUSD)) cost, \(String(format: "$%.2f", firstPass.allTime.apiEquivUSD)) API-equivalent, \(firstPass.allTime.calls) calls, unpriced: \(firstPass.allTime.hasUnpriced)")
        XCTAssertGreaterThanOrEqual(within, 5)
    }

    private static func reason(state: ClaudeCostState, summary: SessionSummary?, table: PricingTable,
                               ledgerCost: Double, reported: Double) -> String {
        var reasons: [String] = []
        if summary?.totals.hasUnpriced == true { reasons.append("unpriced model") }
        let ledgerModels = Dictionary(uniqueKeysWithValues: (summary?.models ?? []).map { ($0.model, $0.totals.tokens) })
        for (model, usage) in state.models where !table.isLocal(model) {
            let logged = ledgerModels[model] ?? TokenCounts()
            let missing = usage.tokens.promptTokens - logged.promptTokens
            if Double(missing) > 0.02 * Double(max(usage.tokens.promptTokens, 1)) {
                reasons.append("\(model): \(missing) prompt tokens billed but not in the transcript")
            } else if Double(-missing) > 0.02 * Double(max(usage.tokens.promptTokens, 1)) {
                reasons.append("\(model): \(-missing) prompt tokens after the last cost-state (resumed or killed)")
            }
        }
        if reasons.isEmpty { reasons.append(ledgerCost > reported ? "usage after the last cost-state" : "unlogged calls") }
        return reasons.joined(separator: "; ")
    }

    /// The last `cost-state` per session, reading files oldest first so later files win.
    private static func lastCostStates(_ ingester: ClaudeTranscriptIngester) -> [String: ClaudeCostState] {
        var states: [String: ClaudeCostState] = [:]
        for file in ingester.discover().reversed() {
            guard let data = FileManager.default.contents(atPath: file.path) else { continue }
            for line in JSONLines.complete(in: data).lines {
                if case .costState(let state) = ClaudeTranscriptParser.item(from: line) { states[state.sessionID] = state }
            }
        }
        return states
    }
}
