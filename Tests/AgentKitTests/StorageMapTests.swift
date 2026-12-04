@testable import AgentKit
import Foundation
import Testing

private let session = "22222222-2222-4222-8222-222222222222"
private let other = "33333333-3333-4333-8333-333333333333"
private let thread = "019c0000-0000-7000-8000-000000000001"

private let map = StorageMap(claudeConfig: "/Users/x/.claude", claudeScratch: "/private/tmp/claude-501",
                             copilotHome: "/Users/x/.copilot", codexHome: "/Users/x/.codex")

struct StorageFakeFacts: StoragePathFacts {
    var types: [String: StoragePathType]

    init(directories: [String], files: [String] = [], links: [String] = []) {
        var types: [String: StoragePathType] = [:]
        for path in directories {
            var parent = path
            while parent.count > 1 {
                types[parent] = types[parent] ?? .directory
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        for path in files {
            types[path] = .file
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > 1 {
                types[parent] = types[parent] ?? .directory
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        for path in links { types[path] = .symlink }
        self.types = types
    }

    func type(of path: String) -> StoragePathType { types[path] ?? .missing }

    func children(of directory: String) -> [String] {
        types.keys.filter { ($0 as NSString).deletingLastPathComponent == directory }
            .map { ($0 as NSString).lastPathComponent }.sorted()
    }
}

private let full = Dictionary(uniqueKeysWithValues: StorageArea.ID.allCases.map { ($0, StorageAccess.full) })

@Suite("Storage map")
struct StorageMapTests {
    @Test func claudeScratchIsTheUidFolderUnderPrivateTmp() {
        #expect(StorageMap.claudeScratchRoot(uid: 501) == "/private/tmp/claude-501")
    }

    @Test func everyAgentHasItsAreasAndTheOthersKeepNothing() {
        #expect(map.areas(of: .claudeCode).map(\.root) == [
            "/private/tmp/claude-501", "/Users/x/.claude/projects", "/Users/x/.claude/jobs",
            "/Users/x/.claude/file-history", "/Users/x/.claude/shell-snapshots", "/Users/x/.claude/paste-cache",
            "/Users/x/.claude/backups",
        ])
        #expect(map.areas(of: .copilotCLI).map(\.root) == ["/Users/x/.copilot/session-state", "/Users/x/.copilot/logs"])
        #expect(map.areas(of: .codexCLI).map(\.root) == [
            "/Users/x/.codex/sessions", "/Users/x/.codex/.tmp", "/Users/x/.codex/cache", "/Users/x/.codex/packages",
        ])
        #expect(map.areas.filter(\.isAgentProgram).map(\.id) == [.codexPackages])
        #expect(map.area(.codexPackages)?.kind == .program)
        #expect(StorageMap.sourcesWithoutStorage == [.qwenCode, .copilotIDE])
        #expect(map.areas(of: .qwenCode).isEmpty && map.areas(of: .copilotIDE).isEmpty)
        #expect(map.areas.filter(\.warnsOnTrash).map(\.id) == [.claudeProjects, .copilotSessionState, .codexSessions])
        #expect(map.areas.filter { $0.grantScope == .claudeScratch }.map(\.id) == [.claudeScratchpads])
    }

