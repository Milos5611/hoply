import AgentKit
@testable import AgentSystem
import Foundation
import XCTest

final class AntigravityIngestTests: XCTestCase {
    private let id = "0f6b2c1e-7a3d-4c55-9e21-5b8d3f0a9c47"
    private var key: SessionKey { SessionKey(source: .antigravityCLI, id: id) }
    private var logs: String { "gemini/antigravity-cli/brain/\(id)/.system_generated/logs" }
    private var transcript: String { logs + "/transcript.jsonl" }
    private var metadata: String { "gemini/antigravity-cli/cache/conversation_metadata.json" }

    private func step(_ index: Int, input: Int, cached: Int, output: Int, at time: String) -> String {
        #"{"step_index": \#(index), "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "\#(time)", "model": "gemini-4-hydrogen-xhigh", "input_tokens": \#(input), "cache_read_tokens": \#(cached), "output_tokens": \#(output), "content": "x"}"#
            + "\n"
    }

    private func prompt(_ index: Int, at time: String) -> String {
        #"{"step_index": \#(index), "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": "\#(time)", "content": "x"}"#
            + "\n"
    }

    private func metadata(title: String, cwd: String?) -> String {
        let uris = cwd.map { #"["file://\#($0)"]"# } ?? "[]"
        return #"{"conversations": {"\#(id)": {"summary": {"ID": "\#(id)", "Title": "\#(title)", "Preview": "x", "WorkspaceURIs": \#(uris), "AppDataDir": "antigravity-cli"}}}}"#
    }

    private func makeLedger(_ directory: TempDirectory) throws -> Ledger {
        try Ledger(configuration: LedgerConfiguration(databasePath: directory.path("hoply.sqlite"),
                                                      claudeConfigDirectory: directory.path("claude"),
                                                      copilotHome: directory.path("copilot"),
                                                      pricingOverridesURL: nil, watchForChanges: false,
                                                      codexHome: directory.path("codex"),
                                                      geminiHome: directory.path("gemini")))
    }

    func testBackfillTailRewriteAndReindexNeverDoubleCount() async throws {
        let directory = try TempDirectory()
        try directory.write(metadata, metadata(title: "", cwd: "/Users/dev/Project/demo"))
        try directory.write(transcript, prompt(0, at: "2026-12-07T16:54:28Z")
                            + step(1, input: 10_688, cached: 0, output: 208, at: "2026-12-07T16:54:29Z")
                            + step(3, input: 2_293, cached: 8_639, output: 617, at: "2026-12-07T16:54:33Z"))
        try directory.write(logs + "/chunks/transcript/00000000.jsonl", prompt(0, at: "2026-12-07T16:54:28Z"))
        try directory.write("gemini/antigravity-cli/brain/notes/.system_generated/logs/x.jsonl", "{}\n")

        var ledger = try makeLedger(directory)
        await ledger.ingest.start()
        var summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.totals.calls, 2)
        XCTAssertEqual(summary?.totals.tokens, TokenCounts(input: 12_981, output: 825, cacheRead: 8_639))
        XCTAssertEqual(summary?.turns, 1)
        XCTAssertEqual(summary?.cwd, "/Users/dev/Project/demo")
        XCTAssertEqual(summary?.transcriptPath, ClaudeTranscriptIngester.canonical(directory.path(transcript)))
        XCTAssertNil(summary?.title)
        let expected = (12_981 * 1.5 + 825 * 7.5 + 8_639 * 0.075) / 1_000_000
        XCTAssertEqual(try XCTUnwrap(summary?.totals.apiEquivUSD), expected, accuracy: 1e-12)
        var progress = await ledger.ingest.progress
        XCTAssertEqual(progress.filesTotal, 1, "only each conversation's transcript.jsonl")
        XCTAssertNil(progress.lastError)

        try directory.append(transcript, prompt(4, at: "2026-12-07T16:58:21Z")
                             + step(6, input: 11_759, cached: 0, output: 37, at: "2026-12-07T16:58:21Z"))
        try directory.write(metadata, metadata(title: "Count the files", cwd: "/Users/dev/Project/demo"))
        try directory.write(logs + "/transcript_full.jsonl", "")
        await ledger.ingest.tailTranscript(atPath: directory.path(logs + "/transcript_full.jsonl"))
        summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.totals.calls, 3, "the hook names transcript_full.jsonl; its sibling is read")
        XCTAssertEqual(summary?.turns, 2)
        XCTAssertEqual(summary?.title, "Count the files")
        let settled = summary?.totals

