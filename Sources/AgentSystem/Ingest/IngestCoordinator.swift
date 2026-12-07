import AgentKit
import Foundation
import os

public struct IngestUpdate: Sendable, Equatable {
    public var progress: IngestProgress
    public var changedSessions: Set<SessionKey>
    public var models: [SessionKey: String] = [:]
    public var limits: [LimitSample] = []
    public var previousLimits: [LimitKind: LimitSample] = [:]
    public var subagents: [SubagentActivity] = []
}

public actor IngestCoordinator {
    public nonisolated let updates: AsyncStream<IngestUpdate>
    public private(set) var progress = IngestProgress()

    private let continuation: AsyncStream<IngestUpdate>.Continuation
    private let store: Store
    private let claude: ClaudeTranscriptIngester?
    private let copilot: CopilotStoreIngester?
    private let codex: CodexRolloutIngester?
    private let copilotEvents: CopilotEventsIngester?
    private let antigravity: AntigravityTranscriptIngester?
    private let antigravityUsage: AntigravityUsageReader?
    private let antigravityUsageInterval: TimeInterval
    private let watch: Bool
    private let rescanInterval: Duration
    private let copilotPollInterval: Duration
    private let copilotBatchSize: Int
    private let chunkBytes: Int
    private var cursors: [String: FileCursor] = [:]
    private var codexStates: [String: CodexRolloutState] = [:]
    private var copilotEventStates: [String: CopilotEventsState] = [:]
    private var reportedModels: [SessionKey: String] = [:]
    private var pendingModels: [SessionKey: String] = [:]
    private var pendingLimits: [LimitSample] = []
    private var pendingPreviousLimits: [LimitKind: LimitSample] = [:]
    private var pendingLimitKinds: Set<LimitKind> = []
    private var pendingSubagents: [SubagentActivity] = []
    private var codexTitles: [String: String] = [:]
    private var sessionIndexCursor: FileCursor?
    private var sessionIndexWatcher: DirectoryWatcher?
    private var rolloutsRead = false
    private var pending: [String] = []
    private var backfillRemaining: Set<String> = []
    private var pendingChanges: Set<SessionKey> = []
    private var draining = false
    private var cursorResets = 0
    private var started = false
    private var stopped = false
    private var runGeneration = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var watcher: DirectoryWatcher?
    private var rescanTask: Task<Void, Never>?
    private var lastEmit: ContinuousClock.Instant?
    private var copilotCursor: FileCursor?
    private var copilotSignature: CopilotStoreIngester.Signature?
    private var copilotSessions: [String: CopilotSession] = [:]
    private var copilotPolling = false
    private var copilotTask: Task<Void, Never>?
    private var recording = 0
    private var telemetryCwds: [SessionKey: String] = [:]
    private var failingFiles: Set<String> = []
    private var antigravityConversations: [String: AntigravityConversationInfo] = [:]
    private var antigravityIndexStat: [FileStat?]?
    private var antigravityWithoutCwd: Set<String> = []
    private var antigravityPlaces: [String: String] = [:]
    private var antigravityUsageReading = false
    private var antigravityUsageReadAt: Date?
    private var antigravityUsageTimer: Task<Void, Never>?
    private var antigravityUsageFailing = false

    public static let antigravityActiveWindow: TimeInterval = 15 * 60

    public init(store: Store, claude: ClaudeTranscriptIngester? = ClaudeTranscriptIngester(),
                copilot: CopilotStoreIngester? = nil, codex: CodexRolloutIngester? = nil,
                copilotEvents: CopilotEventsIngester? = nil, antigravity: AntigravityTranscriptIngester? = nil,
                antigravityUsage: AntigravityUsageReader? = nil, antigravityUsageInterval: TimeInterval = 600,
                watch: Bool = true,
                rescanInterval: Duration = .seconds(60),
                copilotPollInterval: Duration = .seconds(10), copilotBatchSize: Int = 500, chunkBytes: Int = 4 << 20) {
        self.store = store
        self.claude = claude
        self.copilot = copilot
        self.codex = codex
        self.copilotEvents = copilotEvents
        self.antigravity = antigravity
        self.antigravityUsage = antigravityUsage
        self.antigravityUsageInterval = antigravityUsageInterval
        self.watch = watch
        self.rescanInterval = rescanInterval
        self.copilotPollInterval = copilotPollInterval
        self.copilotBatchSize = max(copilotBatchSize, 1)
        self.chunkBytes = chunkBytes
        (updates, continuation) = AsyncStream.makeStream(of: IngestUpdate.self)
    }

    deinit {
        watcher?.stop()
        sessionIndexWatcher?.stop()
        rescanTask?.cancel()
        copilotTask?.cancel()
        antigravityUsageTimer?.cancel()
        continuation.finish()
    }

    public func start() async {
        guard !started else { return }
        started = true
        stopped = false
        let generation = runGeneration
        do {
            cursors = try await fileCursors()
            if let copilot { copilotCursor = try await store.cursors(source: .copilotCLI)[copilot.databasePath] }
        } catch {
            progress.lastError = "Could not read ingest cursors: \(error)"
            Log.ingest.error("Reading ingest cursors failed: \(Log.code(of: error), privacy: .public)")
        }
        guard generation == runGeneration else { return }
        await refreshSessionIndex()
        await refreshAntigravityIndex()
        await seedAntigravityPlaces()
        if watch {
            startWatcher()
            let interval = rescanInterval
            rescanTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled, let self else { return }
                    await self.rescan()
                }
            }
            if copilot != nil {
                let interval = copilotPollInterval
                copilotTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled, let self else { return }
                        await self.pollCopilot()
                    }
                }
            }
        }
        // Runs at the backfill's first suspension, so its progress update still comes first.
        let initialPoll = Task { await self.pollCopilot() }
        await backfill()
        await initialPoll.value
    }

    public func stop() async {
        stopped = true
        started = false
        runGeneration += 1
        watcher?.stop()
        watcher = nil
        sessionIndexWatcher?.stop()
        sessionIndexWatcher = nil
        rescanTask?.cancel()
        rescanTask = nil
        copilotTask?.cancel()
        copilotTask = nil
        antigravityUsageTimer?.cancel()
        antigravityUsageTimer = nil
        pending.removeAll()
        if isBusy {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        backfillRemaining.removeAll()
        if progress.isBackfilling {
            progress.isBackfilling = false
            emit(force: true)
        }
    }

    public func tailTranscript(atPath path: String) async {
        var canonical = ClaudeTranscriptIngester.canonical(path)
        if let ledgerPath = antigravity?.ledgerPath(for: canonical) { canonical = ledgerPath }
        guard !stopped, isLedgerFile(canonical) else { return }
        pending.removeAll { $0 == canonical }
        pending.insert(canonical, at: 0)
        await drain()
    }

    public func tailCopilotSessions(_ ids: [String]) async {
        guard let copilotEvents else { return }
        for path in ids.compactMap(copilotEvents.eventsPath) where FileTailer.status(of: path) != nil {
            await tailTranscript(atPath: path)
        }
    }

    public func rescan() async {
        guard !stopped else { return }
        if watch, watcher?.isRunning != true { startWatcher() }
        await refreshSessionIndex()
        await refreshAntigravityIndex()
        for file in discover() where needsWork(file) { enqueue(file.path) }
        await drain()
    }

    public func reindex() async {
        guard !stopped else { return }
        cursorResets += 1
        // New polls wait for the reset; one already running must not save its cursor or signature after it.
        while copilotPolling { try? await Task.sleep(for: .milliseconds(10)) }
        var reset = false
        do {
            if claude != nil { try await store.resetCursors(source: .claudeCode) }
            if codex != nil { try await store.resetCursors(source: .codexCLI) }
            if copilot != nil || copilotEvents != nil { try await store.resetCursors(source: .copilotCLI) }
            if antigravity != nil { try await store.resetCursors(source: .antigravityCLI) }
            cursors = try await fileCursors()
            codexStates = [:]
            copilotEventStates = [:]
            sessionIndexCursor = nil
            codexTitles = [:]
            antigravityIndexStat = nil
            antigravityConversations = [:]
            antigravityWithoutCwd = []
            if let copilot {
                copilotCursor = try await store.cursors(source: .copilotCLI)[copilot.databasePath]
                copilotSignature = nil
                copilotSessions = [:]
            }
            reset = true
        } catch {
            progress.lastError = "Reindex failed: \(error)"
            Log.ingest.error("Reindex failed: \(Log.code(of: error), privacy: .public)")
            emit(force: true)
        }
        cursorResets -= 1
        resumeIdleWaiters()
        if reset {
            await refreshSessionIndex()
            await refreshAntigravityIndex()
            await pollCopilot()
            await backfill()
        }
    }

    public func waitUntilIdle() async {
        while isBusy || !pending.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Copilot CLI

    public func pollCopilot() async {
        guard let copilot, started, !stopped, !copilotPolling, cursorResets == 0 else { return }
        let signature = copilot.signature()
        guard signature != copilotSignature else { return }
        copilotPolling = true
        let generation = runGeneration
        let previous = progress.copilot
        var status: CopilotStoreStatus
        do {
            let schemaVersion = try await readCopilot(copilot, signature: signature, generation: generation)
            status = .ready(schemaVersion: schemaVersion)
            if generation == runGeneration { copilotSignature = signature }
        } catch let error as CopilotStoreError {
            switch error {
            case .notFound:
                status = .notFound
                copilotSignature = signature
            case .unsupported(let detail):
                status = .unsupported(detail)
                copilotSignature = signature
            case .changedWhileReading:
                status = progress.copilot
            }
        } catch {
            status = .failed("\(error)")
        }
        copilotPolling = false
        resumeIdleWaiters()
        progress.copilot = status
        if previous != status {
            switch status {
            case .unsupported(let detail):
                Log.ingest.error("Copilot CLI store schema unsupported: \(detail, privacy: .public)")
            case .failed(let detail):
                Log.ingest.error("Reading the Copilot CLI store failed: \(detail, privacy: .private)")
            default:
                break
            }
        }
        if previous != status || !pendingChanges.isEmpty { emit(force: true) }
    }

    private func readCopilot(_ copilot: CopilotStoreIngester, signature: CopilotStoreIngester.Signature,
                             generation: Int) async throws -> Int? {
        let connection = try copilot.open()
        let database = signature.database ?? FileStat(inode: 0, size: 0, modified: .distantPast)
        var after = copilotCursor?.offset ?? 0
        if let cursor = copilotCursor, cursor.inode != database.inode { after = 0 }
        if try connection.maxEventID() < after { after = 0 }
        while !stopped, generation == runGeneration {
            let events = try connection.events(after: after, limit: copilotBatchSize)
            guard let last = events.last else { break }
            let sessions = try connection.sessions(ids: Array(Set(events.map(\.sessionID))))
            let file = FileCursor(inode: database.inode, size: database.size, offset: last.id, headHash: 0)
            let changed = try await store.apply(CopilotUsageMapper.batch(events: events, sessions: sessions),
                                                cursor: IngestCursor(source: .copilotCLI, path: copilot.databasePath,
                                                                     file: file))
            after = last.id
            copilotCursor = file
            pendingChanges.formUnion(changed)
            copilotSessions.merge(sessions) { _, new in new }
            if events.count < copilotBatchSize { break }
        }
        guard !stopped, generation == runGeneration else { return connection.schemaVersion }
        let moved = try connection.sessions().values.filter { copilotSessions[$0.id] != $0 }.sorted { $0.id < $1.id }
        if !moved.isEmpty {
            pendingChanges.formUnion(try await store.apply(LedgerBatch(sessions: moved.map {
                CopilotUsageMapper.sessionUpdate($0)
            }, origin: CopilotUsageMapper.keyPrefix)))
            for session in moved { copilotSessions[session.id] = session }
        }
        return connection.schemaVersion
    }

    // MARK: - Telemetry

    public func record(_ usage: [UsageRecord], prompts: [PromptRecord] = []) async {
        var records = usage.filter { UsageAuthority.persistsTelemetry(from: $0.source) }
        var prompts = prompts.filter { UsageAuthority.persistsTelemetry(from: $0.source) }
        guard !(records.isEmpty && prompts.isEmpty), !stopped else { return }
        recording += 1
        for record in records {
            if let cwd = record.cwd { telemetryCwds[SessionKey(source: record.source, id: record.sessionID)] = cwd }
        }
        for prompt in prompts {
            if let cwd = prompt.cwd { telemetryCwds[prompt.session] = cwd }
        }
        func place(_ key: SessionKey, pid: Int32?, at time: Date) -> String? {
            if let known = telemetryCwds[key] { return known }
            guard let pid, let cwd = ProcessDirectory.cwd(of: pid, notStartedAfter: time) else { return nil }
            telemetryCwds[key] = cwd
            return cwd
        }
        for index in records.indices where records[index].cwd == nil {
            records[index].cwd = place(SessionKey(source: records[index].source, id: records[index].sessionID),
                                       pid: records[index].processID, at: records[index].timestamp)
        }
        for index in prompts.indices where prompts[index].cwd == nil {
            prompts[index].cwd = place(prompts[index].session, pid: prompts[index].processID,
                                       at: prompts[index].timestamp)
        }
        do {
            pendingChanges.formUnion(try await store.apply(TelemetryUsage.ledgerBatch(records, prompts: prompts)))
        } catch {
            progress.lastError = "Telemetry usage: \(error)"
            Log.ingest.error("Storing telemetry usage failed: \(Log.code(of: error), privacy: .public)")
        }
        recording -= 1
        resumeIdleWaiters()
        emit(force: true)
    }

    public func noteChanged(_ sessions: Set<SessionKey>) {
        pendingChanges.formUnion(sessions)
        emit(force: true)
    }

    // MARK: - Work queue

    private func backfill() async {
        guard !stopped else { return }
        let work = discover().filter(needsWork)
        backfillRemaining = Set(work.map(\.path))
        progress = IngestProgress(filesDone: 0, filesTotal: work.count, bytesDone: 0,
                                  bytesTotal: work.reduce(0) { $0 + unreadBytes($1) }, isBackfilling: !work.isEmpty,
                                  lastError: progress.lastError, copilot: progress.copilot)
        emit(force: true)
        for file in work { enqueue(file.path) }
        await drain()
    }

    private func enqueue(_ path: String) {
        if !stopped, !pending.contains(path) { pending.append(path) }
    }

    private func drain() async {
        guard !draining, !stopped else { return }
        draining = true
        repeat {
            while !pending.isEmpty, !stopped {
                await process(pending.removeFirst())
            }
            // The index may not exist yet (no watcher), and Codex names a thread after its first turn.
            if rolloutsRead, !stopped {
                rolloutsRead = false
                await refreshSessionIndex()
            }
        } while !pending.isEmpty && !stopped
        draining = false
        resumeIdleWaiters()
        if progress.isBackfilling, backfillRemaining.isEmpty { progress.isBackfilling = false }
        emit(force: true)
    }

    private var isBusy: Bool { draining || cursorResets > 0 || copilotPolling || recording > 0 }

    private func resumeIdleWaiters() {
        guard !isBusy else { return }
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func process(_ path: String) async {
        let inBackfill = backfillRemaining.contains(path)
        let isRollout = codex?.isRollout(path) ?? false
        let isCopilotEvents = copilotEvents?.isEventsFile(path) ?? false
        let antigravityID = antigravity?.isTranscript(path) == true
            ? AntigravityTranscriptParser.conversationID(fromPath: path) : nil
        if antigravityID != nil { await refreshAntigravityIndex() }
        var cursor = cursors[path]
        do {
            while true {
                guard let chunk = try FileTailer.read(path: path, from: cursor, maxBytes: chunkBytes) else { break }
                if chunk.lines.isEmpty, chunk.cursor == cursor { break }
                var batch: LedgerBatch
                var codexState: CodexRolloutState?
                var copilotState: CopilotEventsState?
                if isRollout {
                    var state = chunk.startOffset == 0
                        ? CodexRolloutState(path: path) : try rolloutState(path, upTo: chunk.startOffset)
                    batch = CodexRolloutParser.batch(lines: chunk.lines, state: &state, transcriptPath: path,
                                                     startsAtFileStart: chunk.startOffset == 0)
                    nameSessions(&batch)
                    codexState = state
                } else if isCopilotEvents {
                    let workspace = copilotEvents?.workspace(forEventsFile: path)
                    var state = chunk.startOffset == 0
                        ? CopilotEventsState(path: path)
                        : try copilotEventsState(path, upTo: chunk.startOffset, workspace: workspace)
                    batch = CopilotEventsParser.batch(lines: chunk.lines, state: &state, workspace: workspace)
                    copilotState = state
                } else if let antigravityID {
                    var conversation = antigravityConversations[antigravityID] ?? AntigravityConversationInfo()
                    if conversation.cwd == nil { conversation.cwd = antigravityPlaces[antigravityID] }
                    batch = AntigravityTranscriptParser.batch(lines: chunk.lines, conversationID: antigravityID,
                                                              transcriptPath: path,
                                                              startsAtFileStart: chunk.startOffset == 0,
                                                              conversation: conversation)
                    if conversation.cwd == nil {
                        antigravityWithoutCwd.insert(antigravityID)
                    } else {
                        antigravityWithoutCwd.remove(antigravityID)
                    }
                } else {
                    batch = ClaudeTranscriptIngester.batch(lines: chunk.lines, path: path, startOffset: chunk.startOffset)
                    if chunk.startOffset == 0, let info = ClaudeTranscriptIngester.subagentInfo(forTranscript: path) {
                        batch.subagents = [info]
                    }
                }
                // If work stops before the end, `needsWork` must still see the rest of the file as unread.
                var committed = chunk.cursor
                if !chunk.atEnd { committed.size = committed.offset }
                let source: AgentSource = isRollout ? .codexCLI : isCopilotEvents ? .copilotCLI
                    : antigravityID != nil ? .antigravityCLI : .claudeCode
                let applied = try await store.commit(batch, cursor: IngestCursor(source: source, path: path,
                                                                                 file: committed))
                let changed = applied.sessions
                cursor = committed
                cursors[path] = committed
                if let codexState {
                    codexStates[path] = codexState
                    rolloutsRead = true
                    noteLimits(batch.limits, previous: applied.previousLimits)
                    if !inBackfill { noteSubagents(batch.activity) }
                }
                if let copilotState {
                    copilotEventStates[path] = copilotState
                    noteModel(copilotState)
                }
                if antigravityID != nil, !batch.usage.isEmpty { noteAntigravityActivity(path) }
                pendingChanges.formUnion(changed)
                if inBackfill {
                    progress.bytesDone += chunk.bytesConsumed
                    emit()
                }
                if stopped { return }
                if chunk.atEnd || chunk.bytesConsumed == 0 { break }
            }
            if failingFiles.remove(path) != nil {
                Log.ingest.notice("Reading \(path, privacy: .private) works again")
            }
        } catch {
            progress.lastError = "\(URL(fileURLWithPath: path).lastPathComponent): \(error)"
            // Once per file until it reads again: the 60 s rescan retries an unreadable file forever.
            if failingFiles.insert(path).inserted {
                Log.ingest.error("""
                    Reading \(path, privacy: .private) failed: \(Log.code(of: error), privacy: .public) \
                    (\(String(describing: error), privacy: .private))
                    """)
            }
        }
        if inBackfill {
            backfillRemaining.remove(path)
            progress.filesDone += 1
            emit()
        }
    }

    private func fileCursors() async throws -> [String: FileCursor] {
        var result: [String: FileCursor] = [:]
        if claude != nil { result = try await store.cursors(source: .claudeCode) }
        if codex != nil { result.merge(try await store.cursors(source: .codexCLI)) { claude, _ in claude } }
        if antigravity != nil { result.merge(try await store.cursors(source: .antigravityCLI)) { claude, _ in claude } }
        if let copilotEvents {
            let events = try await store.cursors(source: .copilotCLI).filter { copilotEvents.isEventsFile($0.key) }
            result.merge(events) { claude, _ in claude }
        }
        return result
    }

    private func discover() -> [ClaudeTranscriptIngester.TranscriptFile] {
        ((claude?.discover() ?? []) + (codex?.discover() ?? []) + (copilotEvents?.discover() ?? [])
            + (antigravity?.discover() ?? []))
            .sorted { $0.stat.modified > $1.stat.modified }
    }

    private func isLedgerFile(_ path: String) -> Bool {
        (claude?.isTranscript(path) ?? false) || (codex?.isRollout(path) ?? false)
            || (copilotEvents?.isEventsFile(path) ?? false) || (antigravity?.isTranscript(path) ?? false)
    }

    private func copilotEventsState(_ path: String, upTo offset: Int64,
                                    workspace: CopilotWorkspace?) throws -> CopilotEventsState {
        if let known = copilotEventStates[path] { return known }
        var state = CopilotEventsState(path: path)
        if let head = try FileTailer.read(path: path, from: nil, maxBytes: Int(offset)) {
            _ = CopilotEventsParser.batch(lines: head.lines, state: &state, workspace: workspace)
        }
        return state
    }

    private func noteLimits(_ samples: [LimitSample], previous: [LimitKind: LimitSample]) {
        let now = Date()
        let fresh = samples.filter { now.timeIntervalSince($0.ts) <= NotificationPolicy.limitAlertFreshness }
        guard !fresh.isEmpty else { return }
        // The first batch's `previous` stands for the whole update: a later one already holds the earlier readings.
        for kind in Set(fresh.map(\.kind)) where pendingLimitKinds.insert(kind).inserted {
            pendingPreviousLimits[kind] = previous[kind]
        }
        pendingLimits += fresh
    }

    private func noteSubagents(_ activity: [SubagentActivity]) {
        let now = Date()
        pendingSubagents += activity.filter { now.timeIntervalSince($0.time) <= SubagentActivity.freshness }
    }

    // MARK: - Codex session index

    private func nameSessions(_ batch: inout LedgerBatch) {
        for index in batch.sessions.indices where batch.sessions[index].title == nil {
            guard let name = codexTitles[batch.sessions[index].key.id], !name.isEmpty else { continue }
            batch.sessions[index].title = name
            batch.sessions[index].titleRank = CodexSessionIndex.titleRank
        }
    }

    private func refreshSessionIndex() async {
        guard let codex, !stopped else { return }
        let path = codex.sessionIndexPath
        if watch, sessionIndexWatcher?.isRunning != true { startSessionIndexWatcher(path) }
        guard let stat = FileTailer.status(of: path) else { return }
        if let known = sessionIndexCursor, known.inode == stat.inode, known.size == stat.size { return }
        var names = codexTitles
        var touched = Set<String>()
        var cursor = sessionIndexCursor
        do {
            while let chunk = try FileTailer.read(path: path, from: cursor, maxBytes: chunkBytes) {
                if chunk.didReset {
                    var rebuilt: [String: String] = [:]
                    CodexSessionIndex.apply(lines: chunk.lines, to: &rebuilt)
                    touched.formUnion(Set(rebuilt.keys).union(names.keys).filter { rebuilt[$0] != names[$0] })
                    names = rebuilt
                } else {
                    touched.formUnion(CodexSessionIndex.apply(lines: chunk.lines, to: &names))
                }
                cursor = chunk.cursor
                if chunk.atEnd || chunk.bytesConsumed == 0 { break }
            }
        } catch {
            progress.lastError = "session_index.jsonl: \(error)"
            Log.ingest.error("Reading Codex session_index.jsonl failed: \(Log.code(of: error), privacy: .public)")
            return
        }
        codexTitles = names
        sessionIndexCursor = cursor
        let titles = CodexSessionIndex.titles(names, ids: touched)
        guard !titles.isEmpty else { return }
        do {
            pendingChanges.formUnion(try await store.applyTitles(titles, source: .codexCLI,
                                                                 rank: CodexSessionIndex.titleRank))
        } catch {
            progress.lastError = "Codex titles: \(error)"
            Log.ingest.error("Storing Codex titles failed: \(Log.code(of: error), privacy: .public)")
        }
    }

    // The file, not the Codex folder (its SQLite logs churn). FSEvents sees a file only once it exists, so a
    // missing index is picked up by the rescan.
    private func startSessionIndexWatcher(_ path: String) {
        guard FileTailer.status(of: path) != nil else { return }
        let watcher = DirectoryWatcher(paths: [path], latency: 0.5) { [weak self] _ in
            Task { await self?.sessionIndexChanged() }
        }
        if watcher.start() { sessionIndexWatcher = watcher }
    }

    private func sessionIndexChanged() async {
        await refreshSessionIndex()
        if !pendingChanges.isEmpty { emit(force: true) }
    }

    // MARK: - Antigravity

    private func refreshAntigravityIndex() async {
        guard let antigravity, !stopped else { return }
        let stat = antigravity.indexFiles.map(FileTailer.status(of:))
        guard stat != antigravityIndexStat, let parsed = antigravity.conversations() else { return }
        antigravityIndexStat = stat
        let previous = antigravityConversations
        antigravityConversations = parsed
        let titles = parsed.compactMapValues(\.title).filter { previous[$0.key]?.title != $0.value }
        if !titles.isEmpty {
            do {
                pendingChanges.formUnion(try await store.applyTitles(titles, source: .antigravityCLI,
                                                                     rank: AntigravityTranscriptParser.titleRank))
            } catch {
                progress.lastError = "Antigravity titles: \(error)"
                Log.ingest.error("Storing Antigravity titles failed: \(Log.code(of: error), privacy: .public)")
            }
        }
        // Rows read before the folder was known have no project: read those transcripts again from the start.
        for id in antigravityWithoutCwd.sorted() where parsed[id]?.cwd != nil {
            antigravityWithoutCwd.remove(id)
            let path = antigravity.transcriptPath(conversationID: id)
            cursors[path] = nil
            enqueue(path)
        }
    }

    // A hook's `cwd` is the agent's folder; interactive conversations name none in `agy`'s own files.
    public func notePlaces(_ places: [SessionKey: String]) async {
        guard let antigravity, !stopped else { return }
        var updates: [SessionUpdate] = []
        for (key, cwd) in places where key.source == .antigravityCLI && cwd.hasPrefix("/")
            && antigravityPlaces[key.id] != cwd {
            antigravityPlaces[key.id] = cwd
            if antigravityConversations[key.id]?.cwd == nil { updates.append(SessionUpdate(key: key, cwd: cwd)) }
        }
        guard !updates.isEmpty else { return }
        do {
            pendingChanges.formUnion(try await store.apply(LedgerBatch(sessions: updates)))
        } catch {
            progress.lastError = "Antigravity folders: \(error)"
            Log.ingest.error("Storing Antigravity folders failed: \(Log.code(of: error), privacy: .public)")
        }
        for update in updates where antigravityWithoutCwd.remove(update.key.id) != nil {
            let path = antigravity.transcriptPath(conversationID: update.key.id)
            cursors[path] = nil
            enqueue(path)
        }
        await drain()
    }

    // After a relaunch: the folders hooks gave earlier, and the rows that were read before one was known.
    private func seedAntigravityPlaces() async {
        guard let antigravity, !stopped else { return }
        do {
            let stored = try await store.places(source: .antigravityCLI)
            antigravityPlaces.merge(stored.cwds) { current, _ in current }
            for id in stored.unplaced {
                guard (antigravityConversations[id]?.cwd ?? antigravityPlaces[id]) != nil else {
                    antigravityWithoutCwd.insert(id)
                    continue
                }
                cursors[antigravity.transcriptPath(conversationID: id)] = nil
            }
        } catch {
            Log.ingest.error("Reading Antigravity folders failed: \(Log.code(of: error), privacy: .public)")
        }
    }

    private func noteAntigravityActivity(_ path: String) {
        guard antigravityUsage != nil, let modified = FileTailer.status(of: path)?.modified,
              Date().timeIntervalSince(modified) <= Self.antigravityActiveWindow else { return }
        scheduleAntigravityUsage()
    }

    // One `agy usage` at a time and at most one per interval; activity during the wait rides on the pending read.
    private func scheduleAntigravityUsage() {
        guard !stopped, !antigravityUsageReading, antigravityUsageTimer == nil else { return }
        let wait = antigravityUsageReadAt.map { max(0, antigravityUsageInterval - Date().timeIntervalSince($0)) } ?? 0
        antigravityUsageTimer = Task { [weak self] in
            if wait > 0 {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            }
            await self?.readAntigravityUsage()
        }
    }

    private func readAntigravityUsage() async {
        antigravityUsageTimer = nil
        guard let reader = antigravityUsage, !stopped, !antigravityUsageReading else { return }
        antigravityUsageReading = true
        antigravityUsageReadAt = Date()
        let generation = runGeneration
        let samples = await reader.read()
        antigravityUsageReading = false
        guard generation == runGeneration, !stopped else { return }
        guard let samples, !samples.isEmpty else {
            if !antigravityUsageFailing { Log.ingest.notice("Reading Antigravity limits with agy usage failed") }
            antigravityUsageFailing = true
            return
        }
        if antigravityUsageFailing {
            antigravityUsageFailing = false
            Log.ingest.notice("Reading Antigravity limits with agy usage works again")
        }
        do {
            let applied = try await store.commit(LedgerBatch(limits: samples))
            noteLimits(samples, previous: applied.previousLimits)
            emit(force: true)
        } catch {
            progress.lastError = "Antigravity limits: \(error)"
            Log.ingest.error("Storing Antigravity limits failed: \(Log.code(of: error), privacy: .public)")
        }
    }

    private func noteModel(_ state: CopilotEventsState) {
        let key = SessionKey(source: .copilotCLI, id: state.sessionID)
        guard let model = state.model, reportedModels[key] != model else { return }
        reportedModels[key] = model
        pendingModels[key] = model
    }

    // A tail that starts mid-file after a relaunch needs the model and ids from the lines before it.
    private func rolloutState(_ path: String, upTo offset: Int64) throws -> CodexRolloutState {
        if let known = codexStates[path] { return known }
        var state = CodexRolloutState(path: path)
        if let head = try FileTailer.read(path: path, from: nil, maxBytes: Int(offset)) {
            _ = CodexRolloutParser.batch(lines: head.lines, state: &state, transcriptPath: path, startsAtFileStart: true)
        }
        return state
    }

    private func needsWork(_ file: ClaudeTranscriptIngester.TranscriptFile) -> Bool {
        guard let cursor = cursors[file.path] else { return true }
        return cursor.inode != file.stat.inode || cursor.size != file.stat.size
    }

    private func unreadBytes(_ file: ClaudeTranscriptIngester.TranscriptFile) -> Int64 {
        guard let cursor = cursors[file.path], cursor.inode == file.stat.inode, file.stat.size >= cursor.offset else {
            return file.stat.size
        }
        return file.stat.size - cursor.offset
    }

    private func filesChanged(_ paths: [String]) async {
        for path in paths where isLedgerFile(path) { enqueue(path) }
        await drain()
    }

    private func startWatcher() {
        let paths = ((claude.map { [$0.projectsDirectory] } ?? []) + (codex?.watchedDirectories ?? [])
                     + (copilotEvents?.watchedDirectories ?? []) + (antigravity?.watchedDirectories ?? []))
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return }
        let watcher = DirectoryWatcher(paths: paths, latency: 0.5) { [weak self] paths in
            Task { await self?.filesChanged(paths) }
        }
        if watcher.start() { self.watcher = watcher }
    }

    private func emit(force: Bool = false) {
        let now = ContinuousClock.now
        if !force, let lastEmit, now - lastEmit < .milliseconds(250) { return }
        lastEmit = now
        continuation.yield(IngestUpdate(progress: progress, changedSessions: pendingChanges, models: pendingModels,
                                        limits: pendingLimits.sorted { ($0.ts, $0.kind) < ($1.ts, $1.kind) },
                                        previousLimits: pendingPreviousLimits, subagents: pendingSubagents))
        pendingChanges = []
        pendingModels = [:]
        pendingLimits = []
        pendingPreviousLimits = [:]
        pendingLimitKinds = []
        pendingSubagents = []
    }
}