    @Test(arguments: [
        ("/private/tmp/claude-501/-Users-x-demo/\(session)", SessionKey(source: .claudeCode, id: session), StorageLevel.session),
        ("/private/tmp/claude-501/-Users-x-demo/\(session)/scratchpad/a.txt", nil, .item),
        ("/private/tmp/claude-501/-Users-x-demo", nil, .project),
        ("/private/tmp/claude-501/s/914499539287", nil, .item),
        ("/private/tmp/claude-501/bash-edit-diff", nil, .item),
        ("/private/tmp/claude-501/-Users-x-demo/notes", nil, .item),
        ("/Users/x/.claude/projects/-Users-x-demo/\(session).jsonl", SessionKey(source: .claudeCode, id: session), .session),
        ("/Users/x/.claude/projects/-Users-x-demo/\(session)", SessionKey(source: .claudeCode, id: session), .session),
        ("/Users/x/.claude/projects/-Users-x-demo/memory", nil, .item),
        ("/Users/x/.claude/projects/-Users-x-demo", nil, .project),
        ("/Users/x/.claude/file-history/\(session.uppercased())", SessionKey(source: .claudeCode, id: session), .session),
        ("/Users/x/.claude/jobs/453e44d2", nil, .item),
        ("/Users/x/.copilot/session-state/\(other)", SessionKey(source: .copilotCLI, id: other), .session),
        ("/Users/x/.copilot/logs/process-1-2.log", nil, .item),
        ("/Users/x/.codex/sessions/2026/11/10", nil, .date),
        ("/Users/x/.codex/sessions/2026/11/10/rollout-2026-11-10T10-00-00-\(thread).jsonl",
         SessionKey(source: .codexCLI, id: thread), .session),
        ("/Users/x/.codex/sessions/2026/11/10/notes.jsonl", nil, .item),
        ("/Users/x/.codex/cache/codex_apps_tools", nil, .item),
    ] as [(String, SessionKey?, StorageLevel)])
    func pathsYieldSessionsAndLevels(path: String, key: SessionKey?, level: StorageLevel) {
        #expect(map.sessionKey(for: path) == key)
        #expect(map.level(of: path) == level)
    }

    @Test(arguments: [
        ("/Users/x/.claude/settings.json", "settings.json"),
        ("/Users/x/.claude/hooks/x.sh", "hooks"),
        ("/Users/x/.copilot/config.json", "config.json"),
        ("/Users/x/.copilot/session-store.db-wal", "session-store.db-wal"),
        ("/Users/x/.codex/state_5.sqlite", "state_5.sqlite"),
        ("/Users/x/.codex/logs_1.sqlite-shm", "logs_1.sqlite-shm"),
        ("/Users/x/.codex/config.toml", "config.toml"),
        ("/Users/x/.codex/auth.json", "auth.json"),
    ])
    func neverDeletableNames(path: String, name: String) {
        #expect(map.protectedName(of: path) == name)
    }

    @Test func scratchFilesNamedLikeConfigStayDeletable() {
        #expect(map.protectedName(of: "/private/tmp/claude-501/-Users-x-demo/\(session)/config.json") == nil)
        #expect(map.protectedName(of: "/Users/x/.claude/projects/-Users-x-demo/memory") == nil)
    }

    @Test(arguments: [
        ("s", true), ("s/914499539287", true), ("s/914499539287/scratchpad/a.txt", true), ("bash-edit-diff", true),
        ("bash-edit-diff/1-2-3", true), ("cache-break-state-1.json", true), ("-Users-x-demo/notes", true),
        ("cache-break-state-\(session).json", false), ("-Users-x-demo", false), ("-Users-x-demo/\(session)", false),
        ("-Users-x-demo/\(session)/scratchpad", false),
    ])
    func scratchItemsWithoutASessionMayBelongToARunningOne(relative: String, flagged: Bool) throws {
        let area = try #require(map.area(.claudeScratchpads))
        #expect(area.mayBelongToRunningSession(relative.split(separator: "/").map(String.init)) == flagged)
        #expect(map.area(.claudeProjects)?.mayBelongToRunningSession(["x"]) == false)
    }

