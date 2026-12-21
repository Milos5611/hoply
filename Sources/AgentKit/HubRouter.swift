import Foundation

public struct HubRouter: Sendable {
    public struct Outcome: Sendable {
        public var response: HTTPResponse
        public var events: [AgentEvent]
        public var usage: [UsageRecord]
        public var prompts: [PromptRecord]
        public var note: String?
        public var approval: ApprovalRequest?
        public var reply: TurnReplyRequest?
        public var preTool: PreToolRequest?
        public var toolCall: MCPServer.PendingCall?

        public init(response: HTTPResponse, events: [AgentEvent], usage: [UsageRecord] = [],
                    prompts: [PromptRecord] = [], note: String?, approval: ApprovalRequest? = nil,
                    reply: TurnReplyRequest? = nil, preTool: PreToolRequest? = nil,
                    toolCall: MCPServer.PendingCall? = nil) {
            self.response = response
            self.events = events
            self.usage = usage
            self.prompts = prompts
            self.note = note
            self.approval = approval
            self.reply = reply
            self.preTool = preTool
            self.toolCall = toolCall
        }
    }

    private let port: Int
    private let mcp: MCPServer

    public init(port: Int = HoplyEndpoint.defaultPort, version: String = "0") {
        self.port = port
        mcp = MCPServer(version: version)
    }

    public func handle(_ request: HTTPRequest, now: Date = Date()) -> Outcome {
        let path = request.path
        if let rejection = HubAccess.rejection(of: request, port: port) {
            return Outcome(response: rejection.response, events: [], note: rejection.note)
        }
        if HubAccess.isMCP(path) {
            switch mcp.handle(request) {
            case .respond(let response): return Outcome(response: response, events: [], note: nil)
            case .call(let call): return Outcome(response: call.response(.notReady), events: [], note: nil,
                                                 toolCall: call)
            }
        }
        if request.method == "GET" && (path == "/health" || path == "/") {
            return Outcome(response: .text("Hoply is listening\n"), events: [], note: nil)
        }
        guard request.method == "POST" else {
            return Outcome(response: .notFound, events: [], note: nil)
        }
        if path.hasPrefix("/v1/") {
            return handleOTLP(request, now: now)
        }
        if path.hasPrefix("/hooks/") {
            return handleHook(request, now: now)
        }
        return Outcome(response: .notFound, events: [], note: "Unknown path \(path)")
    }

    func handleOTLP(_ request: HTTPRequest, now: Date) -> Outcome {
        let contentType = request.headers["content-type"]?.lowercased() ?? ""
        let isJSON: Bool
        if contentType.contains("json") {
            isJSON = true
        } else if contentType.contains("protobuf") || contentType.contains("proto") {
            isJSON = false
        } else {
            isJSON = request.body.first == UInt8(ascii: "{")
        }
        let ok: HTTPResponse = isJSON ? .json() : .protobufOK

        if let encoding = request.headers["content-encoding"]?.lowercased(), encoding != "identity", !encoding.isEmpty {
            let message = "Compressed OTLP (\(encoding)) is not supported; set OTEL_EXPORTER_OTLP_COMPRESSION=none"
            return Outcome(response: .text(message, status: 415, reason: "Unsupported Media Type"),
                           events: [], note: message)
        }
        if request.path.hasSuffix("/v1/metrics") {
            return Outcome(response: ok, events: [], note: nil)
        }
        do {
            let records = try OTLPDecoder.decode(path: request.path, body: request.body,
                                                 encoding: isJSON ? .json : .protobuf)
            return Outcome(response: ok, events: TelemetryMapper.events(from: records, now: now),
                           usage: TelemetryUsage.records(from: records),
                           prompts: TelemetryUsage.prompts(from: records), note: nil)
        } catch OTLPError.unknownSignal {
            return Outcome(response: .notFound, events: [], note: "Unknown OTLP path \(request.path)")
        } catch {
            return Outcome(response: .badRequest("Could not decode OTLP payload"), events: [],
                           note: "Undecodable OTLP payload on \(request.path)")
        }
    }

    func handleHook(_ request: HTTPRequest, now: Date) -> Outcome {
        let parts = request.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, let source = AgentSource(rawValue: parts[1]) else {
            return Outcome(response: .notFound, events: [], note: "Unknown hook source in \(request.path)")
        }
        let eventName = parts.count >= 3 ? parts[2] : nil
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return Outcome(response: .badRequest("Expected a JSON object"), events: [],
                           note: "Hook \(source.rawValue) sent a non-JSON body")
        }
        // Cursor runs the hooks in ~/.claude/settings.json by default; its sessions are not Claude Code's.
        if source == .claudeCode, json["cursor_version"] != nil {
            return Outcome(response: .json(), events: [], note: nil)
        }
        var events = HookMapper.events(source: source, eventName: eventName, json: json, now: now)
        if source.info.endsWhenProcessQuits, let pid = request.headers[HoplyEndpoint.pidHeader].flatMap(Int32.init),
           pid > 1 {
            for index in events.indices { events[index].processID = pid }
        }
        let approval = PermissionApproval.request(source: source, eventName: eventName, json: json,
                                                  headers: request.headers, now: now)
        let reply = TurnReply.request(source: source, eventName: eventName, json: json, headers: request.headers,
                                      now: now)
        return Outcome(response: .json(), events: events, note: nil, approval: approval, reply: reply,
                       preTool: PreToolRequest.request(source: source, eventName: eventName, json: json))
    }
}
