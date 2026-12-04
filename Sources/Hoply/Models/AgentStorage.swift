import AgentKit
import AgentSystem
import Foundation
import Observation

struct StorageRow: Identifiable, Hashable {
    enum Kind: Hashable {
        case agent(AgentSource)
        case nothing(AgentSource)
        case area(StorageAreaSummary)
        case entry(StorageEntry)
        case loading
        case empty
        case failed(String)
    }

    var id: String
    var depth: Int
    var kind: Kind
    var size: Int64?
    var modified: Date?
    var items: Int?
    var expandable = false

    var entry: StorageEntry? {
        switch kind {
        case .entry(let entry): return entry
        case .area(let summary): return summary.entry
        default: return nil
        }
    }
}

struct StoragePreview {
    var map: StorageMap
    var access: [StorageArea.ID: StorageAccess]
    var summaries: [StorageAreaSummary]
    var children: [String: [StorageEntry]]
    var expanded: Set<String>
    var labels: [SessionKey: StoredSessionLabel]
    var selection: Set<String> = []
}

@MainActor
@Observable
final class AgentStorage {
    struct Notice: Equatable {
        var text: String
        var isError = false
    }

    private(set) var map: StorageMap?
    private(set) var access: [StorageArea.ID: StorageAccess] = [:]
    private(set) var summaries: [StorageAreaSummary] = []
    private(set) var children: [String: [StorageEntry]] = [:]
    private(set) var expanded: Set<String> = Set(StorageMap.agents.map(AgentStorage.agentID))
    private(set) var loading: Set<String> = []
    private(set) var failures: [String: String] = [:]
    private(set) var labels: [SessionKey: StoredSessionLabel] = [:]
    private(set) var isScanning = false
    private(set) var isTrashing = false
    private(set) var scanned = false
    @ObservationIgnored private var scannedAt: Date?
    private(set) var notice: Notice?
    var selection: Set<String> = []

    @ObservationIgnored var settings: () -> AppSettings = { AppSettings() }
    @ObservationIgnored var running: () -> Set<SessionKey> = { [] }
    @ObservationIgnored var reader: () -> StoreReader? = { nil }
    @ObservationIgnored var knownFolders: () -> [String] = { [] }
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var tokens: [String: Int] = [:]
    @ObservationIgnored private var nextToken = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var askingLabels: Set<SessionKey> = []
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var index: [String: StorageEntry] = [:]
    @ObservationIgnored private var parents: [String: String] = [:]
    @ObservationIgnored private let isLive: Bool

    init(live: Bool = true) {
        isLive = live
    }

    nonisolated static func agentID(_ source: AgentSource) -> String { "agent:" + source.rawValue }

    nonisolated static func nodeID(_ entry: StorageEntry) -> String { entry.paths.joined(separator: "\n") }

    nonisolated static func areaID(_ summary: StorageAreaSummary) -> String {
        summary.entry.map(nodeID) ?? "area:" + summary.area.id.rawValue
    }

    var total: Int64 { summaries.reduce(0) { $0 + ($1.entry?.size ?? 0) } }

    var rows: [StorageRow] {
        var rows: [StorageRow] = []
        let agents = StorageMap.agents.map { agent in (agent, summaries.filter { $0.area.agent == agent }) }
        for (agent, areas) in agents.sorted(by: { size($0.1) > size($1.1) }) {
            let id = Self.agentID(agent)
            let entries = areas.compactMap(\.entry)
            rows.append(StorageRow(id: id, depth: 0, kind: .agent(agent),
                                   size: entries.isEmpty ? nil : size(areas),
                                   modified: entries.compactMap(\.modified).max(),
                                   items: entries.isEmpty ? nil : entries.reduce(0) { $0 + $1.items },
                                   expandable: !areas.isEmpty))
            guard expanded.contains(id) else { continue }
            let ordered = areas.enumerated().sorted { left, right in
                (left.element.entry?.size ?? -1, -left.offset) > (right.element.entry?.size ?? -1, -right.offset)
            }.map(\.element)
            for summary in ordered {
                let areaID = Self.areaID(summary)
                rows.append(StorageRow(id: areaID, depth: 1, kind: .area(summary), size: summary.entry?.size,
                                       modified: summary.entry?.modified, items: summary.entry?.items,
                                       expandable: summary.entry != nil && canOpen(areaID)))
                if summary.entry != nil, expanded.contains(areaID) { appendChildren(of: areaID, depth: 2, to: &rows) }
            }
        }
        for source in StorageMap.sourcesWithoutStorage {
            rows.append(StorageRow(id: "nothing:" + source.rawValue, depth: 0, kind: .nothing(source)))
        }
        return rows
    }

