import AgentKit
@testable import AgentSystem
import Foundation
import os
import Testing

private struct PathBookmarks: FolderBookmarks {
    func create(for url: URL, readOnly: Bool) throws -> Data { Data(((readOnly ? "ro:" : "rw:") + url.path).utf8) }

    func resolve(_ data: Data) throws -> (url: URL, isStale: Bool) {
        (URL(fileURLWithPath: String(String(decoding: data, as: UTF8.self).dropFirst(3))), false)
    }

    func startAccessing(_ url: URL) -> Bool { true }
    func stopAccessing(_ url: URL) {}
}

private func grants(_ edition: Edition, saved: Data? = nil) -> FolderGrants {
    let box = OSAllocatedUnfairLock<Data?>(initialState: saved)
    return FolderGrants(edition: edition, bookmarks: PathBookmarks(), load: { box.withLock { $0 } },
                        store: { data in box.withLock { $0 = data } })
}

private func savedGrant(_ folder: AgentFolder, _ path: String, readOnly: Bool) throws -> Data {
    let saved = FolderGrants.Saved(bookmark: Data(((readOnly ? "ro:" : "rw:") + path).utf8), path: path,
                                   readOnly: readOnly)
    return try JSONEncoder().encode([folder.rawValue: saved])
}

@Suite("Storage grants")
struct StorageGrantsTests {
    private func map(_ temp: TempDirectory) throws -> StorageMap {
        for name in ["home/.claude/projects", "home/.copilot/logs", "home/.codex/sessions", "tmp"] {
            try temp.mkdir(name)
        }
        return StorageMap(claudeConfig: FolderGrants.canonical(temp.path("home/.claude")),
                          claudeScratch: FolderGrants.canonical(temp.path("tmp")),
                          copilotHome: FolderGrants.canonical(temp.path("home/.copilot")),
                          codexHome: FolderGrants.canonical(temp.path("home/.codex")))
    }

    @Test func theDirectEditionHasFullAccessEverywhere() throws {
        let map = try map(TempDirectory())
        let access = StorageGrants.access(for: map, folders: grants(.direct), scratch: grants(.direct))
        #expect(access.count == map.areas.count)
        #expect(access.values.allSatisfy { $0 == .full })
    }

    @Test func theStoreEditionNeedsItsOwnGrantForClaudesTmpFolder() throws {
        let temp = try TempDirectory()
        let map = try map(temp)
        let folders = grants(.appStore)
        let scratch = grants(.appStore)
        var access = StorageGrants.access(for: map, folders: folders, scratch: scratch)
        #expect(access[.claudeProjects] == .needsGrant)
        #expect(access[.claudeJobs] == .notFound)
        #expect(access[.claudeScratchpads] == .needsGrant)

        try folders.grant(URL(fileURLWithPath: FolderGrants.canonical(temp.path("home"))), for: .claude)
        access = StorageGrants.access(for: map, folders: folders, scratch: scratch)
        #expect(access[.claudeProjects] == .full)
        #expect(access[.codexSessions] == .full, "a home grant covers every agent folder")
        #expect(access[.claudeScratchpads] == .needsGrant, "but never /private/tmp")
        #expect(folders.grants.count == 1)

        #expect(throws: StorageGrantError.self) {
            try StorageGrants.grantClaudeScratch(URL(fileURLWithPath: temp.path("home")), map: map, scratch: scratch)
        }
        #expect(scratch.grants.isEmpty, "a pick outside the asked folder is refused, never granted")
        let grant = try StorageGrants.grantClaudeScratch(URL(fileURLWithPath: map.claudeScratch), map: map,
                                                        scratch: scratch)
        #expect(grant == FolderGrant(folder: .claude, path: map.claudeScratch, readOnly: false))
        access = StorageGrants.access(for: map, folders: folders, scratch: scratch)
        #expect(access[.claudeScratchpads] == .full)
        #expect(folders.grants.count == 1, "the agent folders' grants stay as they were")
    }

    @Test func aReadOnlyGrantShowsButNeverTrashes() throws {
        let temp = try TempDirectory()
        let map = try map(temp)
        let scratch = grants(.appStore, saved: try savedGrant(.claude, map.claudeScratch, readOnly: true))
        let access = StorageGrants.access(for: map, folders: grants(.appStore), scratch: scratch)
        #expect(access[.claudeScratchpads] == .readOnly(map.claudeScratch))
        #expect(access[.claudeScratchpads]?.canRead == true)
        #expect(access[.claudeScratchpads]?.canTrash == false)
    }
}

@Suite("Storage and the ledger")
struct StorageLedgerTests {
    private let claudeID = "22222222-2222-4222-8222-222222222222"
    private let codexThread = "019c0000-0000-7000-8000-00000000000b"
    private let copilotID = "33333333-3333-4333-8333-333333333333"

    private var transcript: String { ".claude/projects/-Users-x-demo/\(claudeID).jsonl" }
    private var rollout: String { ".codex/sessions/2026/11/10/rollout-2026-11-10T10-00-00-\(codexThread).jsonl" }
    private var events: String { ".copilot/session-state/\(copilotID)/events.jsonl" }

    private func configuration(_ temp: TempDirectory) -> LedgerConfiguration {
        LedgerConfiguration(databasePath: temp.path("hoply.sqlite"), claudeConfigDirectory: temp.path(".claude"),
                            copilotHome: temp.path(".copilot"), pricingOverridesURL: nil, watchForChanges: false,
                            codexHome: temp.path(".codex"))
    }

