import AgentKit
import Foundation

extension PreviewData {
    static let storageMap = StorageMap(claudeConfig: "\(home)/.claude", claudeScratch: "/private/tmp/claude-501",
                                       copilotHome: "\(home)/.copilot", codexHome: "\(home)/.codex",
                                       geminiHome: "\(home)/.gemini")

    private static let megabyte: Int64 = 1_000_000

    static func storage(now: Date) -> StoragePreview {
        let map = storageMap
        let sessions = history(now: now).sessions.sessions
        var labels: [SessionKey: StoredSessionLabel] = [:]
        for session in sessions {
            labels[session.key] = StoredSessionLabel(key: session.key, title: session.title, cwd: session.cwd,
                                                     lastAt: session.lastAt)
        }
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func root(_ id: StorageArea.ID) -> String { map.area(id)?.root ?? "/" }
        func entry(_ area: StorageArea.ID, _ paths: [String], _ level: StorageLevel, session: SessionKey? = nil,
                   directory: Bool = true, megabytes: Double, minutesAgo: Double, items: Int,
                   refusal: StorageRefusal? = nil) -> StorageEntry {
            StorageEntry(area: area, name: (paths[0] as NSString).lastPathComponent, paths: paths, level: level,
                         session: session, isDirectory: directory, size: Int64(megabytes * Double(megabyte)),
                         modified: ago(minutesAgo), items: items, refusal: refusal,
                         warnsOnTrash: map.area(area)?.warnsOnTrash ?? false)
        }

        let areaSizes: [StorageArea.ID: (megabytes: Double, minutesAgo: Double, items: Int)] = [
            .claudeScratchpads: (6_240, 0.4, 48_210), .claudeProjects: (2_310, 0.5, 3_904),
            .claudeJobs: (82, 400, 214), .claudeFileHistory: (640, 2, 9_870), .claudeShellSnapshots: (12.4, 5, 388),
            .claudePasteCache: (3.1, 900, 41), .claudeBackups: (1.1, 4_300, 6),
            .copilotSessionState: (412, 3, 1_266), .copilotLogs: (96, 3, 58),
            .codexSessions: (1_380, 9, 742), .codexCache: (221, 60, 1_904), .codexPackages: (168, 5_800, 12),
            .antigravityBrain: (318, 2, 486), .antigravityLogs: (41, 2, 24),
        ]
        let summaries = map.areas.map { area in
            StorageAreaSummary(area: area, access: .full, entry: areaSizes[area.id].map { size in
                var top = entry(area.id, [area.root], .area, megabytes: size.megabytes, minutesAgo: size.minutesAgo,
                                items: size.items, refusal: area.isAgentProgram ? .agentProgram : .root)
                top.name = area.title
                return top
            })
        }

        let scratch = root(.claudeScratchpads)
        let coreStory = "\(home)/Project/CoreStory"
        let coreSlug = "\(scratch)/\(StorageMap.claudeSlug(forCwd: coreStory))"
        let hoplySlug = "\(scratch)/\(StorageMap.claudeSlug(forCwd: "\(home)/Project/hoply"))"
        let yasmSlug = "\(scratch)/\(StorageMap.claudeSlug(forCwd: "\(home)/Project/yasm-backend"))"
        let projects = [
            entry(.claudeScratchpads, [coreSlug], .project, megabytes: 3_910, minutesAgo: 0.4, items: 30_114),
            entry(.claudeScratchpads, [hoplySlug], .project, megabytes: 1_720, minutesAgo: 8, items: 13_902),
            entry(.claudeScratchpads, [yasmSlug], .project, megabytes: 584, minutesAgo: 180, items: 3_870),
        ]
        let coreSessions = sessions.filter { $0.key.source == .claudeCode && $0.cwd == coreStory }
        let live = SessionKey(source: .claudeCode, id: "pricing")
        let sizes: [(megabytes: Double, items: Int)] = [(1_840, 15_204), (1_210, 9_870), (520, 3_240), (340, 1_800)]
        var sessionEntries: [StorageEntry] = []
        for (index, session) in coreSessions.prefix(sizes.count).enumerated() {
            let size = sizes[index]
            sessionEntries.append(entry(.claudeScratchpads, ["\(coreSlug)/\(session.key.id)"], .session,
                                        session: session.key, megabytes: size.megabytes,
                                        minutesAgo: session.lastAt.map { now.timeIntervalSince($0) / 60 } ?? 60,
                                        items: size.items, refusal: session.key == live ? .running(live) : nil))
        }
        sessionEntries.sort { $0.size > $1.size }
        let opened = sessionEntries.first { $0.refusal == nil } ?? sessionEntries[0]
        let openedID = AgentStorage.nodeID(opened)
        let files = [
            entry(.claudeScratchpads, ["\(opened.paths[0])/scratchpad"], .item, megabytes: opened.size.megabytes * 0.86,
                  minutesAgo: 12, items: opened.items - 40),
            entry(.claudeScratchpads, ["\(opened.paths[0])/tasks"], .item, megabytes: opened.size.megabytes * 0.14,
                  minutesAgo: 14, items: 40),
        ]
        let selection = Set(sessionEntries.filter { $0.refusal == nil }.prefix(2).map(AgentStorage.nodeID))

        let program = summaries.first { $0.area.id == .codexPackages }!.entry!
        let programFiles = [
            entry(.codexPackages, ["\(program.paths[0])/standalone"], .item, megabytes: 121, minutesAgo: 5_800,
                  items: 7, refusal: .agentProgram),
            entry(.codexPackages, ["\(program.paths[0])/0.48.0"], .item, megabytes: 47, minutesAgo: 9_100,
                  items: 5, refusal: .agentProgram),
        ]
        let scratchRoot = AgentStorage.nodeID(summaries.first { $0.area.id == .claudeScratchpads }!.entry!)
        return StoragePreview(
            map: map,
            access: Dictionary(uniqueKeysWithValues: map.areas.map { ($0.id, StorageAccess.full) }),
            summaries: summaries,
            children: [scratchRoot: projects, AgentStorage.nodeID(projects[0]): sessionEntries, openedID: files,
                       AgentStorage.nodeID(program): programFiles],
            expanded: Set(StorageMap.agents.map(AgentStorage.agentID) + [scratchRoot, AgentStorage.nodeID(projects[0])]),
            labels: labels, selection: selection)
    }

