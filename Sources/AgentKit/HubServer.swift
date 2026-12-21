#if canImport(Network)
import Foundation
import Network

public final class HubServer: @unchecked Sendable {
    public enum Status: Equatable, Sendable {
        case stopped
        case listening(UInt16)
        case portInUse(UInt16)
        case failed(String)
    }

    public var onEvents: (@Sendable ([AgentEvent]) -> Void)?
    public var onUsage: (@Sendable ([UsageRecord]) -> Void)?
    public var onPrompts: (@Sendable ([PromptRecord]) -> Void)?
    public var onStatus: (@Sendable (Status) -> Void)?
    public var onNote: (@Sendable (String) -> Void)?
    public var onApproval: (@Sendable (ApprovalRequest, [AgentEvent]) -> Void)?
    public var onApprovalClosed: (@Sendable (String) -> Void)?
    public var onReply: (@Sendable (TurnReplyRequest, [AgentEvent]) -> Void)?
    public var onReplyClosed: (@Sendable (String) -> Void)?
    public var onToolCall: (@Sendable (MCPToolCall, @escaping @Sendable (MCPToolResult) -> Void) -> Void)?

    private let queue = DispatchQueue(label: "hoply.hub")
    private let version: String
    private let toolCallLimit: TimeInterval
    private var router: HubRouter
    private var listener: NWListener?
    private var holdsApprovals = false
    private var holdsReplies = false
    private var budgetBlocks = BudgetBlocks.none
    private var held: [String: Held] = [:]
    private var toolCalls: [UInt64: ToolCall] = [:]
    private var lastToolCall: UInt64 = 0

    private enum Hold {
        case approval
        case reply
    }

    private struct Held {
        let hold: Hold
        let connection: NWConnection
        let expiry: DispatchWorkItem
        let release: HTTPResponse
    }

    private struct ToolCall {
        let call: MCPServer.PendingCall
        let connection: NWConnection
        let expiry: DispatchWorkItem
    }

    public static let toolCallLimit: TimeInterval = 10

    public init(version: String? = nil, toolCallLimit: TimeInterval = HubServer.toolCallLimit) {
        self.version = version ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        self.toolCallLimit = toolCallLimit
        router = HubRouter(version: self.version)
    }

