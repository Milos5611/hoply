import Foundation

public enum MCPToolResult: Sendable, Equatable {
    case data(MCPValue)
    case failure(String)

    public static let ledgerOpening = MCPToolResult.failure(
        "Hoply is still opening its usage history. Try again in a few seconds.")
    public static let ledgerUnavailable = MCPToolResult.failure(
        "Hoply can't read its usage history on this Mac, so it can't answer.")
    public static let notReady = MCPToolResult.failure("Hoply can't answer tool calls yet. Try again in a few seconds.")
    public static let timedOut = MCPToolResult.failure("Hoply took too long to answer. Try again in a few seconds.")
    public static let stopping = MCPToolResult.failure("Hoply is quitting or restarting its listener. Try again later.")
}

// One endpoint serves two protocol eras: 2026-07-28 is stateless and names its version in every request's `_meta`
// (Claude Code, Copilot CLI, Antigravity CLI); 2025-06-18 and 2025-11-25 open with `initialize` (Codex CLI).
public struct MCPServer: Sendable {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18"]
    static let listTTL: MCPValue = 300_000
    static let metaPrefix = "io.modelcontextprotocol/"

    public enum Answer: Sendable, Equatable {
        case respond(HTTPResponse)
        case call(PendingCall)
    }

    public struct PendingCall: Sendable, Equatable {
        public var call: MCPToolCall
        var reply: Reply

        public func response(_ result: MCPToolResult) -> HTTPResponse {
            reply.result(MCPServer.toolResult(result))
        }
    }

    enum Era: Sendable, Equatable {
        case modern
        case legacy
    }

    struct Reply: Sendable, Equatable {
        var id: MCPValue?
        var era: Era
        var server: MCPValue

        func result(_ members: [String: MCPValue]) -> HTTPResponse {
            var members = members
            if era == .modern {
                members["resultType"] = "complete"
                members["_meta"] = .object([MCPServer.metaPrefix + "serverInfo": server])
            }
            return MCPServer.http(["jsonrpc": "2.0", "id": id ?? .null, "result": .object(members)])
        }

        func error(_ code: Int64, _ message: String, data: MCPValue? = nil, status: Int = 200) -> HTTPResponse {
            var error: [String: MCPValue] = ["code": .int(code), "message": .string(message)]
            error["data"] = data
            var members: [String: MCPValue] = ["jsonrpc": "2.0", "error": .object(error)]
            members["id"] = id
            return MCPServer.http(.object(members), status: status)
        }
    }

    enum Code {
        static let parse: Int64 = -32700
        static let invalidRequest: Int64 = -32600
        static let methodNotFound: Int64 = -32601
        static let invalidParams: Int64 = -32602
        static let headerMismatch: Int64 = -32020
        static let unsupportedVersion: Int64 = -32022
    }

    let serverInfo: MCPValue

    public init(version: String) {
        serverInfo = ["name": "hoply", "title": "Hoply", "version": .string(version),
                      "websiteUrl": "https://hoply.dev"]
    }

    public func handle(_ request: HTTPRequest) -> Answer {
        guard request.method == "POST" else {
            var response = HTTPResponse.text("Hoply's MCP endpoint accepts POST only", status: 405,
                                             reason: "Method Not Allowed")
            response.headers["Allow"] = "POST"
            return .respond(response)
        }
        var reply = Reply(id: nil, era: .legacy, server: serverInfo)
        guard let json = try? JSONSerialization.jsonObject(with: request.body) else {
            return .respond(reply.error(Code.parse, "Parse error: the body is not JSON", status: 400))
        }
        guard let message = json as? [String: Any] else {
            return .respond(reply.error(Code.invalidRequest, "Send one JSON-RPC message per request, not a batch",
                                        status: 400))
        }
        if let raw = message["id"] {
            guard let id = MCPValue.requestID(raw) else {
                return .respond(reply.error(Code.invalidRequest, "The id must be a string or a number", status: 400))
            }
            reply.id = id
        }
        guard message["jsonrpc"] as? String == "2.0", let method = message["method"] as? String else {
            return .respond(reply.error(Code.invalidRequest, "Not a JSON-RPC 2.0 request", status: 400))
        }
        guard reply.id != nil else {
            return .respond(HTTPResponse(status: 202, reason: "Accepted", contentType: nil, body: Data()))
        }
        let params = message["params"] as? [String: Any] ?? [:]
        if method == "initialize" { return .respond(initialize(params, reply: reply)) }

        let meta = params["_meta"] as? [String: Any] ?? [:]
        switch Self.era(headers: request.headers, meta: meta) {
        case .failure(let problem):
            return .respond(problem.response(reply))
        case .success(let era):
            reply.era = era
        }
        if reply.era == .modern, let problem = Self.headerProblem(request.headers, method: method, params: params) {
            return .respond(reply.error(Code.headerMismatch, "Header mismatch: \(problem)", status: 400))
        }
        if reply.era == .modern, !(meta[Self.metaPrefix + "clientCapabilities"] is [String: Any]) {
            return .respond(reply.error(Code.invalidParams,
                                        "Invalid params: _meta needs \(Self.metaPrefix)clientCapabilities", status: 400))
        }
        return dispatch(method, params: params, reply: reply)
    }

