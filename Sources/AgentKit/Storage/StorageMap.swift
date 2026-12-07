import Foundation

public struct StorageMap: Hashable, Sendable {
    public static let sourcesWithoutStorage: [AgentSource] = [.qwenCode, .copilotIDE]
    public static let agents: [AgentSource] = [.claudeCode, .copilotCLI, .codexCLI, .antigravityCLI]

    static let protectedAtAgentRoot: Set<String> = [
        "settings.json", "settings.local.json", "hooks", "hooks.json", "config.json", "config.toml", "auth.json",
        ".credentials.json", "credentials.json", "mcp-config.json", "permissions-config.json",
        "session-store.db", "session-store.db-wal", "session-store.db-shm",
        "oauth_creds.json", "google_accounts.json", "trustedFolders.json",
    ]

    public let claudeConfig: String
    public let claudeScratch: String
    public let copilotHome: String
    public let codexHome: String
    public let geminiHome: String?
    public let claudeScratchTrusted: Bool
    public let areas: [StorageArea]

    public init(claudeConfig: String, claudeScratch: String, copilotHome: String, codexHome: String,
                geminiHome: String? = nil, claudeScratchTrusted: Bool = true) {
        let claude = PathScope.normalized(claudeConfig)
        let copilot = PathScope.normalized(copilotHome)
        let codex = PathScope.normalized(codexHome)
        self.claudeConfig = claude
        self.claudeScratch = PathScope.normalized(claudeScratch)
        self.copilotHome = copilot
        self.codexHome = codex
        self.geminiHome = geminiHome.map(PathScope.normalized)
        self.claudeScratchTrusted = claudeScratchTrusted
        let antigravity = self.geminiHome.map { $0 + "/" + AntigravityHooks.dataFolderName }
        areas = [
            StorageArea(.claudeScratchpads, root: claudeScratch, agentRoot: claude),
            StorageArea(.claudeProjects, root: claude + "/projects", agentRoot: claude),
            StorageArea(.claudeJobs, root: claude + "/jobs", agentRoot: claude),
            StorageArea(.claudeFileHistory, root: claude + "/file-history", agentRoot: claude),
            StorageArea(.claudeShellSnapshots, root: claude + "/shell-snapshots", agentRoot: claude),
            StorageArea(.claudePasteCache, root: claude + "/paste-cache", agentRoot: claude),
            StorageArea(.claudeBackups, root: claude + "/backups", agentRoot: claude),
            StorageArea(.copilotSessionState, root: copilot + "/session-state", agentRoot: copilot),
            StorageArea(.copilotLogs, root: copilot + "/logs", agentRoot: copilot),
            StorageArea(.codexSessions, root: codex + "/sessions", agentRoot: codex),
            StorageArea(.codexTemp, root: codex + "/.tmp", agentRoot: codex),
            StorageArea(.codexCache, root: codex + "/cache", agentRoot: codex),
            StorageArea(.codexPackages, root: codex + "/packages", agentRoot: codex),
        ] + (antigravity.map { data in
            [StorageArea(.antigravityBrain, root: data + "/brain", agentRoot: data),
             StorageArea(.antigravityLogs, root: data + "/log", agentRoot: data)]
        } ?? [])
    }

    // Claude Code ignores TMPDIR here and always uses the shared /private/tmp folder named after the uid.
    public static func claudeScratchRoot(uid: UInt32) -> String {
        "/private/tmp/claude-\(uid)"
    }

    public var agentRoots: [String] {
        [claudeConfig, copilotHome, codexHome]
            + (geminiHome.map { [$0, $0 + "/" + AntigravityHooks.dataFolderName] } ?? [])
    }

    public func trusts(_ area: StorageArea) -> Bool {
        area.id != .claudeScratchpads || claudeScratchTrusted
    }

    public func areas(of agent: AgentSource) -> [StorageArea] {
        areas.filter { $0.agent == agent }
    }

    public func area(_ id: StorageArea.ID) -> StorageArea? {
        areas.first { $0.id == id }
    }

    public func locate(_ path: String) -> (area: StorageArea, components: [String])? {
        guard Self.isClean(path) else { return nil }
        let deepestFirst = areas.sorted { $0.root.count > $1.root.count }
        guard let area = deepestFirst.first(where: { PathScope.contains($0.root, path) }) else { return nil }
        let rest = path.dropFirst(area.root == "/" ? 1 : area.root.count + 1)
        return (area, path == area.root ? [] : rest.split(separator: "/").map(String.init))
    }

    public func sessionKey(for path: String) -> SessionKey? {
        guard let (area, components) = locate(path) else { return nil }
        return area.sessionKey(of: components)
    }

    public func level(of path: String) -> StorageLevel? {
        guard let (area, components) = locate(path) else { return nil }
        return area.level(of: components)
    }

    public func protectedName(of path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        if Self.isDatabase(name) { return name }
        for root in agentRoots where PathScope.contains(root, path) && path != root {
            let first = path.dropFirst(root == "/" ? 1 : root.count + 1).split(separator: "/").first.map(String.init)
            if let first, Self.protectedAtAgentRoot.contains(first) { return first }
        }
        return nil
    }

    static func isDatabase(_ name: String) -> Bool {
        name.hasPrefix("session-store.db") || name.hasSuffix(".sqlite") || name.hasSuffix(".sqlite-wal")
            || name.hasSuffix(".sqlite-shm") || name.hasSuffix(".sqlite3") || name.hasSuffix(".sqlite-journal")
    }

    public static func isClean(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count > 1, !path.hasSuffix("/"), !path.utf8.contains(0) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    public static func claudeSlug(forCwd cwd: String) -> String {
        String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }
}
