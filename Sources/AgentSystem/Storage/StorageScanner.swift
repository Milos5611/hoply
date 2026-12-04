import AgentKit
import Darwin
import Foundation

public struct StorageScanner: Sendable {
    public let map: StorageMap
    private let facts: LocalStorageFacts
    private let width: Int

    public init(map: StorageMap, width: Int = 4) {
        self.map = map
        facts = LocalStorageFacts()
        self.width = max(width, 1)
    }

    @concurrent
    public func overview(access: [StorageArea.ID: StorageAccess],
                         running: Set<SessionKey>) async throws -> [StorageAreaSummary] {
        let jobs = map.areas.map { area in
            { @Sendable () throws -> StorageAreaSummary in
                let granted = access[area.id] ?? .needsGrant
                guard granted.canRead, map.trusts(area), facts.type(of: area.root) == .directory else {
                    return StorageAreaSummary(area: area, access: granted, entry: nil)
                }
                let totals = try DirectoryWalk.totals(of: area.root)
                let entry = StorageEntry(area: area.id, name: area.title, paths: [area.root], level: .area,
                                         isDirectory: true, size: totals.size, modified: totals.modified,
                                         items: totals.items, refusal: area.isAgentProgram ? .agentProgram : .root,
                                         warnsOnTrash: area.warnsOnTrash)
                return StorageAreaSummary(area: area, access: granted, entry: entry)
            }
        }
        return try await run(jobs)
    }

    @concurrent
    public func children(of entry: StorageEntry, access: [StorageArea.ID: StorageAccess],
                         running: Set<SessionKey>) async throws -> [StorageEntry] {
        guard let area = map.area(entry.area), map.trusts(area), (access[area.id] ?? .needsGrant).canRead else {
            return []
        }
        let check = StorageGuard(map: map, access: access, running: running)
        let merged = entry.paths.count > 1
        var listed: [String] = []
        for path in entry.paths {
            switch facts.type(of: path) {
            case .directory: listed += facts.children(of: path).map { path + "/" + $0 }
            case .missing: continue
            default: if merged { listed.append(path) }
            }
        }
        let groups = group(listed, in: area)
        let jobs = groups.map { paths in
            { @Sendable () throws -> StorageEntry? in try self.entry(for: paths, area: area, check: check, inSession: merged) }
        }
        let entries = try await run(jobs).compactMap { $0 }
        return entries.sorted { ($0.size, $1.name) > ($1.size, $0.name) }
    }

    @concurrent
    public func entry(at paths: [String], access: [StorageArea.ID: StorageAccess],
                      running: Set<SessionKey>) async throws -> StorageEntry? {
        guard let first = paths.first, let (area, _) = map.locate(first), map.trusts(area),
              (access[area.id] ?? .needsGrant).canRead else { return nil }
        return try entry(for: paths, area: area, check: StorageGuard(map: map, access: access, running: running),
                         inSession: false)
    }

    // A Claude session is `<id>.jsonl` plus an optional `<id>/` folder beside it; both go together.
    func group(_ paths: [String], in area: StorageArea) -> [[String]] {
        guard area.id == .claudeProjects else { return paths.map { [$0] } }
        var order: [String] = []
        var groups: [String: [String]] = [:]
        for path in paths {
            let id = map.locate(path).flatMap { area.sessionKey(of: $0.components) }?.id
            let key = id.map { "session:" + $0 } ?? "path:" + path
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(path)
        }
        return order.compactMap { groups[$0]?.sorted { $0.hasSuffix(".jsonl") && !$1.hasSuffix(".jsonl") } }
    }

    private func entry(for paths: [String], area: StorageArea, check: StorageGuard,
                       inSession: Bool) throws -> StorageEntry? {
        var totals = DirectoryTotals()
        var isDirectory = false
        var found: [String] = []
        for path in paths {
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            found.append(path)
            if info.st_mode & S_IFMT == S_IFDIR {
                isDirectory = true
                let walked = try DirectoryWalk.totals(of: path)
                totals.size += walked.size
                totals.items += walked.items
                if let time = walked.modified { totals.modified = max(totals.modified ?? time, time) }
            } else {
                totals.add(info, countsAsItem: true)
            }
        }
        guard let first = found.first, let (_, components) = map.locate(first) else { return nil }
        let session = area.sessionKey(of: components)
        var level = area.level(of: components)
        if inSession, level == .session { level = .item }
        let name = area.id == .claudeProjects && level == .session
            ? (session?.id ?? (first as NSString).lastPathComponent) : (first as NSString).lastPathComponent
        let refusal = found.lazy.compactMap { check.check($0, facts: self.facts) }.first
        return StorageEntry(area: area.id, name: name, paths: found, level: level, session: session,
                            isDirectory: isDirectory || found.count > 1, size: totals.size, modified: totals.modified,
                            items: totals.items, refusal: refusal, warnsOnTrash: area.warnsOnTrash,
                            mayBelongToRunningSession: area.mayBelongToRunningSession(components))
    }

    private func run<Result: Sendable>(_ jobs: [@Sendable () throws -> Result]) async throws -> [Result] {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: (Int, Result).self) { group in
            var results = [Result?](repeating: nil, count: jobs.count)
            var next = 0
            func add() {
                let index = next
                let job = jobs[index]
                group.addTask { (index, try job()) }
                next += 1
            }
            while next < min(width, jobs.count) { add() }
            while let (index, result) = try await group.next() {
                results[index] = result
                if next < jobs.count {
                    try Task.checkCancellation()
                    add()
                }
            }
            return results.compactMap { $0 }
        }
    }
}
