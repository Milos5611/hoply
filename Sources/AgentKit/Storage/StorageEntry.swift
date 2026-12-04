import Foundation

public enum StorageAccess: Hashable, Sendable {
    case full
    case readOnly(String)
    case needsGrant
    case notFound
    case broken(String)

    public init(_ folder: FolderAccess) {
        switch folder {
        case .notNeeded, .granted: self = .full
        case .readOnly(let path): self = .readOnly(path)
        case .missing, .elsewhere: self = .needsGrant
        case .notFound: self = .notFound
        case .broken(let reason): self = .broken(reason)
        }
    }

    public var canRead: Bool {
        switch self {
        case .full, .readOnly: return true
        case .needsGrant, .notFound, .broken: return false
        }
    }

    public var canTrash: Bool { self == .full }

    public var asksForGrant: Bool {
        switch self {
        case .needsGrant, .broken, .readOnly: return true
        case .full, .notFound: return false
        }
    }
}

public struct StorageEntry: Identifiable, Hashable, Sendable {
    public var area: StorageArea.ID
    public var name: String
    public var paths: [String]
    public var level: StorageLevel
    public var session: SessionKey?
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date?
    public var items: Int
    public var refusal: StorageRefusal?
    public var warnsOnTrash: Bool
    public var mayBelongToRunningSession: Bool

    public init(area: StorageArea.ID, name: String, paths: [String], level: StorageLevel, session: SessionKey? = nil,
                isDirectory: Bool, size: Int64, modified: Date?, items: Int, refusal: StorageRefusal? = nil,
                warnsOnTrash: Bool = false, mayBelongToRunningSession: Bool = false) {
        self.area = area
        self.name = name
        self.paths = paths
        self.level = level
        self.session = session
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.items = items
        self.refusal = refusal
        self.warnsOnTrash = warnsOnTrash
        self.mayBelongToRunningSession = mayBelongToRunningSession
    }

    public var id: String { paths.first ?? name }
    public var canTrash: Bool { refusal == nil }
}

public struct StorageAreaSummary: Identifiable, Hashable, Sendable {
    public var area: StorageArea
    public var access: StorageAccess
    public var entry: StorageEntry?

    public init(area: StorageArea, access: StorageAccess, entry: StorageEntry?) {
        self.area = area
        self.access = access
        self.entry = entry
    }

    public var id: StorageArea.ID { area.id }
}

public struct StorageSelection: Equatable, Sendable {
    public let entries: [StorageEntry]

    public init(_ entries: [StorageEntry]) {
        let sorted = entries.filter(\.canTrash).sorted { $0.id.count < $1.id.count }
        var kept: [StorageEntry] = []
        for entry in sorted {
            let covered = kept.contains { outer in
                entry.paths.allSatisfy { path in outer.paths.contains { PathScope.contains($0, path) } }
            }
            if !covered { kept.append(entry) }
        }
        self.entries = kept
    }

    public var paths: [String] { entries.flatMap(\.paths) }
    public var size: Int64 { entries.reduce(0) { $0 + $1.size } }
    public var items: Int { entries.reduce(0) { $0 + $1.items } }
    public var warnsOnTrash: Bool { entries.contains(where: \.warnsOnTrash) }
    public var mayBelongToRunningSession: Bool { entries.contains(where: \.mayBelongToRunningSession) }
    public var sessions: Set<SessionKey> { Set(entries.compactMap(\.session)) }
}

public struct StoredSessionLabel: Hashable, Sendable {
    public var key: SessionKey
    public var title: String?
    public var cwd: String?
    public var lastAt: Date?

    public init(key: SessionKey, title: String?, cwd: String?, lastAt: Date?) {
        self.key = key
        self.title = title
        self.cwd = cwd
        self.lastAt = lastAt
    }
}