    @Test func aCacheBreakFileBelongsToItsSession() {
        #expect(map.sessionKey(for: "/private/tmp/claude-501/cache-break-state-\(session.uppercased()).json")
                == SessionKey(source: .claudeCode, id: session))
        #expect(map.sessionKey(for: "/private/tmp/claude-501/cache-break-state-1.json") == nil)
        #expect(map.sessionKey(for: "/private/tmp/claude-501/-Users-x-demo/cache-break-state-\(session).json") == nil)
    }

    @Test func claudeSlugTurnsEveryNonAlphanumericIntoADash() {
        #expect(StorageMap.claudeSlug(forCwd: "/Users/x/Project/hoply") == "-Users-x-Project-hoply")
        #expect(StorageMap.claudeSlug(forCwd: "/Users/x/.claude/jobs/a1/tmp") == "-Users-x--claude-jobs-a1-tmp")
        #expect(StorageMap.claudeSlug(forCwd: "/Users/x/Library/Application Support/C") == "-Users-x-Library-Application-Support-C")
    }

    @Test func accessFollowsTheFolderGrant() {
        #expect(StorageAccess(.notNeeded) == .full)
        #expect(StorageAccess(.granted("/Users/x")) == .full)
        #expect(StorageAccess(.readOnly("/Users/x")) == .readOnly("/Users/x"))
        #expect(StorageAccess(.missing) == .needsGrant)
        #expect(StorageAccess(.elsewhere("/a")) == .needsGrant)
        #expect(StorageAccess(.notFound) == .notFound)
        #expect(StorageAccess(.readOnly("/Users/x")).canRead && !StorageAccess(.readOnly("/Users/x")).canTrash)
        #expect(!StorageAccess.needsGrant.canRead && StorageAccess.needsGrant.asksForGrant)
    }

    @Test func selectionDropsNestedRowsAndRefusedRows() {
        func entry(_ path: String, size: Int64, refusal: StorageRefusal? = nil, warns: Bool = false) -> StorageEntry {
            StorageEntry(area: .claudeScratchpads, name: path, paths: [path], level: .item, isDirectory: true,
                         size: size, modified: nil, items: 1, refusal: refusal, warnsOnTrash: warns)
        }
        let selection = StorageSelection([
            entry("/a/b/c", size: 5), entry("/a/b", size: 10), entry("/a/bc", size: 3),
            entry("/a/x", size: 100, refusal: .running(SessionKey(source: .claudeCode, id: session))),
        ])
        #expect(selection.paths == ["/a/b", "/a/bc"])
        #expect(selection.size == 13)
        #expect(!selection.warnsOnTrash)
        #expect(StorageSelection([entry("/h", size: 1, warns: true)]).warnsOnTrash)
    }
}

@Suite("Storage guard")
struct StorageGuardTests {
    let scratchSession = "/private/tmp/claude-501/-Users-x-demo/\(session)"
    let otherSession = "/private/tmp/claude-501/-Users-x-demo/\(other)"
    let transcript = "/Users/x/.claude/projects/-Users-x-demo/\(session).jsonl"
    let rollout = "/Users/x/.codex/sessions/2026/11/10/rollout-2026-11-10T10-00-00-\(thread).jsonl"
    let copilotState = "/Users/x/.copilot/session-state/\(other)"

    var facts: StorageFakeFacts {
        StorageFakeFacts(directories: [scratchSession + "/scratchpad", otherSession, copilotState,
                                "/Users/x/.claude/projects/-Users-x-demo/memory", "/private/tmp/claude-501/s/1"],
                  files: [transcript, rollout, "/Users/x/.claude/settings.json", scratchSession + "/scratchpad/a.txt",
                          "/Users/x/.copilot/session-store.db", "/private/tmp/claude-501/cache-break-state-\(session).json",
                          "/Users/x/.codex/packages/standalone/releases/1/bin/codex"],
                  links: ["/private/tmp/claude-501/-Users-x-linked", scratchSession + "/link",
                          "/Users/x/.codex/packages/standalone/current"])
    }

    func check(_ path: String, running: Set<SessionKey> = [],
               access: [StorageArea.ID: StorageAccess] = full) -> StorageRefusal? {
        StorageGuard(map: map, access: access, running: running).check(path, facts: facts)
    }

    @Test func allowsUnitsInsideTheAreas() {
        #expect(check(scratchSession) == nil)
        #expect(check(scratchSession + "/scratchpad/a.txt") == nil)
        #expect(check("/private/tmp/claude-501/-Users-x-demo") == nil)
        #expect(check("/private/tmp/claude-501/s/1") == nil)
        #expect(check(transcript) == nil)
        #expect(check(rollout) == nil)
        #expect(check("/Users/x/.codex/sessions/2026") == nil)
        #expect(check(copilotState) == nil)
        #expect(check("/Users/x/.claude/projects/-Users-x-demo") == nil)
        #expect(check("/Users/x/.claude/projects/-Users-x-demo/memory") == nil)
        #expect(check("/private/tmp/claude-501/cache-break-state-\(session).json") == nil)
    }