    private func size(_ areas: [StorageAreaSummary]) -> Int64 {
        areas.reduce(0) { $0 + ($1.entry?.size ?? 0) }
    }

    private func appendChildren(of id: String, depth: Int, to rows: inout [StorageRow]) {
        guard let entries = children[id] else {
            if let failure = failures[id] {
                rows.append(StorageRow(id: id + "#failed", depth: depth, kind: .failed(failure)))
            } else {
                rows.append(StorageRow(id: id + "#loading", depth: depth, kind: .loading))
            }
            return
        }
        if entries.isEmpty { rows.append(StorageRow(id: id + "#empty", depth: depth, kind: .empty)) }
        for entry in entries {
            let childID = Self.nodeID(entry)
            rows.append(StorageRow(id: childID, depth: depth, kind: .entry(entry), size: entry.size,
                                   modified: entry.modified, items: entry.items,
                                   expandable: entry.isDirectory && canOpen(childID)))
            if entry.isDirectory, expanded.contains(childID) { appendChildren(of: childID, depth: depth + 1, to: &rows) }
        }
    }

    // Sample data never scans, so only rows it already has children for can open.
    private func canOpen(_ id: String) -> Bool {
        isLive || children[id] != nil
    }

    func entry(_ id: String) -> StorageEntry? { index[id] }

    var selectedEntries: [StorageEntry] {
        selection.compactMap { index[$0] }.sorted { $0.id < $1.id }
    }

    func title(of entry: StorageEntry) -> String {
        if let key = entry.session, let title = labels[key]?.title { return title }
        if entry.level == .project, let cwd = folder(ofProject: entry) { return (cwd as NSString).lastPathComponent }
        return entry.name
    }

    func folder(ofProject entry: StorageEntry) -> String? {
        guard entry.level == .project, entry.area == .claudeScratchpads || entry.area == .claudeProjects else {
            return nil
        }
        let folders = knownFolders() + labels.values.compactMap(\.cwd)
        return folders.first { StorageMap.claudeSlug(forCwd: $0) == entry.name }
    }

    func label(of entry: StorageEntry) -> StoredSessionLabel? {
        entry.session.flatMap { labels[$0] }
    }

