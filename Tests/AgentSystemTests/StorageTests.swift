import AgentKit
@testable import AgentSystem
import Foundation
import os
import Testing

private let session = "22222222-2222-4222-8222-222222222222"
private let other = "33333333-3333-4333-8333-333333333333"
private let thread = "019c0000-0000-7000-8000-000000000001"
private let full = Dictionary(uniqueKeysWithValues: StorageArea.ID.allCases.map { ($0, StorageAccess.full) })

private final class FolderTrash: TrashBin, @unchecked Sendable {
    let folder: String
    let failing: Set<String>
    let moved = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(_ temp: TempDirectory, failing: Set<String> = []) throws {
        try temp.mkdir("Trash")
        folder = temp.path("Trash")
        self.failing = failing
    }

    func moveToTrash(_ path: String) throws {
        if failing.contains(path) { throw CocoaError(.fileWriteNoPermission) }
        let target = folder + "/" + UUID().uuidString + "-" + (path as NSString).lastPathComponent
        try FileManager.default.moveItem(atPath: path, toPath: target)
        moved.withLock { $0.append(path) }
    }
}

private struct Tree {
    let temp: TempDirectory
    let map: StorageMap

    init() throws {
        temp = try TempDirectory()
        for name in ["claude", "copilot", "codex", "tmp"] { try temp.mkdir(name) }
        map = StorageMap(claudeConfig: ClaudeTranscriptIngester.canonical(temp.path("claude")),
                         claudeScratch: ClaudeTranscriptIngester.canonical(temp.path("tmp")),
                         copilotHome: ClaudeTranscriptIngester.canonical(temp.path("copilot")),
                         codexHome: ClaudeTranscriptIngester.canonical(temp.path("codex")))
    }

    func path(_ relative: String) -> String {
        let root = map.claudeConfig.dropLast("/claude".count)
        return root + "/" + relative
    }

    @discardableResult
    func write(_ relative: String, bytes: Int = 10) throws -> String {
        try temp.write(relative, String(repeating: "x", count: bytes))
        return path(relative)
    }

    var scratchSession: String { "tmp/-Users-x-demo/\(session)" }
    var transcript: String { "claude/projects/-Users-x-demo/\(session).jsonl" }
    var rollout: String { "codex/sessions/2026/11/10/rollout-2026-11-10T10-00-00-\(thread).jsonl" }

    func seed() throws {
        try write(scratchSession + "/scratchpad/big.bin", bytes: 200_000)
        try write(scratchSession + "/images/a.png", bytes: 5_000)
        try write("tmp/-Users-x-demo/\(other)/scratchpad/small.txt", bytes: 100)
        try write("tmp/cache-break-state-1.json")
        try write(transcript, bytes: 50_000)
        try write("claude/projects/-Users-x-demo/\(session)/subagents/agent-a1.jsonl", bytes: 20_000)
        try write("claude/projects/-Users-x-demo/\(other).jsonl", bytes: 1_000)
        try write("claude/projects/-Users-x-demo/memory/MEMORY.md")
        try write("claude/settings.json")
        try write("claude/file-history/\(session)/abc@v1")
        try write("copilot/session-state/\(other)/events.jsonl", bytes: 3_000)
        try write("copilot/session-store.db")
        try write(rollout, bytes: 9_000)
        try write("codex/state_5.sqlite")
        try write("codex/packages/standalone/current/bin/codex", bytes: 70_000)
    }

    func exists(_ relative: String) -> Bool {
        LocalStorageFacts().type(of: path(relative)) != .missing
    }
}