        await ledger.ingest.stop()
        ledger = try makeLedger(directory)
        await ledger.ingest.start()
        let full = try String(contentsOfFile: directory.path(transcript), encoding: .utf8)
        try directory.write(transcript, "\n" + full)
        await ledger.ingest.rescan()
        summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.totals, settled, "a rewritten file is read again and lands on the same rows")
        XCTAssertEqual(summary?.turns, 2)

        await ledger.ingest.reindex()
        summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.totals, settled)
        progress = await ledger.ingest.progress
        XCTAssertNil(progress.lastError)
    }

    func testAFolderLearnedLaterGivesTheRowsTheirProject() async throws {
        let directory = try TempDirectory()
        try directory.write(transcript, prompt(0, at: "2026-12-07T16:54:28Z")
                            + step(1, input: 100, cached: 0, output: 10, at: "2026-12-07T16:54:29Z"))
        try directory.write(metadata, metadata(title: "Interactive", cwd: nil))
        let ledger = try makeLedger(directory)
        await ledger.ingest.start()
        var summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.totals.calls, 1)
        XCTAssertEqual(summary?.title, "Interactive")
        XCTAssertNil(summary?.cwd, "an interactive conversation's metadata names no folder")
        XCTAssertNil(summary?.project)

        try directory.write("gemini/antigravity-cli/cache/last_conversations.json",
                            #"{"/Users/dev/Project/demo": "\#(id)", "relative": "other"}"#)
        await ledger.ingest.rescan()
        await ledger.ingest.waitUntilIdle()
        summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.cwd, "/Users/dev/Project/demo")
        XCTAssertEqual(summary?.project?.root, "/Users/dev/Project/demo")
        XCTAssertEqual(summary?.totals.calls, 1, "read again, not counted again")
        XCTAssertEqual(summary?.turns, 1)
    }

    func testTheHooksFolderPlacesRowsAlsoAfterARelaunch() async throws {
        let directory = try TempDirectory()
        try directory.write(transcript, prompt(0, at: "2026-12-07T16:54:28Z")
                            + step(1, input: 100, cached: 0, output: 10, at: "2026-12-07T16:54:29Z"))
        var ledger = try makeLedger(directory)
        await ledger.ingest.start()
        var summary = try await ledger.reader.session(key)
        XCTAssertNil(summary?.project, "no folder in agy's own files")
        await ledger.ingest.stop()

        ledger = try makeLedger(directory)
        await ledger.ingest.start()
        await ledger.notePlaces([key: "/Users/dev/Project/older", SessionKey(source: .codexCLI, id: "c1"): "/x"])
        await ledger.ingest.waitUntilIdle()
        summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.cwd, "/Users/dev/Project/older")
        XCTAssertEqual(summary?.project?.root, "/Users/dev/Project/older", "rows read in the last run get it too")
        XCTAssertEqual(summary?.totals.calls, 1)
        XCTAssertEqual(summary?.turns, 1)
        let codex = try await ledger.reader.session(SessionKey(source: .codexCLI, id: "c1"))
        XCTAssertNil(codex, "only Antigravity takes its folder from the hooks")
        await ledger.ingest.stop()

        try directory.append(transcript, step(3, input: 50, cached: 0, output: 5, at: "2026-12-07T16:55:00Z"))
        ledger = try makeLedger(directory)
        await ledger.ingest.start()
        summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.totals.calls, 2)
        XCTAssertEqual(summary?.project?.root, "/Users/dev/Project/older", "the stored folder places new rows")
    }

    func testRowsReadWithoutAFolderAreReadAgainAfterARelaunchOnceOneIsKnown() async throws {
        let directory = try TempDirectory()
        try directory.write(transcript, step(1, input: 100, cached: 0, output: 10, at: "2026-12-07T16:54:29Z"))
        var ledger = try makeLedger(directory)
        await ledger.ingest.start()
        await ledger.ingest.stop()
        try directory.write(metadata, metadata(title: "", cwd: "/Users/dev/Project/demo"))
        ledger = try makeLedger(directory)
        await ledger.ingest.start()
        let summary = try await ledger.reader.session(key)
        XCTAssertEqual(summary?.project?.root, "/Users/dev/Project/demo")
        XCTAssertEqual(summary?.totals.calls, 1)
    }

    func testTranscriptPathShapes() throws {
        let directory = try TempDirectory()
        let ingester = AntigravityTranscriptIngester(home: directory.path("gemini"))
        let brain = ingester.brainDirectory
        let main = brain + "/\(id)/.system_generated/logs/transcript.jsonl"
        XCTAssertTrue(ingester.isTranscript(main))
        XCTAssertFalse(ingester.isTranscript(brain + "/\(id)/.system_generated/logs/transcript_full.jsonl"))
        XCTAssertEqual(ingester.ledgerPath(for: brain + "/\(id)/.system_generated/logs/transcript_full.jsonl"), main)
        XCTAssertEqual(ingester.ledgerPath(for: main), main)
        XCTAssertNil(ingester.ledgerPath(for: "/elsewhere/brain/\(id)/.system_generated/logs/transcript_full.jsonl"))
        XCTAssertFalse(ingester.isTranscript(brain + "/\(id)/.system_generated/logs/chunks/transcript/00000000.jsonl"))
        XCTAssertFalse(ingester.isTranscript(directory.path("gemini/antigravity-ide/brain/\(id)/.system_generated/logs/transcript.jsonl")))
    }

    func testConversationReaderPrefersTheFullTranscript() async throws {
        let directory = try TempDirectory()
        let line = #"{"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": "2026-12-07T16:54:28Z", "content": "<USER_REQUEST>\n%@\n</USER_REQUEST>"}"#
        try directory.write(transcript, String(format: line, "cut") + "\n")
        try directory.write(logs + "/transcript_full.jsonl", String(format: line, "whole") + "\n")
        let configuration = LedgerConfiguration(databasePath: directory.path("hoply.sqlite"),
                                                claudeConfigDirectory: directory.path("claude"),
                                                copilotHome: directory.path("copilot"), codexHome: directory.path("codex"),
                                                geminiHome: directory.path("gemini"))
        let reader = ConversationReader(configuration: configuration)
        XCTAssertTrue(reader.agents.contains(.antigravityCLI))
        let result = await reader.transcript(for: "antigravity-cli:" + id, device: "mac-1", answerID: nil)
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.messages.map(\.text), ["whole"])
        XCTAssertEqual(result.agent, "antigravity-cli")
        let missing = await reader.transcript(for: "antigravity-cli:../\(id)", device: "mac-1", answerID: nil)
        XCTAssertEqual(missing.problem, .unknownSession)
        let closed = ConversationReader(configuration: LedgerConfiguration(
            databasePath: directory.path("hoply.sqlite"), claudeConfigDirectory: directory.path("claude"),
            copilotHome: directory.path("copilot"), folders: [.claude], geminiHome: directory.path("gemini")))
        XCTAssertFalse(closed.agents.contains(.antigravityCLI), "an unreadable folder offers no conversations")
    }
}

