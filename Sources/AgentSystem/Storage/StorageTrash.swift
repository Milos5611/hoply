import AgentKit
import Foundation

public protocol TrashBin: Sendable {
    func moveToTrash(_ path: String) throws
}

public struct SystemTrashBin: TrashBin {
    public init() {}

    public func moveToTrash(_ path: String) throws {
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }
}

public enum StorageTrashOutcome: Hashable, Sendable {
    case trashed
    case refused(StorageRefusal)
    case failed(String)
}

public struct StorageTrashResult: Hashable, Sendable {
    public var path: String
    public var outcome: StorageTrashOutcome

    public init(path: String, outcome: StorageTrashOutcome) {
        self.path = path
        self.outcome = outcome
    }
}

public struct StorageTrash: Sendable {
    public let map: StorageMap
    private let bin: any TrashBin
    private let facts: any StoragePathFacts

    public init(map: StorageMap, bin: any TrashBin = SystemTrashBin(),
                facts: any StoragePathFacts = LocalStorageFacts()) {
        self.map = map
        self.bin = bin
        self.facts = facts
    }

    @concurrent
    public func moveToTrash(_ entries: [StorageEntry], access: [StorageArea.ID: StorageAccess],
                            running: Set<SessionKey>) async -> [StorageTrashResult] {
        await moveToTrash(paths: entries.flatMap(\.paths), access: access, running: running)
    }

    @concurrent
    public func moveToTrash(paths: [String], access: [StorageArea.ID: StorageAccess],
                            running: Set<SessionKey>) async -> [StorageTrashResult] {
        let check = StorageGuard(map: map, access: access, running: running)
        var seen: Set<String> = []
        let unique = paths.filter { seen.insert($0).inserted }
        let ordered = unique.sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }
        var trashed: [String] = []
        var results: [String: StorageTrashOutcome] = [:]
        for path in ordered {
            if trashed.contains(where: { path.hasPrefix($0 + "/") }) {
                results[path] = .trashed
                continue
            }
            // Checked again here, not only at scan: a session may have started or a link appeared since.
            if let refusal = check.check(path, facts: facts) {
                Log.storage.notice("Refused to trash \(path, privacy: .private): \(String(describing: refusal), privacy: .public)")
                results[path] = .refused(refusal)
                continue
            }
            do {
                try bin.moveToTrash(path)
                trashed.append(path)
                results[path] = .trashed
            } catch {
                Log.storage.error("""
                    Moving \(path, privacy: .private) to the Trash failed: \(Log.code(of: error), privacy: .public)
                    """)
                results[path] = .failed(error.localizedDescription)
            }
        }
        return unique.compactMap { path in results[path].map { StorageTrashResult(path: path, outcome: $0) } }
    }
}
