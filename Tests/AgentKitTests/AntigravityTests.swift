@testable import AgentKit
import Foundation
import XCTest

final class AntigravityHookTests: XCTestCase {
    private let id = "0f6b2c1e-7a3d-4c55-9e21-5b8d3f0a9c47"
    private let t0 = Date(timeIntervalSince1970: 1_796_662_000)

    private func events(_ name: String) throws -> [AgentEvent] {
        let payload = try XCTUnwrap(try Fixture.hookPayloads("antigravity_hooks.json")[name], name)
        return HookMapper.events(source: .antigravityCLI, eventName: nil, json: payload, now: t0)
    }

    func testEachCapturedHookMapsToOneEvent() throws {
        let key = SessionKey(source: .antigravityCLI, id: id)
        let start = try events("SessionStart")
        XCTAssertEqual(start.map(\.kind), [.sessionStarted])
        XCTAssertEqual(start.first?.key, key, "keyed by conversationId")
        XCTAssertEqual(start.first?.cwd, "/Users/x/project")
        XCTAssertEqual(start.first?.model, "gemini-4-hydrogen-xhigh", "modelName")
        XCTAssertEqual(start.first?.transcriptPath?.hasSuffix("/transcript_full.jsonl"), true)
        XCTAssertEqual(start.first?.fromHook, true)
        XCTAssertEqual(try events("PreInvocation").map(\.kind), [.promptSubmitted("x")],
                       "the first model call of a turn starts it")
        XCTAssertEqual(try events("PreInvocationLater").map(\.kind), [.activity])
        XCTAssertEqual(try events("PostToolUse").map(\.kind), [.toolFinished("run_command")])
        XCTAssertEqual(try events("Stop").map(\.kind), [.turnFinished(nil)])
        XCTAssertEqual(try events("PostInvocation"), [], "not registered")
        XCTAssertEqual(HookMapper.events(source: .antigravityCLI, eventName: nil, json: ["hookEventName": "Stop"]), [],
                       "no conversation, no session")
    }

    func testTheRouteTakesTheHookAndHoldsNothing() throws {
        let payload = try XCTUnwrap(try Fixture.hookPayloads("antigravity_hooks.json")["Stop"])
        let body = try JSONSerialization.data(withJSONObject: payload)
        let outcome = HubRouter().handle(HTTPRequest(method: "POST", path: "/hooks/antigravity-cli",
                                                     headers: ["content-type": "application/json"], body: body))
        XCTAssertEqual(outcome.response.status, 200)
        XCTAssertEqual(outcome.events.map(\.kind), [.turnFinished(nil)])
        XCTAssertNil(outcome.approval)
        XCTAssertNil(outcome.reply)
        XCTAssertFalse(TurnReply.sources.contains(.antigravityCLI), "Away mode never holds an Antigravity turn")
    }

    func testAFailedTurnRecordsTheError() throws {
        var payload = try XCTUnwrap(try Fixture.hookPayloads("antigravity_hooks.json")["Stop"])
        payload["terminationReason"] = "ERROR"
        payload["error"] = "x"
        let events = HookMapper.events(source: .antigravityCLI, eventName: nil, json: payload, now: t0)
        XCTAssertEqual(events.map(\.kind), [.turnFailed(error: "x", message: nil)])
    }

    func testAFinishedTurnWaitsOnTheUserLikeCodex() throws {
        var board = SessionBoard()
        let key = SessionKey(source: .antigravityCLI, id: id)
        for name in ["SessionStart", "PreInvocation", "PostToolUse", "PreInvocationLater"] {
            for event in try events(name) { board.apply(event) }
        }
        XCTAssertEqual(board.sessions[key]?.state, .working)
        XCTAssertEqual(board.sessions[key]?.title, "x")
        XCTAssertEqual(board.sessions[key]?.lastTool, "run_command")
        let stop = try XCTUnwrap(try events("Stop").first)
        XCTAssertEqual(board.apply(stop)?.to, .yourTurn)
        let session = try XCTUnwrap(board.sessions[key])
        XCTAssertEqual(SessionStatus(session), .yourTurn)
        XCTAssertTrue(SessionStatus(session).needsAction, "in Waiting on you")
        XCTAssertNil(HookMapper.events(source: .antigravityCLI, eventName: nil, json: [
            "hookEventName": "PreToolUse", "conversationId": id,
        ]).first, "PreToolUse only gets the hub's answer, never a state change")

        var payload = try XCTUnwrap(try Fixture.hookPayloads("antigravity_hooks.json")["Stop"])
        payload["terminationReason"] = "ERROR"
        payload["error"] = "quota"
        for event in HookMapper.events(source: .antigravityCLI, eventName: nil, json: payload, now: t0) {
            board.apply(event)
        }
        XCTAssertEqual(board.sessions[key]?.state, .yourTurn)
        XCTAssertEqual(board.sessions[key]?.failure, "quota", "a failed turn is handled like Codex's")
    }