    func area(_ id: StorageArea.ID) -> StorageArea? {
        summaries.first { $0.area.id == id }?.area ?? map?.area(id)
    }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        guard isLive else { return }
        if active {
            if scanned, let scannedAt, Date().timeIntervalSince(scannedAt) < 60 {
                for id in expanded where children[id] == nil && index[id] != nil && !id.hasPrefix("agent:") { load(id) }
            } else {
                refresh()
            }
        } else {
            cancelAll()
        }
    }

    func refresh() {
        guard isLive else { return }
        let map = StorageMap(settings: settings())
        if map != self.map {
            clear()
            self.map = map
        }
        let access = StorageGrants.access(for: map)
        self.access = access
        let scanner = StorageScanner(map: map)
        let running = running()
        let generation = generation
        isScanning = true
        run("overview") { [weak self] in
            do {
                let found = try await scanner.overview(access: access, running: running)
                guard let self, generation == self.generation else { return }
                self.summaries = found
                self.scanned = true
                self.scannedAt = Date()
                self.reindex()
                for id in self.expanded where self.index[id] != nil && !id.hasPrefix("agent:") { self.load(id) }
            } catch is CancellationError {
            } catch {
                if let self, generation == self.generation {
                    self.notice = Notice(text: "Hoply couldn't measure the folders: \(error.localizedDescription)",
                                         isError: true)
                }
            }
            if let self, generation == self.generation { self.isScanning = false }
        }
    }

    func foldersChanged() {
        guard isLive else { return }
        clear()
        if isActive { refresh() }
    }

    func toggle(_ id: String) {
        if expanded.contains(id) {
            collapse(id)
        } else {
            expand(id)
        }
    }

    func expand(_ id: String) {
        guard !expanded.contains(id) else { return }
        expanded.insert(id)
        if children[id] == nil, index[id] != nil, !id.hasPrefix("agent:") { load(id) }
    }

    func collapse(_ id: String) {
        guard expanded.contains(id) else { return }
        expanded.remove(id)
        cancel(id)
        if children[id] == nil { loading.remove(id) }
    }

    private func load(_ id: String) {
        guard isLive, let map, let entry = index[id] else { return }
        let scanner = StorageScanner(map: map)
        let access = access
        let running = running()
        let generation = generation
        loading.insert(id)
        failures[id] = nil
        run(id) { [weak self] in
            do {
                let found = try await scanner.children(of: entry, access: access, running: running)
                guard let self, generation == self.generation else { return }
                self.children[id] = found
                self.reindex()
                self.loading.remove(id)
                await self.loadLabels(found.compactMap(\.session))
            } catch is CancellationError {
                return
            } catch {
                guard let self, generation == self.generation else { return }
                self.failures[id] = error.localizedDescription
                self.loading.remove(id)
            }
        }
    }

    private func loadLabels(_ keys: [SessionKey]) async {
        let missing = Array(Set(keys.filter { labels[$0] == nil && !askingLabels.contains($0) }))
        guard !missing.isEmpty, let reader = reader() else { return }
        let generation = generation
        askingLabels.formUnion(missing)
        let found = try? await reader.sessionLabels(for: missing)
        guard generation == self.generation else { return }
        askingLabels.subtract(missing)
        guard let found, !found.isEmpty else { return }
        labels.merge(found) { _, new in new }
    }

    private func run(_ key: String, _ work: @escaping @MainActor () async -> Void) {
        tasks[key]?.cancel()
        nextToken += 1
        let token = nextToken
        tokens[key] = token
        tasks[key] = Task { [weak self] in
            await work()
            guard let self, self.tokens[key] == token else { return }
            self.tasks[key] = nil
            self.tokens[key] = nil
        }
    }

    private func cancel(_ key: String) {
        tasks[key]?.cancel()
        tasks[key] = nil
        tokens[key] = nil
    }

    private func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        tokens = [:]
        loading = []
        isScanning = false
    }

    private func clear() {
        cancelAll()
        generation += 1
        summaries = []
        children = [:]
        failures = [:]
        labels = [:]
        askingLabels = []
        selection = []
        scanned = false
        index = [:]
        parents = [:]
    }

    private func reindex() {
        var index: [String: StorageEntry] = [:]
        var parents: [String: String] = [:]
        for summary in summaries {
            guard let entry = summary.entry else { continue }
            let id = Self.nodeID(entry)
            index[id] = entry
            parents[id] = Self.agentID(summary.area.agent)
        }
        for (parent, entries) in children {
            for entry in entries {
                let id = Self.nodeID(entry)
                index[id] = entry
                parents[id] = parent
            }
        }
        self.index = index
        self.parents = parents
        let valid = selection.filter { index[$0] != nil || $0.hasPrefix("agent:") || $0.hasPrefix("nothing:") }
        if valid != selection { selection = valid }
    }

    func allowClaudeScratch() {
        guard isLive, let map else { return }
        Task {
            let message = "Allow \(Format.path(map.claudeScratch)) so Hoply can show Claude Code's scratchpads and move the ones you pick to the Trash. Claude Code keeps them outside your home folder."
            guard let picked = await AgentSetupPanels.chooseFolder(at: map.claudeScratch, message: message) else { return }
            do {
                try StorageGrants.grantClaudeScratch(picked, map: map)
                notice = nil
            } catch StorageGrantError.outsideFolder(let expected, let picked) {
                notice = Notice(text: "You picked \(Format.path(picked)), but Claude Code keeps its scratchpads in \(Format.path(expected)). Choose that folder.",
                                isError: true)
                return
            } catch {
                notice = Notice(text: "macOS didn't give Hoply access to \(Format.path(picked.path)): \(error.localizedDescription)",
                                isError: true)
                return
            }
            foldersChanged()
        }
    }

    func moveToTrash(_ entries: [StorageEntry]) {
        let chosen = StorageSelection(entries).entries
        guard !chosen.isEmpty, !isTrashing else { return }
        guard isLive, let map else {
            let paths = Set(chosen.flatMap(\.paths))
            notice = Self.notice(chosen.map { entry in
                (entry, entry.paths.map { StorageTrashResult(path: $0, outcome: .trashed) })
            }, title: title(of:))
            children = children.mapValues { $0.filter { !$0.paths.allSatisfy(paths.contains) } }
            selection = []
            reindex()
            return
        }
        isTrashing = true
        let trash = StorageTrash(map: map)
        let access = access
        let running = running()
        let generation = generation
        Task {
            let results = await trash.moveToTrash(chosen, access: access, running: running)
            isTrashing = false
            guard generation == self.generation else { return }
            let byPath = Dictionary(results.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            notice = Self.notice(chosen.map { entry in (entry, entry.paths.compactMap { byPath[$0] }) },
                                 title: title(of:))
            selection = []
            refreshAfterTrash(chosen.map(Self.nodeID))
        }
    }

    private func refreshAfterTrash(_ ids: [String]) {
        guard let map else { return }
        var reload: [String] = []
        var resize: [String] = []
        for id in ids {
            guard let parent = parents[id] else { continue }
            if !reload.contains(parent), !parent.hasPrefix("agent:") { reload.append(parent) }
            var current: String? = parent
            while let node = current, !node.hasPrefix("agent:") {
                if !resize.contains(node) { resize.append(node) }
                current = parents[node]
            }
        }
        for parent in reload { load(parent) }
        let scanner = StorageScanner(map: map)
        let access = access
        let running = running()
        let generation = generation
        let olds = resize.compactMap { id in index[id].map { (id, $0) } }
        run("resize") { [weak self] in
            for (id, old) in olds {
                guard let found = try? await scanner.entry(at: old.paths, access: access, running: running) else {
                    if Task.isCancelled { return }
                    continue
                }
                guard let self, generation == self.generation else { return }
                self.update(id, sizedLike: found)
            }
        }
    }

    private func update(_ id: String, sizedLike found: StorageEntry) {
        func resized(_ entry: StorageEntry) -> StorageEntry {
            var entry = entry
            entry.size = found.size
            entry.items = found.items
            entry.modified = found.modified
            return entry
        }
        if let index = summaries.firstIndex(where: { $0.entry.map(Self.nodeID) == id }), let entry = summaries[index].entry {
            summaries[index].entry = resized(entry)
        } else if let parent = parents[id], var siblings = children[parent],
                  let index = siblings.firstIndex(where: { Self.nodeID($0) == id }) {
            siblings[index] = resized(siblings[index])
            children[parent] = siblings.sorted { ($0.size, $1.name) > ($1.size, $0.name) }
        }
        reindex()
    }

    func dismissNotice() {
        notice = nil
    }

    static func notice(_ outcomes: [(StorageEntry, [StorageTrashResult])],
                       title: (StorageEntry) -> String) -> Notice {
        var moved: [StorageEntry] = []
        var stayed: [(String, String)] = []
        for (entry, results) in outcomes {
            let problem = results.lazy.compactMap { result -> String? in
                switch result.outcome {
                case .trashed: return nil
                case .refused(let refusal): return refusal.message
                case .failed(let reason): return reason
                }
            }.first
            if let problem {
                stayed.append((title(entry), problem))
            } else if results.count == entry.paths.count {
                moved.append(entry)
            } else {
                stayed.append((title(entry), "Hoply couldn't tell whether it moved."))
            }
        }
        var parts: [String] = []
        if !moved.isEmpty {
            let what = moved.count == 1 ? "“\(title(moved[0]))”" : "\(moved.count) items"
            parts.append("Moved \(what) to the Trash (\(Format.bytes(moved.reduce(0) { $0 + $1.size }))).")
        }
        if !stayed.isEmpty {
            let shown = stayed.prefix(3).map { "\($0.0): \($0.1)" }.joined(separator: " ")
            let more = stayed.count > 3 ? " And \(stayed.count - 3) more." : ""
            parts.append("\(stayed.count == 1 ? "1 item stayed" : "\(stayed.count) items stayed"). \(shown)\(more)")
        }
        return Notice(text: parts.joined(separator: " "), isError: !stayed.isEmpty)
    }

    func show(_ preview: StoragePreview) {
        map = preview.map
        access = preview.access
        summaries = preview.summaries
        children = preview.children
        expanded = preview.expanded
        labels = preview.labels
        scanned = true
        reindex()
        selection = preview.selection
    }
}
