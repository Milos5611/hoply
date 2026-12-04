import Foundation

public enum StoragePathType: Sendable, Equatable {
    case missing
    case directory
    case file
    case symlink
    case other
}

public protocol StoragePathFacts: Sendable {
    func type(of path: String) -> StoragePathType
    func children(of directory: String) -> [String]
}

public enum StorageRefusal: Error, Hashable, Sendable {
    case invalidPath
    case outsideAreas
    case root
    case agentProgram
    case protected(String)
    case symlink
    case missing
    case running(SessionKey)
    case readOnly
    case noAccess

    public var message: String {
        switch self {
        case .invalidPath: return "Hoply only moves plain, absolute paths to the Trash."
        case .outsideAreas: return "Hoply only deletes inside the agent folders it shows."
        case .root: return "An agent's own folder is never deleted."
        case .agentProgram: return "Codex's own program; moving it to the Trash would break Codex."
        case .protected(let name): return "\(name) is the agent's configuration or database and is never deleted."
        case .symlink: return "It is reached through a symbolic link, which Hoply never follows."
        case .missing: return "It is no longer there."
        case .running: return "Its session is still running."
        case .readOnly: return "Hoply has read-only access to this folder."
        case .noAccess: return "Hoply has no access to this folder yet."
        }
    }
}

public struct StorageGuard: Sendable {
    public let map: StorageMap
    public let access: [StorageArea.ID: StorageAccess]
    private let running: Set<String>

    public init(map: StorageMap, access: [StorageArea.ID: StorageAccess], running: Set<SessionKey>) {
        self.map = map
        self.access = access
        self.running = Set(running.map { Self.runningID($0.source, $0.id) })
    }

    public static func running(_ sessions: [AgentSession]) -> Set<SessionKey> {
        Set(sessions.filter { $0.state != .ended }.map(\.key))
    }

    public func check(_ path: String, facts: some StoragePathFacts) -> StorageRefusal? {
        guard StorageMap.isClean(path) else { return .invalidPath }
        if map.agentRoots.contains(path) { return .root }
        if let name = map.protectedName(of: path) { return .protected(name) }
        guard let (area, components) = map.locate(path), map.trusts(area) else { return .outsideAreas }
        if area.isAgentProgram { return .agentProgram }
        if components.isEmpty { return .root }
        switch access[area.id] ?? .needsGrant {
        case .full: break
        case .readOnly: return .readOnly
        case .needsGrant, .notFound, .broken: return .noAccess
        }
        if let refusal = linkRefusal(area: area, components: components, facts: facts) { return refusal }
        if let key = runningSession(area: area, path: path, components: components, facts: facts) {
            return .running(key)
        }
        return nil
    }

    // lstat every component below the area root: a link anywhere on the way would let a delete land elsewhere.
    private func linkRefusal(area: StorageArea, components: [String], facts: some StoragePathFacts) -> StorageRefusal? {
        guard facts.type(of: area.root) == .directory else { return .symlink }
        var current = area.root
        for (index, component) in components.enumerated() {
            current += "/" + component
            switch facts.type(of: current) {
            case .symlink: return .symlink
            case .missing: return .missing
            case .file, .other: if index < components.count - 1 { return .missing }
            case .directory: break
            }
        }
        return nil
    }

    private func runningSession(area: StorageArea, path: String, components: [String],
                                facts: some StoragePathFacts) -> SessionKey? {
        guard let depth = area.sessionDepth, !running.isEmpty else { return nil }
        if let key = isRunning(area, components) { return key }
        if components.count >= depth {
            return isRunning(area, Array(components.prefix(depth)))
        }
        var frontier = [(path, components)]
        while let (folder, parts) = frontier.popLast() {
            for name in facts.children(of: folder) {
                let child = folder + "/" + name
                let childParts = parts + [name]
                if childParts.count == depth {
                    if let key = isRunning(area, childParts) { return key }
                } else if facts.type(of: child) == .directory {
                    frontier.append((child, childParts))
                }
            }
        }
        return nil
    }

    private func isRunning(_ area: StorageArea, _ components: [String]) -> SessionKey? {
        guard let key = area.sessionKey(of: components) else { return nil }
        return area.runningSources.contains { running.contains(Self.runningID($0, key.id)) } ? key : nil
    }

    private static func runningID(_ source: AgentSource, _ id: String) -> String {
        source.rawValue + ":" + id.lowercased()
    }
}
