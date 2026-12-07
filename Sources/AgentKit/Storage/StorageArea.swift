import Foundation

public enum StorageKind: String, CaseIterable, Codable, Sendable {
    case scratch
    case history
    case checkpoints
    case cache
    case logs
    case backups
    case program
}

public enum StorageLevel: String, Codable, Hashable, Sendable {
    case agent
    case area
    case project
    case date
    case session
    case item
}

public enum StorageGrantScope: String, Codable, Hashable, Sendable {
    case agentFolder
    case claudeScratch
}

public struct StorageArea: Identifiable, Hashable, Sendable {
    public enum ID: String, CaseIterable, Codable, Sendable {
        case claudeScratchpads
        case claudeProjects
        case claudeJobs
        case claudeFileHistory
        case claudeShellSnapshots
        case claudePasteCache
        case claudeBackups
        case copilotSessionState
        case copilotLogs
        case codexSessions
        case codexTemp
        case codexCache
        case codexPackages
        case antigravityBrain
        case antigravityLogs
    }

    public let id: ID
    public let root: String
    public let agentRoot: String

    public init(_ id: ID, root: String, agentRoot: String) {
        self.id = id
        self.root = PathScope.normalized(root)
        self.agentRoot = PathScope.normalized(agentRoot)
    }

    public var agent: AgentSource {
        switch id {
        case .claudeScratchpads, .claudeProjects, .claudeJobs, .claudeFileHistory, .claudeShellSnapshots,
             .claudePasteCache, .claudeBackups:
            return .claudeCode
        case .copilotSessionState, .copilotLogs: return .copilotCLI
        case .codexSessions, .codexTemp, .codexCache, .codexPackages: return .codexCLI
        case .antigravityBrain, .antigravityLogs: return .antigravityCLI
        }
    }

    public var folder: AgentFolder {
        switch agent {
        case .copilotCLI: return .copilot
        case .codexCLI: return .codex
        case .antigravityCLI: return .gemini
        default: return .claude
        }
    }

    public var grantScope: StorageGrantScope { id == .claudeScratchpads ? .claudeScratch : .agentFolder }

    public var kind: StorageKind {
        switch id {
        case .claudeScratchpads, .claudeJobs: return .scratch
        case .claudeProjects, .copilotSessionState, .codexSessions, .antigravityBrain: return .history
        case .claudeFileHistory: return .checkpoints
        case .claudeShellSnapshots, .claudePasteCache, .codexTemp, .codexCache: return .cache
        case .copilotLogs, .antigravityLogs: return .logs
        case .claudeBackups: return .backups
        case .codexPackages: return .program
        }
    }

    public var title: String {
        switch id {
        case .claudeScratchpads: return "Scratchpads"
        case .claudeProjects: return "Transcripts"
        case .claudeJobs: return "Background jobs"
        case .claudeFileHistory: return "File history"
        case .claudeShellSnapshots: return "Shell snapshots"
        case .claudePasteCache: return "Paste cache"
        case .claudeBackups: return "Backups"
        case .copilotSessionState: return "Session state"
        case .copilotLogs: return "Logs"
        case .codexSessions: return "Rollouts"
        case .codexTemp: return "Temporary files"
        case .codexCache: return "Cache"
        case .codexPackages: return "Program"
        case .antigravityBrain: return "Conversations"
        case .antigravityLogs: return "Logs"
        }
    }

    public var warnsOnTrash: Bool { kind == .history }

    public var isAgentProgram: Bool { id == .codexPackages }

    public var sessionDepth: Int? {
        switch id {
        case .claudeScratchpads, .claudeProjects: return 2
        case .claudeFileHistory, .copilotSessionState, .antigravityBrain: return 1
        case .codexSessions: return 4
        default: return nil
        }
    }

    public var runningSources: [AgentSource] {
        id == .copilotSessionState ? [.copilotCLI, .copilotIDE] : [agent]
    }

    public func level(of components: [String]) -> StorageLevel {
        guard let last = components.last else { return .area }
        let depth = components.count
        switch id {
        case .claudeScratchpads:
            guard components[0].hasPrefix("-") else { return .item }
            if depth == 1 { return .project }
            return depth == 2 && sessionKey(of: components) != nil ? .session : .item
        case .claudeProjects:
            if depth == 1 { return .project }
            return depth == 2 && sessionKey(of: components) != nil ? .session : .item
        case .codexSessions:
            if depth <= 3 { return Self.isNumber(last) && components.allSatisfy(Self.isNumber) ? .date : .item }
            return depth == 4 && sessionKey(of: components) != nil ? .session : .item
        case .claudeFileHistory, .copilotSessionState, .antigravityBrain:
            return depth == 1 && sessionKey(of: components) != nil ? .session : .item
        default:
            return .item
        }
    }

    public func mayBelongToRunningSession(_ components: [String]) -> Bool {
        guard id == .claudeScratchpads, let first = components.first else { return false }
        if components.count == 1, first.hasPrefix("-") { return false }
        if sessionKey(of: components) != nil { return false }
        return components.count < 2 || sessionKey(of: Array(components.prefix(2))) == nil
    }

    public func sessionKey(of components: [String]) -> SessionKey? {
        if id == .claudeScratchpads, components.count == 1, let name = components.first,
           name.hasPrefix(Self.cacheBreakPrefix), name.hasSuffix(".json") {
            let id = name.dropFirst(Self.cacheBreakPrefix.count).dropLast(".json".count)
            return Self.uuid(String(id)).map { SessionKey(source: .claudeCode, id: $0) }
        }
        guard let depth = sessionDepth, components.count == depth, let name = components.last else { return nil }
        switch id {
        case .claudeScratchpads:
            guard components[0].hasPrefix("-") else { return nil }
            return Self.uuid(name).map { SessionKey(source: .claudeCode, id: $0) }
        case .claudeProjects:
            let stem = name.hasSuffix(".jsonl") ? String(name.dropLast(".jsonl".count)) : name
            return Self.uuid(stem).map { SessionKey(source: .claudeCode, id: $0) }
        case .claudeFileHistory:
            return Self.uuid(name).map { SessionKey(source: .claudeCode, id: $0) }
        case .copilotSessionState:
            guard ResumeScript.isPlausibleSessionID(name) else { return nil }
            return SessionKey(source: .copilotCLI, id: name)
        case .codexSessions:
            guard components.dropLast().allSatisfy(Self.isNumber), name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
                  let thread = CodexRolloutState.threadID(fromPath: name) else { return nil }
            return SessionKey(source: .codexCLI, id: thread)
        case .antigravityBrain:
            guard ResumeScript.isPlausibleSessionID(name) else { return nil }
            return SessionKey(source: .antigravityCLI, id: name)
        default:
            return nil
        }
    }

    static let cacheBreakPrefix = "cache-break-state-"

    static func uuid(_ name: String) -> String? {
        UUID(uuidString: name) == nil ? nil : name.lowercased()
    }

    static func isNumber(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }
}