final class AntigravityUsageReaderTests: XCTestCase {
    static let usage = #"{"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9191591739654541,"reset_time":"2026-12-14T09:07:33Z"}]}]}}}"#
    private func script(_ directory: TempDirectory, _ body: String) throws -> String {
        let path = try directory.write("bin/agy", "#!/bin/sh\n" + body + "\n")
        XCTAssertEqual(chmod(path, 0o755), 0)
        return path
    }

    func testReadsTheBucketsAgyPrints() async throws {
        let directory = try TempDirectory()
        let output = try directory.write("usage.json", AntigravityUsageReaderTests.usage)
        let agy = try script(directory, #"[ "$1 $2" = "usage --json" ] || exit 3; cat "\#(output)""#)
        let time = Date(timeIntervalSince1970: 1_796_662_000)
        let samples = await AntigravityUsageReader(executable: agy).read(at: time)
        XCTAssertEqual(samples?.map(\.kind.rawValue), ["antigravity_gemini_10080m"])
        XCTAssertEqual(samples?.first?.ts, time)
    }

    func testFailuresAndHangsGiveNothing() async throws {
        let directory = try TempDirectory()
        let failing = await AntigravityUsageReader(executable: try script(directory, "echo '{}'; exit 1")).read()
        XCTAssertNil(failing)
        let start = ContinuousClock.now
        let hanging = AntigravityUsageReader(executable: try script(directory, "sleep 30"), timeout: .milliseconds(300))
        let hung = await hanging.read()
        XCTAssertNil(hung)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10), "the timeout stops it")
        let missing = await AntigravityUsageReader(executable: directory.path("nowhere/agy")).read()
        XCTAssertNil(missing)
        XCTAssertNil(AntigravityUsageReader(home: directory.path("home"), edition: .appStore),
                     "the store edition never runs agy")
    }

    func testRecentActivityReadsTheLimitsOnceIntoTheLedger() async throws {
        let directory = try TempDirectory()
        let output = try directory.write("usage.json", AntigravityUsageReaderTests.usage)
        let calls = directory.path("calls")
        let agy = try script(directory, #"echo x >> "\#(calls)"; cat "\#(output)""#)
        let id = "0f6b2c1e-7a3d-4c55-9e21-5b8d3f0a9c47"
        let now = ISO8601DateFormatter().string(from: Date())
        try directory.write("gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript.jsonl",
                            #"{"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "\#(now)", "model": "gemini-4-hydrogen-xhigh", "input_tokens": 10, "cache_read_tokens": 0, "output_tokens": 1}"#
                            + "\n")
        let store = try Store(path: directory.path("hoply.sqlite"))
        let coordinator = IngestCoordinator(store: store, claude: nil,
                                            antigravity: AntigravityTranscriptIngester(home: directory.path("gemini")),
                                            antigravityUsage: AntigravityUsageReader(executable: agy), watch: false)
        let update = Task { () -> IngestUpdate? in
            for await update in coordinator.updates where !update.limits.isEmpty { return update }
            return nil
        }
        await coordinator.start()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            update.cancel()
        }
        let limits = await update.value?.limits
        timeout.cancel()
        XCTAssertEqual(limits?.map(\.kind.rawValue), ["antigravity_gemini_10080m"])
        await coordinator.rescan()
        await coordinator.stop()
        let reader = try StoreReader(path: directory.path("hoply.sqlite"))
        let stored = try await reader.latestLimitSamples()
        XCTAssertEqual(stored.keys.map(\.rawValue), ["antigravity_gemini_10080m"])
        XCTAssertEqual(try String(contentsOfFile: calls, encoding: .utf8), "x\n", "once per interval")
    }
}

final class ProcessLivenessTests: XCTestCase {
    func testAQuitProcessOrAReusedPidIsNotRunning() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let pid = process.processIdentifier
        XCTAssertTrue(ProcessDirectory.isRunning(pid, seen: Date()))
        XCTAssertFalse(ProcessDirectory.isRunning(pid, seen: Date(timeIntervalSinceNow: -3600)),
                       "a pid seen before this process started belongs to one that quit")
        process.terminate()
        process.waitUntilExit()
        XCTAssertFalse(ProcessDirectory.isRunning(pid, seen: Date()))
        XCTAssertTrue(ProcessDirectory.isRunning(getpid(), seen: Date()))
        XCTAssertFalse(ProcessDirectory.isRunning(1, seen: Date()), "never launchd")
    }
}