    static func storeStorage(now: Date) -> StoragePreview {
        var preview = storage(now: now)
        let map = preview.map
        var access = preview.access
        access[.claudeScratchpads] = .needsGrant
        for area in map.areas(of: .codexCLI) { access[area.id] = .readOnly("\(home)/.codex") }
        for area in map.areas(of: .antigravityCLI) { access[area.id] = .readOnly("\(home)/.gemini") }
        preview.access = access
        preview.summaries = preview.summaries.map { summary in
            var summary = summary
            summary.access = access[summary.area.id] ?? .full
            if summary.area.id == .claudeScratchpads { summary.entry = nil }
            return summary
        }
        let rollouts = preview.summaries.first { $0.area.id == .codexSessions }!.entry!
        let year = StorageEntry(area: .codexSessions, name: "2026", paths: ["\(rollouts.paths[0])/2026"], level: .date,
                                isDirectory: true, size: rollouts.size, modified: rollouts.modified,
                                items: rollouts.items, refusal: .readOnly, warnsOnTrash: true)
        let rolloutsID = AgentStorage.nodeID(rollouts)
        let program = preview.summaries.first { $0.area.id == .codexPackages }!.entry!
        let programID = AgentStorage.nodeID(program)
        preview.children = [rolloutsID: [year], programID: preview.children[programID] ?? []]
        preview.expanded = Set(StorageMap.agents.map(AgentStorage.agentID) + [rolloutsID])
        preview.selection = [AgentStorage.nodeID(year)]
        return preview
    }
}

private extension Int64 {
    var megabytes: Double { Double(self) / 1_000_000 }
}