    func testTheSessionEndsWhenItsProcessQuitsAndAResumeOpensItAgain() throws {
        let key = SessionKey(source: .antigravityCLI, id: id)
        func hook(_ name: String, pid: Int32, at seconds: TimeInterval) throws -> [AgentEvent] {
            let payload = try XCTUnwrap(try Fixture.hookPayloads("antigravity_hooks.json")[name])
            let outcome = HubRouter().handle(HTTPRequest(method: "POST", path: "/hooks/antigravity-cli",
                                                         headers: ["x-hoply-pid": String(pid)],
                                                         body: try JSONSerialization.data(withJSONObject: payload)),
                                             now: t0.addingTimeInterval(seconds))
            return outcome.events
        }
        var board = SessionBoard()
        for name in ["PreInvocation", "Stop"] {
            for event in try hook(name, pid: 4242, at: 0) { board.apply(event) }
        }
        XCTAssertEqual(board.sessions[key]?.processID, 4242)
        XCTAssertEqual(board.sessions[key]?.processSeenAt, t0)
        var asked: [(Int32, Date)] = []
        var sweep = board.sweep(now: t0.addingTimeInterval(5)) { pid, seen in
            asked.append((pid, seen))
            return true
        }
        XCTAssertEqual(sweep.changes, [])
        XCTAssertEqual(asked.map(\.0), [4242])
        XCTAssertEqual(asked.map(\.1), [t0])
        XCTAssertEqual(board.sessions[key]?.state, .yourTurn)

        sweep = board.sweep(now: t0.addingTimeInterval(10)) { _, _ in false }
        XCTAssertEqual(sweep.changes.map(\.to), [.ended])
        XCTAssertEqual(sweep.changes.first?.from, .yourTurn)
        XCTAssertEqual(board.sessions[key]?.state, .ended, "so the iPhone can resume it at once")
        XCTAssertEqual(board.sweep(now: t0.addingTimeInterval(15)) { _, _ in false }.changes, [], "ended once")

        for event in try hook("PreInvocation", pid: 5151, at: 20) { board.apply(event) }
        XCTAssertEqual(board.sessions[key]?.state, .working, "`agy --conversation` resumes with no SessionStart")
        XCTAssertEqual(board.sessions[key]?.processID, 5151)
        XCTAssertEqual(board.sessions[key]?.startedAt, t0.addingTimeInterval(20))

        var codex = SessionBoard()
        let codexKey = SessionKey(source: .codexCLI, id: "c1")
        codex.apply(AgentEvent(key: codexKey, kind: .turnFinished(nil), time: t0, fromHook: true, processID: 77))
        XCTAssertEqual(codex.sweep(now: t0.addingTimeInterval(5)) { _, _ in false }.changes, [],
                       "only agents without a session-end hook end with their process")
        let plain = HubRouter().handle(HTTPRequest(method: "POST", path: "/hooks/codex-cli",
                                                   headers: ["x-hoply-pid": "77"],
                                                   body: Data(#"{"hook_event_name":"Stop","session_id":"c1"}"#.utf8)))
        XCTAssertNil(plain.events.first?.processID, "Codex's pid stays unread")
        XCTAssertFalse(AgentSource.codexCLI.info.endsWhenProcessQuits)
        XCTAssertTrue(AgentSource.antigravityCLI.info.endsWhenProcessQuits)
    }

    func testDescriptor() {
        let info = AgentSource.antigravityCLI.info
        XCTAssertEqual(info.displayName, "Antigravity CLI")
        XCTAssertEqual(info.symbol, "sparkle")
        XCTAssertEqual(info.tint, .init(red: 0.26, green: 0.52, blue: 0.96))
        XCTAssertEqual(UsageAuthority.ledger(for: .antigravityCLI), .antigravityTranscripts)
        XCTAssertFalse(UsageAuthority.persistsTelemetry(from: .antigravityCLI))
        XCTAssertEqual(info.resumeArguments(sessionID: id), ["agy", "--conversation=\(id)"])
        XCTAssertEqual(info.startArguments(prompt: "-x"), ["agy", "--prompt-interactive=-x"],
                       "Go's flag package reads `--name=value` as one value, so a leading dash stays in the prompt")
        XCTAssertEqual(info.continueArguments(sessionID: id, prompt: "-x"),
                       ["agy", "--conversation=\(id)", "--prompt-interactive=-x"])
        XCTAssertEqual(ConnectableAgent(source: .antigravityCLI), .antigravityCLI)
        XCTAssertEqual(ConnectableAgent.antigravityCLI.folder, .gemini)
        XCTAssertEqual(AgentFolder.gemini.defaultName, ".gemini")
    }
}

final class AntigravityHooksFileTests: XCTestCase {
    private let hooks = AntigravityHooks(port: 4318)

    private func object(_ json: String) throws -> [String: Any] {
        try SettingsJSON.parse(Data(json.utf8))
    }

    func testCommandIsObserveOnlyAndAlwaysPrintsJSON() {
        let command = hooks.hookCommand
        XCTAssertTrue(command.contains("curl -s -m 2 -o /dev/null"), command)
        XCTAssertTrue(command.contains("http://127.0.0.1:4318/hooks/antigravity-cli || true; echo '{}'"), command)
        XCTAssertTrue(command.contains("X-Hoply-Pid: $PPID"))
        XCTAssertTrue(command.hasSuffix(ClaudeCodeHooks.marker))
        XCTAssertFalse(command.contains("X-Hoply-Approve") || command.contains("X-Hoply-Reply"))
        XCTAssertEqual(AntigravityHooks.events, ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"])
        XCTAssertEqual(hooks.preToolCommand,
                       #"out=$(curl -sf -m 2 -H 'Expect:' -H 'Content-Type: application/json' -H "X-Hoply-Pid: $PPID" --data-binary @- http://127.0.0.1:4318/hooks/antigravity-cli || true); [ -n "$out" ] || out='{}'; printf '%s\n' "$out" # hoply"#)
        let hook = hooks.namedHook
        XCTAssertTrue(SettingsJSON.same(hook["PostToolUse"] as Any,
                                        [["matcher": "*", "hooks": [hooks.handler]]]), "tool events are grouped")
        XCTAssertTrue(SettingsJSON.same(hook["PreToolUse"] as Any, [["matcher": "*", "hooks": [[
            "type": "command", "command": hooks.preToolCommand, "timeout": 5]]]]), "prints the hub's answer")
        XCTAssertTrue(SettingsJSON.same(hook["Stop"] as Any, [hooks.handler]), "the others are flat")
        XCTAssertEqual(hooks.handler["timeout"] as? Int, 5, "seconds; agy waits for every hook")
    }

    func testConnectKeepsEveryOtherNamedHook() throws {
        let file = try object("""
            {"lint": {"PostToolUse": [{"matcher": "run_command", "hooks": [{"command": "./lint.sh"}]}]},
             "gate": {"enabled": false, "PreToolUse": [{"matcher": "*", "hooks": [{"command": "./gate.sh"}]}]}}
            """)
        XCTAssertEqual(hooks.status(of: file), .notConnected)
        let connected = try XCTUnwrap(hooks.connect(file))
        XCTAssertEqual(hooks.status(of: connected), .connected)
        XCTAssertTrue(SettingsJSON.same(connected["lint"] as Any, file["lint"] as Any))
        XCTAssertTrue(SettingsJSON.same(connected["gate"] as Any, file["gate"] as Any))
        XCTAssertNil(hooks.connect(connected), "no change, no write")
        XCTAssertEqual(AntigravityHooks(port: 4319).status(of: connected), .outdated, "a changed port")
        var disabled = connected
        var ours = try XCTUnwrap(disabled["hoply"] as? [String: Any])
        ours["enabled"] = false
        disabled["hoply"] = ours
        XCTAssertEqual(hooks.status(of: disabled), .outdated)
        let removed = try XCTUnwrap(hooks.disconnect(connected))
        XCTAssertTrue(SettingsJSON.same(removed, file))
        XCTAssertNil(hooks.disconnect(file))
        XCTAssertEqual(hooks.status(of: [:]), .notConnected)
    }
}

final class AntigravityTranscriptTests: XCTestCase {
    private let id = "0f6b2c1e-7a3d-4c55-9e21-5b8d3f0a9c47"
    private var path: String { "/Users/x/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript.jsonl" }

    private func lines(_ fixture: String) throws -> [Data] {
        try Fixture.text(fixture).split(separator: "\n").map { Data($0.utf8) }
    }

    func testOneRowPerModelCallKeyedByStep() throws {
        let batch = AntigravityTranscriptParser.batch(lines: try lines("antigravity_transcript.jsonl"),
                                                      conversationID: id, transcriptPath: path,
                                                      startsAtFileStart: true,
                                                      conversation: AntigravityConversationInfo(title: "Count files",
                                                                                                cwd: "/Users/x/project"))
        XCTAssertEqual(batch.usage.map(\.dedupeKey), ["ag:\(id):1", "ag:\(id):3", "ag:\(id):6"])
        XCTAssertEqual(batch.usage.map(\.tokens), [
            TokenCounts(input: 10_688, output: 208),
            TokenCounts(input: 2_293, output: 617, cacheRead: 8_639),
            TokenCounts(input: 11_759, output: 37),
        ], "input_tokens is the uncached part; output includes thinking")
        XCTAssertEqual(Set(batch.usage.map(\.model)), ["gemini-4-hydrogen-xhigh"])
        XCTAssertEqual(Set(batch.usage.map(\.source)), [.antigravityCLI])
        XCTAssertEqual(Set(batch.usage.compactMap(\.cwd)), ["/Users/x/project"])
        XCTAssertEqual(batch.usage.first?.timestamp, Timestamps.parse("2026-12-07T16:54:29Z"))
        let session = try XCTUnwrap(batch.sessions.first)
        XCTAssertEqual(session.key, SessionKey(source: .antigravityCLI, id: id))
        XCTAssertEqual(session.prompts, 2, "USER_INPUT lines")
        XCTAssertTrue(session.resetsTurns)
        XCTAssertEqual(session.title, "Count files")
        XCTAssertEqual(session.titleRank, AntigravityTranscriptParser.titleRank)
        XCTAssertEqual(session.cwd, "/Users/x/project")
        XCTAssertTrue(session.placeIsAuthoritative)
        XCTAssertEqual(session.transcriptPath, path)
        XCTAssertEqual(session.firstAt, Timestamps.parse("2026-12-07T16:54:28Z"))
        XCTAssertEqual(session.lastAt, Timestamps.parse("2026-12-07T16:58:30Z"))

        let bare = AntigravityTranscriptParser.batch(lines: try lines("antigravity_transcript.jsonl"),
                                                     conversationID: id, transcriptPath: path, startsAtFileStart: false)
        XCTAssertNil(bare.sessions.first?.cwd)
        XCTAssertNil(bare.sessions.first?.title)
        XCTAssertFalse(bare.sessions.first?.placeIsAuthoritative ?? true)
        XCTAssertFalse(bare.sessions.first?.resetsTurns ?? true)
    }

    func testConversationIDFromPath() {
        XCTAssertEqual(AntigravityTranscriptParser.conversationID(fromPath: path), id)
        XCTAssertEqual(AntigravityTranscriptParser.conversationID(
            fromPath: path.replacingOccurrences(of: "transcript.jsonl", with: "transcript_full.jsonl")), id)
        XCTAssertNil(AntigravityTranscriptParser.conversationID(fromPath: "/Users/x/brain/\(id)/transcript.jsonl"))
        XCTAssertNil(AntigravityTranscriptParser.conversationID(
            fromPath: "/Users/x/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs/chunks/transcript/00000000.jsonl"))
        XCTAssertNil(AntigravityTranscriptParser.conversationID(
            fromPath: "/Users/x/.gemini/antigravity-cli/brain/../.system_generated/logs/transcript.jsonl"))
    }

    func testConversationIndexGivesTitlesAndFolders() throws {
        let index = try XCTUnwrap(AntigravityConversationIndex.parse(try Fixture.data("antigravity_conversation_metadata.json")))
        XCTAssertEqual(index[id], AntigravityConversationInfo(title: nil, cwd: "/Users/x/project"), "no title yet")
        XCTAssertEqual(index["6d2a9e40-1b7c-4f3e-8a55-2c9f0e7b1d36"], AntigravityConversationInfo(title: "x", cwd: "/Users/x"))
        XCTAssertNil(AntigravityConversationIndex.parse(Data("not json".utf8)))
        XCTAssertEqual(AntigravityConversationIndex.latestByFolder(Data(#"{"/Users/x/a": "1", "b": "2"}"#.utf8)),
                       ["1": "/Users/x/a"])
        XCTAssertEqual(AntigravityConversationIndex.path(fromURI: "file:///Users/x/My%20Project"), "/Users/x/My Project")
    }

    func testConversationKeepsPromptsRepliesAndOneLinePerTool() throws {
        let messages = try XCTUnwrap(ConversationParser.messages(.antigravityCLI,
                                                                 lines: try lines("synthetic_antigravity_conversation.jsonl"),
                                                                 cwd: "/Users/x/project"))
        XCTAssertEqual(messages.map { "\($0.role): \($0.text)" }, [
            "user: Count the files",
            "tool: Bash ls -la",
            "tool: Read src/main.swift",
            "assistant: There are 3 files.",
            "user: Search the web",
            "tool: WebSearch swift testing",
            "tool: Write notes.md",
        ], "no metadata blocks, thinking, tool output, system or error steps")
        XCTAssertEqual(messages.first?.at, Timestamps.parse("2026-12-07T16:54:28Z"))
    }

    func testPrices() throws {
        let table = PricingTable.bundled()
        for model in ["gemini-4-hydrogen-low", "gemini-4-hydrogen-xhigh", "gemini-4-hydrogen"] {
            XCTAssertEqual(table.match(model)?.id, "gemini-4-hydrogen", model)
        }
        let price = try XCTUnwrap(table.match("gemini-4-hydrogen-high")?.price)
        XCTAssertEqual(price.input, 1.5)
        XCTAssertEqual(price.output, 7.5)
        XCTAssertEqual(price.cacheRead, 0.075)
        XCTAssertNil(table.match("gemini-4-helium-high"), "an unknown model stays unpriced, never $0")
    }
}

final class AntigravityLimitsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_796_662_000)

    func testUsageOutputGivesTheWeeklyBucket() throws {
        let samples = try XCTUnwrap(AntigravityUsage.samples(from: try Fixture.data("antigravity_usage.json"), at: t0))
        XCTAssertEqual(samples.count, 1)
        let sample = try XCTUnwrap(samples.first)
        XCTAssertEqual(sample.kind.rawValue, "antigravity_gemini_10080m")
        XCTAssertEqual(sample.kind.provider, .antigravity)
        XCTAssertEqual(sample.kind.windowMinutes, 10_080)
        XCTAssertEqual(sample.kind.scope, "gemini")
        XCTAssertEqual(sample.kind.displayName, "Weekly Gemini")
        XCTAssertEqual(sample.kind.limitGroup, "antigravity:gemini")
        XCTAssertEqual(sample.utilization, (1 - 0.9191591739654541) * 100, accuracy: 1e-9)
        XCTAssertEqual(sample.resetsAt, Timestamps.parse("2026-12-14T09:07:33Z"))
        XCTAssertEqual(sample.ts, t0)
        XCTAssertNil(AntigravityUsage.samples(from: Data("AGY_ERROR: {}".utf8), at: t0))
    }

    func testKindsPerBucketAndWindow() throws {
        XCTAssertEqual(LimitKind.antigravity(bucketID: "gemini-weekly", window: "weekly")?.rawValue,
                       "antigravity_gemini_10080m")
        XCTAssertEqual(LimitKind.antigravity(bucketID: "claude-daily", window: "Daily")?.rawValue,
                       "antigravity_claude_1440m")
        XCTAssertEqual(LimitKind.antigravity(bucketID: "weekly", window: "weekly")?.rawValue, "antigravity_10080m")
        XCTAssertNil(LimitKind.antigravity(bucketID: "x", window: "fortnightly"), "an unknown window is skipped")
        let kind = try XCTUnwrap(LimitKind(rawValue: "antigravity_gemini_10080m"))
        XCTAssertEqual(kind.provider, .antigravity)
        XCTAssertNil(LimitKind(rawValue: "antigravity_gemini"))
        XCTAssertEqual(try JSONDecoder().decode(LimitKind.self, from: try JSONEncoder().encode(kind)), kind)
        XCTAssertLessThan(try XCTUnwrap(LimitKind.codex(windowMinutes: 300)), kind, "providers in order")
        XCTAssertEqual(LimitProvider(source: .antigravityCLI), .antigravity)
        XCTAssertEqual(LimitProvider.antigravity.source, .antigravityCLI)
        XCTAssertEqual(LimitProvider.antigravity.displayName, "Antigravity")
    }

    func testBurnRateCountsClockTimeLikeCodex() throws {
        let kind = try XCTUnwrap(LimitKind.antigravity(bucketID: "gemini-weekly", window: "weekly"))
        let reset = t0.addingTimeInterval(5 * 86_400)
        let samples = [LimitSample(kind: kind, ts: t0.addingTimeInterval(-7_200), utilization: 10, resetsAt: reset),
                       LimitSample(kind: kind, ts: t0, utilization: 12, resetsAt: reset)]
        let projection = try XCTUnwrap(LimitsProjection(samples: samples, now: t0.addingTimeInterval(3_600 * 22)))
        let rate = try XCTUnwrap(projection.burnRatePerHour)
        XCTAssertGreaterThan(rate, 0)
        XCTAssertLessThan(rate, 1, "growth over the day, not the 1 %/h slope between the two readings")
    }
}

final class AntigravityStorageTests: XCTestCase {
    private let id = "0f6b2c1e-7a3d-4c55-9e21-5b8d3f0a9c47"
    private let map = StorageMap(claudeConfig: "/Users/x/.claude", claudeScratch: "/private/tmp/claude-501",
                                 copilotHome: "/Users/x/.copilot", codexHome: "/Users/x/.codex",
                                 geminiHome: "/Users/x/.gemini")

    func testConversationsAndLogsOnly() throws {
        XCTAssertEqual(map.areas(of: .antigravityCLI).map(\.root),
                       ["/Users/x/.gemini/antigravity-cli/brain", "/Users/x/.gemini/antigravity-cli/log"])
        XCTAssertEqual(map.areas(of: .antigravityCLI).map(\.folder), [.gemini, .gemini])
        XCTAssertEqual(map.sessionKey(for: "/Users/x/.gemini/antigravity-cli/brain/\(id)"),
                       SessionKey(source: .antigravityCLI, id: id))
        XCTAssertEqual(map.level(of: "/Users/x/.gemini/antigravity-cli/brain/\(id)"), .session)
        XCTAssertNil(map.locate("/Users/x/.gemini/oauth_creds.json"), "outside every area")
        XCTAssertNil(map.locate("/Users/x/.gemini/antigravity-cli/conversations/\(id).db"))
        XCTAssertNil(map.locate("/Users/x/.gemini/config/hooks.json"))
        XCTAssertEqual(map.protectedName(of: "/Users/x/.gemini/oauth_creds.json"), "oauth_creds.json")
        XCTAssertEqual(map.protectedName(of: "/Users/x/.gemini/settings.json"), "settings.json")
        XCTAssertEqual(map.protectedName(of: "/Users/x/.gemini/antigravity-cli/settings.json"), "settings.json")
        XCTAssertNil(map.protectedName(of: "/Users/x/.codex/cache/x"), "Codex's cache stays deletable")
        XCTAssertTrue(StorageMap.agents.contains(.antigravityCLI))
    }
}
