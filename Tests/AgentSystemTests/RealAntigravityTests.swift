import AgentKit
import AgentSystem
import Foundation
import XCTest

final class RealAntigravityTests: XCTestCase {
    func testLedgerMatchesTheTranscripts() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOPLY_REAL_ANTIGRAVITY"] == "1",
                          "Set HOPLY_REAL_ANTIGRAVITY=1 to ingest the real ~/.gemini/antigravity-cli (only read)")
        let real = AntigravityTranscriptIngester()
        let files = real.discover()
        try XCTSkipIf(files.isEmpty, "No conversations in \(real.brainDirectory)")
        var expected = TokenCounts()
        var calls = 0
        for file in files {
            for line in try String(contentsOfFile: file.path, encoding: .utf8).split(separator: "\n") {
                guard let step = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      step["type"] as? String == "PLANNER_RESPONSE" else { continue }
                calls += 1
                expected = expected + TokenCounts(input: step["input_tokens"] as? Int ?? 0,
                                                  output: step["output_tokens"] as? Int ?? 0,
                                                  cacheRead: step["cache_read_tokens"] as? Int ?? 0)
            }
        }
        let directory = try TempDirectory()
        let ledger = try Ledger(configuration: LedgerConfiguration(databasePath: directory.path("hoply.sqlite"),
                                                                   claudeConfigDirectory: directory.path("claude"),
                                                                   copilotHome: directory.path("copilot"),
                                                                   pricingOverridesURL: nil, watchForChanges: false,
                                                                   folders: [.gemini], geminiHome: real.home))
        await ledger.ingest.start()
        let progress = await ledger.ingest.progress
        XCTAssertNil(progress.lastError)
        let all = DateInterval(start: .distantPast, end: .distantFuture)
        let totals = try await ledger.reader.totalsBySource(in: all)[.antigravityCLI] ?? .zero
        XCTAssertEqual(totals.calls, calls)
        XCTAssertEqual(totals.tokens, expected)
        XCTAssertFalse(totals.hasUnpriced, "every Gemini 4 Hydrogen effort level is priced")
        let sessions = try await ledger.reader.sessions(in: all, source: .antigravityCLI).sessions
        XCTAssertEqual(sessions.count, files.count)
        XCTAssertTrue(sessions.allSatisfy { $0.cwd != nil }, "every conversation has its workspace folder")
        await ledger.ingest.stop()
    }
}