    @Test(arguments: [
        ("relative/path", StorageRefusal.invalidPath),
        ("/private/tmp/claude-501/-Users-x-demo/../../../etc", .invalidPath),
        ("/private/tmp/claude-501/./-Users-x-demo", .invalidPath),
        ("/private/tmp/claude-501//-Users-x-demo", .invalidPath),
        ("/private/tmp/claude-501/-Users-x-demo/", .invalidPath),
        ("/", .invalidPath),
        ("/Users/x/.claude", .root),
        ("/Users/x/.copilot", .root),
        ("/Users/x/.codex/sessions", .root),
        ("/private/tmp/claude-501", .root),
        ("/Users/x", .outsideAreas),
        ("/private/tmp", .outsideAreas),
        ("/Users/x/Documents/a", .outsideAreas),
        ("/Users/x/.claude/plugins", .outsideAreas),
        ("/Users/x/.claude/settings.json", .protected("settings.json")),
        ("/Users/x/.copilot/session-store.db", .protected("session-store.db")),
        ("/Users/x/.codex/packages", .agentProgram),
        ("/Users/x/.codex/packages/standalone", .agentProgram),
        ("/Users/x/.codex/packages/standalone/current", .agentProgram),
        ("/Users/x/.codex/packages/standalone/releases/1/bin/codex", .agentProgram),
        ("/private/tmp/claude-501/-Users-x-linked", .symlink),
        ("/private/tmp/claude-501/-Users-x-linked/\(session)", .symlink),
        ("/private/tmp/claude-501/-Users-x-demo/\(session)/link", .symlink),
        ("/private/tmp/claude-501/-Users-x-gone", .missing),
    ] as [(String, StorageRefusal)])
    func refuses(path: String, refusal: StorageRefusal) {
        #expect(check(path) == refusal)
    }

    @Test func refusesWithoutAWriteGrant() {
        var access = full
        access[.claudeScratchpads] = .readOnly("/private/tmp")
        #expect(check(scratchSession, access: access) == .readOnly)
        access[.claudeScratchpads] = .needsGrant
        #expect(check(scratchSession, access: access) == .noAccess)
        access[.claudeScratchpads] = nil
        #expect(check(scratchSession, access: access) == .noAccess)
        #expect(check(transcript, access: access) == nil)
    }

    @Test func refusesRunningSessionsTheirFilesAndTheFoldersHoldingThem() {
        let key = SessionKey(source: .claudeCode, id: session)
        let running: Set<SessionKey> = [key]
        #expect(check(scratchSession, running: running) == .running(key))
        #expect(check(scratchSession + "/scratchpad/a.txt", running: running) == .running(key))
        #expect(check("/private/tmp/claude-501/-Users-x-demo", running: running) == .running(key))
        #expect(check(otherSession, running: running) == nil)
        #expect(check(transcript, running: running) == .running(key))
        #expect(check("/Users/x/.claude/projects/-Users-x-demo", running: running) == .running(key))
        #expect(check("/private/tmp/claude-501/cache-break-state-\(session).json", running: running) == .running(key))
        #expect(check(transcript, running: [SessionKey(source: .claudeCode, id: session.uppercased())]) == .running(key))
        #expect(check(scratchSession, running: [SessionKey(source: .codexCLI, id: session)]) == nil)
    }

    @Test func refusesRunningCodexRolloutsAndTheirDateFolders() {
        let key = SessionKey(source: .codexCLI, id: thread)
        #expect(check(rollout, running: [key]) == .running(key))
        #expect(check("/Users/x/.codex/sessions/2026", running: [key]) == .running(key))
        #expect(check("/Users/x/.codex/sessions/2026/11/10", running: [key]) == .running(key))
    }

    @Test func copilotIDESessionsGuardTheirSessionStateToo() {
        let cli = SessionKey(source: .copilotCLI, id: other)
        #expect(check(copilotState, running: [cli]) == .running(cli))
        #expect(check(copilotState, running: [SessionKey(source: .copilotIDE, id: other)]) == .running(cli))
    }

    @Test func runningMeansNotEnded() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func live(_ id: String, _ state: SessionState) -> AgentSession {
            var value = AgentSession(key: SessionKey(source: .claudeCode, id: id), at: now)
            value.state = state
            return value
        }
        let running = StorageGuard.running([live("a", .working), live("b", .idle), live("c", .ended)])
        #expect(running == [SessionKey(source: .claudeCode, id: "a"), SessionKey(source: .claudeCode, id: "b")])
    }
}