    private func dispatch(_ method: String, params: [String: Any], reply: Reply) -> Answer {
        switch (method, reply.era) {
        case ("server/discover", .modern):
            return .respond(reply.result([
                "supportedVersions": .array(Self.modernVersions.map(MCPValue.string)), "capabilities": ["tools": [:]],
                "instructions": .string(MCPTool.instructions), "ttlMs": Self.listTTL, "cacheScope": "private",
            ]))
        case ("tools/list", _):
            var members: [String: MCPValue] = ["tools": .array(MCPTool.allCases.map(\.definition))]
            if reply.era == .modern {
                members["ttlMs"] = Self.listTTL
                members["cacheScope"] = "private"
            }
            return .respond(reply.result(members))
        case ("tools/call", _):
            return call(params, reply: reply)
        case ("ping", .legacy):
            return .respond(reply.result([:]))
        default:
            // A 404 tells an older client that its session expired, so only the stateless era gets one.
            return .respond(reply.error(Code.methodNotFound, "Method not found: \(method)",
                                        status: reply.era == .modern ? 404 : 200))
        }
    }

    private func initialize(_ params: [String: Any], reply: Reply) -> HTTPResponse {
        guard let requested = params["protocolVersion"] as? String else {
            return reply.error(Code.invalidParams, "Invalid params: initialize needs protocolVersion")
        }
        let version = Self.legacyVersions.contains(requested) ? requested : Self.legacyVersions[0]
        return reply.result(["protocolVersion": .string(version), "capabilities": ["tools": [:]],
                             "serverInfo": serverInfo, "instructions": .string(MCPTool.instructions)])
    }

    private func call(_ params: [String: Any], reply: Reply) -> Answer {
        guard let name = params["name"] as? String else {
            return .respond(reply.error(Code.invalidParams, "Invalid params for tools/call: 'name' must be a string"))
        }
        guard let tool = MCPTool(rawValue: name) else {
            return .respond(reply.error(Code.invalidParams, "Unknown tool: \(name)"))
        }
        let raw = params["arguments"]
        guard raw == nil || raw is NSNull || raw is [String: Any] else {
            return .respond(reply.error(Code.invalidParams,
                                        "Invalid params for tools/call: 'arguments' must be an object"))
        }
        do throws(MCPArgumentError) {
            return .call(PendingCall(call: try tool.call(raw as? [String: Any] ?? [:]), reply: reply))
        } catch {
            return .respond(reply.result(Self.toolResult(.failure(error.message))))
        }
    }

    static func toolResult(_ result: MCPToolResult) -> [String: MCPValue] {
        switch result {
        case .data(let value):
            let text = String(decoding: value.encoded(), as: UTF8.self)
            return ["content": [["type": "text", "text": .string(text)]], "structuredContent": value]
        case .failure(let message):
            return ["content": [["type": "text", "text": .string(message)]], "isError": true]
        }
    }

    // MARK: - Versions and headers

    enum VersionProblem: Error, Equatable {
        case header(String)
        case unsupported(String)
        case missingMeta

        func response(_ reply: Reply) -> HTTPResponse {
            var reply = reply
            reply.era = .modern
            switch self {
            case .header(let problem):
                return reply.error(Code.headerMismatch, "Header mismatch: \(problem)", status: 400)
            case .unsupported(let requested):
                let supported = MCPServer.modernVersions + MCPServer.legacyVersions
                return reply.error(Code.unsupportedVersion, "Unsupported protocol version",
                                   data: ["supported": .array(supported.map(MCPValue.string)),
                                          "requested": .string(requested)], status: 400)
            case .missingMeta:
                return reply.error(Code.invalidParams,
                                   "Invalid params: _meta needs \(MCPServer.metaPrefix)protocolVersion", status: 400)
            }
        }
    }

    static func era(headers: [String: String], meta: [String: Any]) -> Result<Era, VersionProblem> {
        guard let header = headers["mcp-protocol-version"] else {
            return .failure(.header("MCP-Protocol-Version is missing"))
        }
        if let version = meta[metaPrefix + "protocolVersion"] as? String {
            guard header == version else {
                return .failure(.header("MCP-Protocol-Version '\(header)' does not match '\(version)' in _meta"))
            }
            return modernVersions.contains(version) ? .success(.modern) : .failure(.unsupported(version))
        }
        if legacyVersions.contains(header) { return .success(.legacy) }
        return .failure(modernVersions.contains(header) ? .missingMeta : .unsupported(header))
    }

    static func headerProblem(_ headers: [String: String], method: String, params: [String: Any]) -> String? {
        guard let named = headers["mcp-method"] else { return "Mcp-Method is missing" }
        guard named == method else { return "Mcp-Method '\(named)' does not match '\(method)' in the body" }
        guard method == "tools/call", let name = params["name"] as? String else { return nil }
        guard let raw = headers["mcp-name"] else { return "Mcp-Name is missing" }
        guard let decoded = decodedHeader(raw) else { return "Mcp-Name is not valid Base64" }
        return decoded == name ? nil : "Mcp-Name '\(decoded)' does not match '\(name)' in the body"
    }

    static func decodedHeader(_ value: String) -> String? {
        let (prefix, suffix) = ("=?base64?", "?=")
        guard value.hasPrefix(prefix), value.hasSuffix(suffix), value.count >= prefix.count + suffix.count else {
            return value
        }
        return Data(base64Encoded: String(value.dropFirst(prefix.count).dropLast(suffix.count)))
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func http(_ body: MCPValue, status: Int = 200) -> HTTPResponse {
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found"][status] ?? "Error"
        return HTTPResponse(status: status, reason: reason, contentType: "application/json", body: body.encoded())
    }
}