    private func seed(_ temp: TempDirectory) throws {
        try temp.write(transcript, [
            #"{"type":"ai-title","aiTitle":"Demo","sessionId":"\#(claudeID)"}"#,
            #"{"type":"user","message":{"role":"user","content":"x"},"uuid":"u1","timestamp":"2026-11-09T10:00:00.000Z","origin":{"kind":"human"},"cwd":"/Users/x/demo","sessionId":"\#(claudeID)"}"#,
            #"{"message":{"model":"claude-opus-5-5","id":"m1","type":"message","role":"assistant","content":[],"usage":{"input_tokens":2,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":10}},"requestId":"r1","type":"assistant","timestamp":"2026-11-09T10:00:05.000Z","cwd":"/Users/x/demo","sessionId":"\#(claudeID)"}"#,
        ].joined(separator: "\n") + "\n")
        func codex(_ time: String, _ type: String, _ payload: String) -> String {
            #"{"timestamp":"\#(time)","type":"\#(type)","payload":\#(payload)}"#
        }
        try temp.write(rollout, [
            codex("2026-11-10T10:00:00.000Z", "session_meta",
                  #"{"id":"\#(codexThread)","timestamp":"2026-11-10T10:00:00.000Z","cwd":"/Users/x/demo","originator":"codex_cli_rs","cli_version":"0.144.6","source":"cli","model_provider":"openai"}"#),
            codex("2026-11-10T10:00:01.000Z", "turn_context", #"{"cwd":"/Users/x/demo","model":"gpt-6.1-sol"}"#),
            codex("2026-11-10T10:00:05.000Z", "event_msg",
                  #"{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":5,"reasoning_output_tokens":0,"total_tokens":105}},"rate_limits":null}"#),
        ].joined(separator: "\n") + "\n")
        func copilot(_ type: String, _ data: String) -> String {
            #"{"type":"\#(type)","data":\#(data),"id":"\#(UUID().uuidString.lowercased())","timestamp":"2026-11-11T19:00:05.000Z","parentId":null}"#
        }
        try temp.write(events, [
            copilot("session.start", #"{"sessionId":"\#(copilotID)","selectedModel":"claude-opus-5","context":{"cwd":"/Users/x/demo"}}"#),
            copilot("session.usage_record", #"{"usage":{"model":"claude-opus-5","inputTokens":10,"outputTokens":5,"cacheReadTokens":0,"cacheWriteTokens":0,"reasoningTokens":0,"cost":1,"apiCallId":"c1","copilotUsage":{"tokenDetails":[],"totalNanoAiu":100}}}"#),
        ].joined(separator: "\n") + "\n")
    }

    private func moveAway(_ temp: TempDirectory, _ relative: String) throws {
        try temp.mkdir("Trash")
        try FileManager.default.moveItem(atPath: temp.path(relative),
                                        toPath: temp.path("Trash/" + UUID().uuidString))
    }

    @Test func ingestKeepsEveryRowAfterTheFilesGoToTheTrash() async throws {
        let temp = try TempDirectory()
        try seed(temp)
        let keys = [SessionKey(source: .claudeCode, id: claudeID), SessionKey(source: .codexCLI, id: codexThread),
                    SessionKey(source: .copilotCLI, id: copilotID)]
        let ledger = try Ledger(configuration: configuration(temp))
        await ledger.ingest.start()
        let before = try await ledger.reader.sessionTotals(for: keys)
        #expect(before.count == 3)

        try moveAway(temp, transcript)
        try moveAway(temp, rollout)
        try moveAway(temp, ".copilot/session-state/\(copilotID)")
        await ledger.ingest.tailTranscript(atPath: temp.path(transcript))
        await ledger.ingest.tailTranscript(atPath: temp.path(rollout))
        await ledger.ingest.rescan()
        await ledger.pollCopilot(sessions: [copilotID])
        #expect(try await ledger.reader.sessionTotals(for: keys) == before)
        #expect(await ledger.ingest.progress.lastError == nil)

        let reopened = try Ledger(configuration: configuration(temp))
        await reopened.ingest.start()
        await reopened.ingest.reindex()
        #expect(try await reopened.reader.sessionTotals(for: keys) == before, "Reindex only resets cursors")
        #expect(await reopened.ingest.progress.lastError == nil)

        let labels = try await reopened.reader.sessionLabels(for: keys + [SessionKey(source: .claudeCode, id: "nope")])
        #expect(labels.count == 3)
        #expect(labels[keys[0]]?.title == "Demo")
        #expect(labels[keys[0]]?.lastAt != nil)
        #expect(labels[keys[1]]?.cwd == "/Users/x/demo")
    }

    @Test func theConversationReaderSaysTheSessionIsGone() async throws {
        let temp = try TempDirectory()
        try seed(temp)
        let reader = ConversationReader(configuration: configuration(temp))
        for session in ["claude-code:" + claudeID, "codex-cli:" + codexThread, "copilot-cli:" + copilotID] {
            #expect(await reader.transcript(for: session, device: "m", answerID: nil).problem == nil)
        }
        try moveAway(temp, transcript)
        try moveAway(temp, rollout)
        try moveAway(temp, ".copilot/session-state/\(copilotID)")
        for session in ["claude-code:" + claudeID, "codex-cli:" + codexThread, "copilot-cli:" + copilotID] {
            #expect(await reader.transcript(for: session, device: "m", answerID: nil).problem == .unknownSession)
            #expect(await reader.signal(for: session) == nil)
        }
    }
}