@Suite("Storage scanner and trash")
struct StorageTests {
    @Test func overviewSizesEveryReadableAreaAndSkipsTheRest() async throws {
        let tree = try Tree()
        try tree.seed()
        var access = full
        access[.codexCache] = .needsGrant
        let areas = try await StorageScanner(map: tree.map).overview(access: access, running: [])
        let byID = Dictionary(uniqueKeysWithValues: areas.map { ($0.id, $0) })
        #expect(areas.map(\.id) == tree.map.areas.map(\.id))
        let scratch = try #require(byID[.claudeScratchpads]?.entry)
        #expect(scratch.items == 4)
        #expect(scratch.size >= 205_100)
        #expect(scratch.refusal == .root)
        #expect(scratch.level == .area)
        #expect(byID[.claudeProjects]?.entry?.warnsOnTrash == true)
        #expect(byID[.claudeJobs]?.entry == nil, "a missing folder has no row to size")
        #expect(byID[.codexCache]?.entry == nil)
        #expect(byID[.codexCache]?.access == .needsGrant)
        let codex = try #require(byID[.codexSessions]?.entry)
        #expect(codex.items == 1, "the databases are outside every area")
    }

    @Test func childrenComeOneLevelAtATimeLargestFirstWithSessions() async throws {
        let tree = try Tree()
        try tree.seed()
        let scanner = StorageScanner(map: tree.map)
        let area = try #require(try await scanner.overview(access: full, running: [])
            .first { $0.id == .claudeScratchpads }?.entry)
        let projects = try await scanner.children(of: area, access: full, running: [])
        #expect(projects.map(\.name) == ["-Users-x-demo", "cache-break-state-1.json"])
        #expect(projects.map(\.level) == [.project, .item])
        #expect(projects.map(\.mayBelongToRunningSession) == [false, true])
        let sessions = try await scanner.children(of: projects[0], access: full, running: [])
        #expect(sessions.map(\.name) == [session, other])
        #expect(sessions[0].session == SessionKey(source: .claudeCode, id: session))
        #expect(sessions[0].items == 2)
        #expect(sessions[0].modified != nil)
        #expect(sessions.allSatisfy { $0.refusal == nil && $0.level == .session && !$0.mayBelongToRunningSession })