    public func start(port: UInt16) {
        queue.async { [weak self] in self?.startOnQueue(port: port) }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.releaseAll()
            self?.stopToolCalls()
            self?.listener?.cancel()
            self?.listener = nil
            self?.onStatus?(.stopped)
        }
    }

    public func setHoldsApprovals(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            holdsApprovals = enabled
            if !enabled { releaseAll(.approval) }
        }
    }

    public func setHoldsReplies(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            holdsReplies = enabled
            if !enabled { releaseAll(.reply) }
        }
    }

    public func setBudgetBlocks(_ blocks: BudgetBlocks) {
        queue.async { [weak self] in self?.budgetBlocks = blocks }
    }

    public func resolve(_ id: String, _ decision: ApprovalDecision) {
        queue.async { [weak self] in
            self?.finish(id, with: PermissionApproval.response(decision), only: .approval, notify: false)
        }
    }

    public func answer(_ id: String, text: String?) {
        queue.async { [weak self] in self?.finish(id, with: TurnReply.response(text), only: .reply, notify: false) }
    }

    public func release(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        queue.async { [weak self] in
            for id in ids { self?.finish(id, notify: false) }
        }
    }

    private func startOnQueue(port: UInt16) {
        listener?.cancel()
        listener = nil
        router = HubRouter(port: Int(port), version: version)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onStatus?(.failed("Invalid port \(port)"))
            return
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Loopback interface only (127.0.0.1 and ::1): nothing on the network can reach this listener.
        parameters.requiredInterfaceType = .loopback
        do {
            let listener = try NWListener(using: parameters, on: nwPort)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    self?.onStatus?(.listening(port))
                case .failed(let error):
                    self?.onStatus?(HubServer.status(for: error, port: port))
                    listener?.cancel()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            onStatus?(.failed(error.localizedDescription))
        }
    }

    static func status(for error: NWError, port: UInt16) -> Status {
        if case .posix(let code) = error, code == .EADDRINUSE { return .portInUse(port) }
        return .failed(error.localizedDescription)
    }

    private func accept(_ connection: NWConnection) {
        if case .hostPort(let host, _) = connection.endpoint, !HubServer.isLoopback(host) {
            connection.cancel()
            return
        }
        connection.stateUpdateHandler = { state in
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data(), sentContinue: false)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func isLoopback(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || "\(address)".hasSuffix("127.0.0.1")
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }

    private func receive(on connection: NWConnection, buffer: Data, sentContinue: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data, !data.isEmpty { buffer.append(data) }

            switch HTTPRequestParser.parse(buffer) {
            case .complete(let request):
                var outcome = self.router.handle(request)
                if let preTool = outcome.preTool, !self.budgetBlocks.isEmpty,
                   let denial = BudgetGate.response(for: preTool, blocks: self.budgetBlocks,
                                                    realPath: HubServer.realPath) {
                    outcome.response = denial
                }
                if let approval = outcome.approval, self.holdsApprovals, let onApproval = self.onApproval {
                    self.hold(approval.id, .approval, on: connection, limit: PermissionApproval.holdLimit,
                              release: PermissionApproval.response(nil))
                    onApproval(approval, outcome.events)
                    return
                }
                if let reply = outcome.reply, self.holdsReplies, let onReply = self.onReply {
                    self.hold(reply.id, .reply, on: connection, limit: TurnReply.holdLimit,
                              release: TurnReply.response(nil))
                    onReply(reply, outcome.events)
                    return
                }
                if let call = outcome.toolCall, let onToolCall = self.onToolCall {
                    self.ask(onToolCall, for: call, on: connection)
                    return
                }
                if !outcome.events.isEmpty { self.onEvents?(outcome.events) }
                if !outcome.usage.isEmpty { self.onUsage?(outcome.usage) }
                if !outcome.prompts.isEmpty { self.onPrompts?(outcome.prompts) }
                if let note = outcome.note { self.onNote?(note) }
                self.send(outcome.response, on: connection)
            case .incomplete(let expectsContinue):
                if error != nil || isComplete {
                    connection.cancel()
                    return
                }
                var continued = sentContinue
                if expectsContinue && !sentContinue {
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                    continued = true
                }
                self.receive(on: connection, buffer: buffer, sentContinue: continued)
            case .invalid(let reason):
                self.onNote?("Rejected request: \(reason)")
                self.send(.badRequest(reason), on: connection)
            }
        }
    }

    private func hold(_ id: String, _ hold: Hold, on connection: NWConnection, limit: TimeInterval,
                      release: HTTPResponse) {
        let expiry = DispatchWorkItem { [weak self] in self?.finish(id, notify: true) }
        held[id] = Held(hold: hold, connection: connection, expiry: expiry, release: release)
        queue.asyncAfter(deadline: .now() + limit, execute: expiry)
        watchForClose(connection, id: id)
    }

    // The hook's curl closes the socket when Claude Code cancels the hook; nothing is left to answer then.
    private func watchForClose(_ connection: NWConnection, id: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self, self.held[id] != nil else { return }
            if isComplete || error != nil {
                if let entry = self.held.removeValue(forKey: id) {
                    entry.expiry.cancel()
                    entry.connection.cancel()
                    self.closed(id, entry.hold)
                }
            } else {
                self.watchForClose(connection, id: id)
            }
        }
    }

    private func finish(_ id: String, with response: HTTPResponse? = nil, only hold: Hold? = nil, notify: Bool) {
        guard let entry = held[id], hold == nil || entry.hold == hold else { return }
        held[id] = nil
        entry.expiry.cancel()
        send(response ?? entry.release, on: entry.connection)
        if notify { closed(id, entry.hold) }
    }

    private func closed(_ id: String, _ hold: Hold) {
        switch hold {
        case .approval: onApprovalClosed?(id)
        case .reply: onReplyClosed?(id)
        }
    }

    private func releaseAll(_ hold: Hold? = nil) {
        for (id, entry) in held where hold == nil || entry.hold == hold { finish(id, notify: true) }
    }

    // MARK: - Tool calls

    private func ask(_ onToolCall: (MCPToolCall, @escaping @Sendable (MCPToolResult) -> Void) -> Void,
                     for call: MCPServer.PendingCall, on connection: NWConnection) {
        lastToolCall += 1
        let id = lastToolCall
        let expiry = DispatchWorkItem { [weak self] in self?.finishToolCall(id, .timedOut) }
        toolCalls[id] = ToolCall(call: call, connection: connection, expiry: expiry)
        queue.asyncAfter(deadline: .now() + toolCallLimit, execute: expiry)
        watchToolCall(id, on: connection)
        onToolCall(call.call) { [weak self] result in
            guard let self else { return }
            self.queue.async { self.finishToolCall(id, result) }
        }
    }

    private func finishToolCall(_ id: UInt64, _ result: MCPToolResult) {
        guard let entry = toolCalls.removeValue(forKey: id) else { return }
        entry.expiry.cancel()
        send(entry.call.response(result), on: entry.connection)
    }

    private func watchToolCall(_ id: UInt64, on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self, let entry = self.toolCalls[id] else { return }
            guard isComplete || error != nil else { return self.watchToolCall(id, on: connection) }
            self.toolCalls[id] = nil
            entry.expiry.cancel()
            connection.cancel()
        }
    }

    private func stopToolCalls() {
        for id in Array(toolCalls.keys) { finishToolCall(id, .stopping) }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.serialized(), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
#endif