        let running = try await scanner.children(of: projects[0], access: full,
                                                 running: [SessionKey(source: .claudeCode, id: session)])
        #expect(running[0].refusal == .running(SessionKey(source: .claudeCode, id: session)))
        #expect(running[1].refusal == nil)
    }

    @Test func aClaudeTranscriptAndItsFolderAreOneSession() async throws {
        let tree = try Tree()
        try tree.seed()
        let scanner = StorageScanner(map: tree.map)
        let project = try #require(try await scanner.entry(at: [tree.path("claude/projects/-Users-x-demo")],
                                                           access: full, running: []))
        #expect(project.refusal == nil)
        #expect(project.warnsOnTrash)
        let busy = try #require(try await scanner.entry(at: [tree.path("claude/projects/-Users-x-demo")], access: full,
                                                        running: [SessionKey(source: .claudeCode, id: other)]))
        #expect(busy.refusal == .running(SessionKey(source: .claudeCode, id: other)))
        let rows = try await scanner.children(of: project, access: full, running: [])
        #expect(rows.map(\.name) == [session, other, "memory"])
        let merged = rows[0]
        #expect(merged.paths == [tree.path(tree.transcript), tree.path("claude/projects/-Users-x-demo/\(session)")])
        #expect(merged.items == 2)
        #expect(merged.isDirectory)
        #expect(merged.warnsOnTrash)
        #expect(rows[2].refusal == nil)
        let inside = try await scanner.children(of: merged, access: full, running: [])
        #expect(inside.map(\.name) == ["\(session).jsonl", "subagents"])
        #expect(inside.allSatisfy { $0.level == .item })
    }

    @Test func linksAreListedButNeverFollowedOrTrashed() async throws {
        let tree = try Tree()
        try tree.seed()
        let outside = try tree.write("elsewhere/huge.bin", bytes: 500_000)
        try FileManager.default.createSymbolicLink(atPath: tree.path("tmp/-Users-x-linked"),
                                                   withDestinationPath: (outside as NSString).deletingLastPathComponent)
        let scanner = StorageScanner(map: tree.map)
        let area = try #require(try await scanner.overview(access: full, running: [])
            .first { $0.id == .claudeScratchpads }?.entry)
        #expect(area.size < 500_000)
        let link = try #require(try await scanner.children(of: area, access: full, running: [])
            .first { $0.name == "-Users-x-linked" })
        #expect(link.refusal == .symlink)
        #expect(!link.isDirectory)
        #expect(try await scanner.children(of: link, access: full, running: []).isEmpty)

        let trash = try FolderTrash(tree.temp)
        let results = await StorageTrash(map: tree.map, bin: trash)
            .moveToTrash(paths: [link.id, tree.path("tmp/-Users-x-linked/huge.bin")], access: full, running: [])
        #expect(results.map(\.outcome) == [.refused(.symlink), .refused(.symlink)])
        #expect(FileManager.default.fileExists(atPath: outside))
    }

    @Test func codexsProgramIsShownAndSizedButNeverTrashed() async throws {
        let tree = try Tree()
        try tree.seed()
        try FileManager.default.createSymbolicLink(atPath: tree.path("codex/packages/standalone/latest"),
                                                   withDestinationPath: tree.path("codex/packages/standalone/current"))
        let scanner = StorageScanner(map: tree.map)
        let area = try #require(try await scanner.overview(access: full, running: [])
            .first { $0.id == .codexPackages })
        let top = try #require(area.entry)
        #expect(area.area.kind == .program)
        #expect(top.size >= 70_000 && top.items == 2)
        #expect(top.refusal == .agentProgram)
        var level = [top]
        var seen = 0
        while !level.isEmpty {
            var next: [StorageEntry] = []
            for row in level {
                #expect(row.refusal == .agentProgram, "\(row.name)")
                next += try await scanner.children(of: row, access: full, running: [])
            }
            seen += next.count
            level = next
        }
        #expect(seen == 5, "standalone, current, latest, bin, codex, and nothing past the link")
        let paths = ["codex/packages", "codex/packages/standalone", "codex/packages/standalone/latest",
                     "codex/packages/standalone/current/bin/codex"].map(tree.path)
        let results = await StorageTrash(map: tree.map, bin: try FolderTrash(tree.temp))
            .moveToTrash(paths: paths, access: full, running: [])
        #expect(results.map(\.outcome) == Array(repeating: .refused(.agentProgram), count: 4))
        #expect(tree.exists("codex/packages/standalone/current/bin/codex"))
    }

    @Test func looseScratchItemsAreTrashableWithAWarningAndCacheBreakFilesFollowTheirSession() async throws {
        let tree = try Tree()
        try tree.seed()
        try tree.write("tmp/s/914499539287/scratchpad/a.txt")
        try tree.write("tmp/bash-edit-diff/1-2-3")
        try tree.write("tmp/cache-break-state-\(session).json")
        let scanner = StorageScanner(map: tree.map)
        let area = try #require(try await scanner.overview(access: full, running: [])
            .first { $0.id == .claudeScratchpads }?.entry)
        let running: Set<SessionKey> = [SessionKey(source: .claudeCode, id: session)]
        let rows = Dictionary(uniqueKeysWithValues: try await scanner.children(of: area, access: full, running: running)
            .map { ($0.name, $0) })
        for name in ["s", "bash-edit-diff", "cache-break-state-1.json"] {
            #expect(rows[name]?.refusal == nil, "\(name)")
            #expect(rows[name]?.mayBelongToRunningSession == true, "\(name)")
        }
        let cacheBreak = try #require(rows["cache-break-state-\(session).json"])
        #expect(cacheBreak.session == SessionKey(source: .claudeCode, id: session))
        #expect(cacheBreak.refusal == .running(SessionKey(source: .claudeCode, id: session)))
        #expect(!cacheBreak.mayBelongToRunningSession)
        let inside = try await scanner.children(of: try #require(rows["s"]), access: full, running: running)
        #expect(inside.map(\.mayBelongToRunningSession) == [true])

        let selection = StorageSelection([try #require(rows["s"]), try #require(rows["-Users-x-demo"])])
        #expect(selection.mayBelongToRunningSession)
        #expect(!StorageSelection([try #require(rows["-Users-x-demo"])]).mayBelongToRunningSession)
        let results = await StorageTrash(map: tree.map, bin: try FolderTrash(tree.temp))
            .moveToTrash(paths: [tree.path("tmp/s"), tree.path("tmp/cache-break-state-\(session).json")],
                         access: full, running: running)
        #expect(results.map(\.outcome) == [.trashed, .refused(.running(SessionKey(source: .claudeCode, id: session)))])
        #expect(!tree.exists("tmp/s") && tree.exists("tmp/cache-break-state-\(session).json"))
    }

    @Test func trashChecksEveryPathAgainAndReportsEach() async throws {
        let tree = try Tree()
        try tree.seed()
        let trash = try FolderTrash(tree.temp, failing: [tree.path("claude/file-history/\(session)")])
        let running: Set<SessionKey> = [SessionKey(source: .copilotIDE, id: other)]
        let paths = [
            tree.path(tree.scratchSession + "/scratchpad"), tree.path(tree.scratchSession),
            tree.path(tree.transcript), tree.path("claude/settings.json"), tree.path("claude/projects"),
            tree.path("copilot/session-state/\(other)"), tree.path("copilot/session-store.db"),
            tree.path("codex/state_5.sqlite"), tree.path("codex/packages"), tree.path("claude/file-history/\(session)"),
            tree.path("tmp/-Users-x-demo/../../claude"), tree.path(tree.transcript),
        ]
        let results = await StorageTrash(map: tree.map, bin: trash).moveToTrash(paths: paths, access: full,
                                                                                running: running)
        #expect(results.map(\.outcome) == [
            .trashed, .trashed, .trashed, .refused(.protected("settings.json")), .refused(.root),
            .refused(.running(SessionKey(source: .copilotCLI, id: other))), .refused(.protected("session-store.db")),
            .refused(.protected("state_5.sqlite")), .refused(.agentProgram),
            .failed(CocoaError(.fileWriteNoPermission).localizedDescription), .refused(.invalidPath),
        ])
        #expect(trash.moved.withLock { $0 } == [tree.path(tree.scratchSession), tree.path(tree.transcript)])
        #expect(!tree.exists(tree.scratchSession))
        #expect(tree.exists("claude/settings.json") && tree.exists("copilot/session-state/\(other)/events.jsonl"))
        #expect(tree.exists("codex/packages/standalone/current/bin/codex"))
    }

    @Test func aPathThatBecameALinkAfterTheScanIsRefused() async throws {
        let tree = try Tree()
        try tree.seed()
        let scanner = StorageScanner(map: tree.map)
        let entry = try #require(try await scanner.entry(at: [tree.path("tmp/-Users-x-demo/\(other)")],
                                                         access: full, running: []))
        #expect(entry.refusal == nil)
        try FileManager.default.moveItem(atPath: tree.path("tmp/-Users-x-demo"), toPath: tree.path("moved"))
        try FileManager.default.createSymbolicLink(atPath: tree.path("tmp/-Users-x-demo"),
                                                   withDestinationPath: tree.path("moved"))
        let results = await StorageTrash(map: tree.map, bin: try FolderTrash(tree.temp))
            .moveToTrash([entry], access: full, running: [])
        #expect(results.map(\.outcome) == [.refused(.symlink)])
        #expect(tree.exists("moved/\(other)/scratchpad/small.txt"))
    }

    @Test func readOnlyAccessShowsTheTreeButTrashesNothing() async throws {
        let tree = try Tree()
        try tree.seed()
        var access = full
        access[.claudeScratchpads] = .readOnly(tree.path("tmp"))
        let scanner = StorageScanner(map: tree.map)
        let area = try #require(try await scanner.overview(access: access, running: [])
            .first { $0.id == .claudeScratchpads }?.entry)
        let rows = try await scanner.children(of: area, access: access, running: [])
        #expect(!rows.isEmpty && rows.allSatisfy { $0.refusal == .readOnly })
        let results = await StorageTrash(map: tree.map, bin: try FolderTrash(tree.temp))
            .moveToTrash(rows, access: access, running: [])
        #expect(results.allSatisfy { $0.outcome == .refused(.readOnly) })
    }

    @Test func cancellingAScanStopsIt() async throws {
        let tree = try Tree()
        for index in 0..<3_000 { try tree.write("tmp/-Users-x-demo/\(session)/f\(index)", bytes: 1) }
        let scanner = StorageScanner(map: tree.map)
        let task = Task { try await scanner.overview(access: full, running: []) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func mapComesFromSettingsAndTheUid() {
        var settings = AppSettings()
        settings.claudeConfigDir = "~/alt-claude"
        settings.codexHome = "/opt/codex-home"
        let map = StorageMap(settings: settings, environment: ["COPILOT_HOME": "/opt/copilot"], home: "/Users/nobody-here",
                             uid: 777)
        #expect(map.claudeConfig == "/Users/nobody-here/alt-claude")
        #expect(map.codexHome == "/opt/codex-home")
        #expect(map.copilotHome == "/opt/copilot")
        #expect(map.claudeScratch == "/private/tmp/claude-777")
        #expect(!map.claudeScratchTrusted, "no such folder")
    }

    @Test func onlyARealFolderOwnedByTheUserIsClaudesScratch() throws {
        let tree = try Tree()
        try tree.write("elsewhere/Documents/report.txt")
        try FileManager.default.createSymbolicLink(atPath: tree.path("linked"),
                                                   withDestinationPath: tree.path("elsewhere/Documents"))
        try tree.write("plain-file")
        #expect(StorageMap.isOwnedFolder(tree.path("tmp"), uid: getuid()))
        #expect(!StorageMap.isOwnedFolder(tree.path("tmp"), uid: getuid() + 1))
        #expect(!StorageMap.isOwnedFolder(tree.path("linked"), uid: getuid()))
        #expect(!StorageMap.isOwnedFolder(tree.path("plain-file"), uid: getuid()))
        #expect(!StorageMap.isOwnedFolder(tree.path("missing"), uid: getuid()))
    }

    @Test func anUntrustedScratchFolderShowsNothingAndTrashesNothing() async throws {
        let tree = try Tree()
        try tree.write("elsewhere/Documents/-Users-x-demo/\(session)/report.txt")
        try FileManager.default.createSymbolicLink(atPath: tree.path("linked"),
                                                   withDestinationPath: tree.path("elsewhere/Documents"))
        let linked = tree.path("linked")
        let map = StorageMap(claudeConfig: tree.map.claudeConfig, claudeScratch: linked,
                             copilotHome: tree.map.copilotHome, codexHome: tree.map.codexHome,
                             claudeScratchTrusted: StorageMap.isOwnedFolder(linked, uid: getuid()))
        #expect(!map.claudeScratchTrusted)
        let access = StorageGrants.access(for: map)
        #expect(access[.claudeScratchpads] == .notFound)
        let scanner = StorageScanner(map: map)
        let scratch = try #require(try await scanner.overview(access: full, running: [])
            .first { $0.id == .claudeScratchpads })
        #expect(scratch.entry == nil)
        let area = StorageEntry(area: .claudeScratchpads, name: "x", paths: [linked], level: .area, isDirectory: true,
                                size: 0, modified: nil, items: 0)
        #expect(try await scanner.children(of: area, access: full, running: []).isEmpty)
        #expect(try await scanner.entry(at: [linked + "/-Users-x-demo"], access: full, running: []) == nil)
        let results = await StorageTrash(map: map, bin: try FolderTrash(tree.temp))
            .moveToTrash(paths: [linked + "/-Users-x-demo", linked + "/-Users-x-demo/\(session)"], access: full,
                         running: [])
        #expect(results.map(\.outcome) == [.refused(.outsideAreas), .refused(.outsideAreas)])
        #expect(tree.exists("elsewhere/Documents/-Users-x-demo/\(session)/report.txt"))
        #expect(throws: StorageGrantError.notOwnedFolder(linked)) {
            try StorageGrants.grantClaudeScratch(URL(fileURLWithPath: linked), map: map)
        }
    }
}
