@testable import AgentKit
import Foundation
import XCTest

private let t0 = Date(timeIntervalSince1970: 1_797_854_400)

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private struct Captured {
    var method: String
    var path: String
    var headers: [String: String]
    var body: [String: Any]?

    var port: Int { headers.first { $0.key.lowercased() == "host" }.flatMap { Int($0.value.split(separator: ":")[1]) }! }
    var rpcMethod: String? { body?["method"] as? String }

    func request() throws -> HTTPRequest {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        var raw = "\(method) \(path) HTTP/1.1\r\nContent-Length: \(data.count)\r\n"
        for (name, value) in headers { raw += "\(name): \(value)\r\n" }
        guard case .complete(let request) = HTTPRequestParser.parse(Data((raw + "\r\n").utf8) + data) else {
            throw URLError(.cannotParseResponse)
        }
        return request
    }

    func calling(_ tool: String, _ arguments: [String: Any] = [:]) -> Captured {
        var copy = self
        var params = body?["params"] as? [String: Any] ?? [:]
        params["name"] = tool
        params["arguments"] = arguments
        copy.body?["params"] = params
        for name in headers.keys where name.lowercased() == "mcp-name" { copy.headers[name] = tool }
        return copy
    }

    static func all(_ client: String) throws -> [Captured] {
        let clients = try Fixture.object("mcp_requests.json")
        return try XCTUnwrap(clients[client] as? [[String: Any]]).map {
            Captured(method: $0["method"] as? String ?? "", path: $0["path"] as? String ?? "",
                     headers: $0["headers"] as? [String: String] ?? [:], body: $0["body"] as? [String: Any])
        }
    }

    static func first(_ client: String, _ rpc: String) throws -> Captured {
        try XCTUnwrap(try all(client).first { $0.rpcMethod == rpc })
    }
}

private func json(_ response: HTTPResponse) throws -> [String: Any] {
    try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
}

private func outcome(_ captured: Captured) throws -> HubRouter.Outcome {
    HubRouter(port: captured.port, version: "1.8.0").handle(try captured.request())
}

private func rpc(_ body: [String: Any], headers: [String: String] = [:]) throws -> HTTPResponse {
    var all = ["host": "127.0.0.1:4318"]
    all.merge(headers) { $1 }
    let request = HTTPRequest(method: "POST", path: "/mcp", headers: all,
                              body: try JSONSerialization.data(withJSONObject: body))
    return HubRouter(port: 4318, version: "1.8.0").handle(request).response
}

private func modern(_ method: String, id: Any = 7, params: [String: Any] = [:], version: String = "2026-07-28",
                    headers: [String: String?] = [:]) throws -> HTTPResponse {
    var params = params
    params["_meta"] = params["_meta"] ?? ["io.modelcontextprotocol/protocolVersion": version,
                                          "io.modelcontextprotocol/clientCapabilities": [String: Any]()]
    var all = ["mcp-protocol-version": version, "mcp-method": method]
    if let name = params["name"] as? String { all["mcp-name"] = name }
    for (name, value) in headers { all[name] = value }
    return try rpc(["jsonrpc": "2.0", "id": id, "method": method, "params": params], headers: all)
}

private func code(_ response: HTTPResponse) throws -> Int? {
    (try json(response)["error"] as? [String: Any])?["code"] as? Int
}

final class MCPCaptureTests: XCTestCase {
    func testEveryModernAgentsCapturedRequestsAreAccepted() throws {
        for client in ["claude", "copilot", "antigravity"] {
            for captured in try Captured.all(client) {
                let outcome = try outcome(captured)
                XCTAssertNil(outcome.note, "\(client) \(captured.path)")
                XCTAssertTrue(outcome.events.isEmpty)
                guard captured.path == "/mcp" else {
                    XCTAssertEqual(outcome.response.status, 404, "no OAuth metadata")
                    continue
                }
                switch captured.rpcMethod {
                case "notifications/roots/list_changed":
                    XCTAssertEqual(outcome.response.status, 202)
                    XCTAssertTrue(outcome.response.body.isEmpty)
                case "server/discover":
                    let result = try XCTUnwrap(try json(outcome.response)["result"] as? [String: Any])
                    XCTAssertEqual(result["supportedVersions"] as? [String], ["2026-07-28"])
                    XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
                    XCTAssertEqual(result["resultType"] as? String, "complete")
                    XCTAssertEqual(result["cacheScope"] as? String, "private")
                    XCTAssertNotNil(result["ttlMs"] as? Int)
                    let server = (result["_meta"] as? [String: Any])?["io.modelcontextprotocol/serverInfo"]
                    XCTAssertEqual((server as? [String: Any])?["version"] as? String, "1.8.0")
                case "tools/list":
                    let result = try XCTUnwrap(try json(outcome.response)["result"] as? [String: Any])
                    XCTAssertEqual(result["resultType"] as? String, "complete")
                    XCTAssertEqual(result["cacheScope"] as? String, "private")
                    XCTAssertEqual((result["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String },
                                   ["sessions", "spend", "limits", "budget"])
                case "tools/call":
                    XCTAssertEqual(try code(outcome.response), -32602, "the stub's probe_ping is not Hoply's")
                default:
                    XCTFail("unexpected \(captured.rpcMethod ?? "-")")
                }
                if let id = captured.body?["id"] {
                    XCTAssertEqual(try json(outcome.response)["id"] as? NSObject, id as? NSObject, client)
                }
            }
            let call = try outcome(Captured.first(client, "tools/call").calling("limits"))
            XCTAssertEqual(call.toolCall?.call, .limits, client)
        }
    }

    func testCodexCapturedHandshakeIsServedInItsOwnEra() throws {
        let hello = try json(try outcome(Captured.first("codex", "initialize")).response)
        XCTAssertEqual(hello["id"] as? Int, 0)
        let result = try XCTUnwrap(hello["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "hoply")
        XCTAssertNil(result["resultType"])
        XCTAssertEqual(try outcome(Captured.first("codex", "notifications/initialized")).response.status, 202)
        var list = try Captured.first("codex", "tools/list")
        let tools = try XCTUnwrap(try json(try outcome(list).response)["result"] as? [String: Any])
        XCTAssertEqual((tools["tools"] as? [Any])?.count, 4)
        XCTAssertNil(tools["ttlMs"])
        list.body?["method"] = "tools/call"
        let call = try XCTUnwrap(try outcome(list.calling("sessions", ["folder": "/r/app"])).toolCall)
        XCTAssertEqual(call.call, .sessions(folder: "/r/app"))
        let answer = try XCTUnwrap(try json(call.response(.data(["sessions": []])))["result"] as? [String: Any])
        XCTAssertNil(answer["resultType"])
        XCTAssertNotNil(answer["structuredContent"])
    }
}

final class MCPProtocolTests: XCTestCase {
    func testOnlyPostAndOneMessagePerRequest() throws {
        let router = HubRouter(port: 4318)
        for method in ["GET", "DELETE", "PUT"] {
            let response = router.handle(HTTPRequest(method: method, path: "/mcp", headers: ["host": "localhost:4318"],
                                                     body: Data())).response
            XCTAssertEqual(response.status, 405, method)
            XCTAssertTrue(String(decoding: response.serialized(), as: UTF8.self).contains("\r\nAllow: POST\r\n"))
        }
        func post(_ body: String) -> HTTPResponse {
            router.handle(HTTPRequest(method: "POST", path: "/mcp", headers: ["host": "127.0.0.1:4318"],
                                      body: Data(body.utf8))).response
        }
        XCTAssertEqual(try code(post("nope")), -32700)
        XCTAssertEqual(try code(post(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)), -32600)
        XCTAssertEqual(try code(post(#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#)), -32600)
        XCTAssertEqual(try code(post(#"{"jsonrpc":"2.0","id":true,"method":"ping"}"#)), -32600)
        XCTAssertEqual(try code(post(#"{"id":1,"method":"ping"}"#)), -32600)
        XCTAssertEqual(post("nope").status, 400)
        XCTAssertNil(try json(post("nope"))["id"])
    }

    func testVersionsAreNegotiatedPerEra() throws {
        for (asked, answered) in [("2025-06-18", "2025-06-18"), ("2025-11-25", "2025-11-25"),
                                  ("2024-11-05", "2025-11-25"), ("2026-07-28", "2025-11-25")] {
            let response = try rpc(["jsonrpc": "2.0", "id": "a", "method": "initialize",
                                    "params": ["protocolVersion": asked]])
            let result = try XCTUnwrap(try json(response)["result"] as? [String: Any])
            XCTAssertEqual(result["protocolVersion"] as? String, answered, asked)
        }
        let unknown = try modern("tools/list", version: "2027-01-01")
        XCTAssertEqual(unknown.status, 400)
        let error = try XCTUnwrap(try json(unknown)["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32022)
        XCTAssertEqual((error["data"] as? [String: Any])?["supported"] as? [String],
                       ["2026-07-28", "2025-11-25", "2025-06-18"])
        XCTAssertEqual((error["data"] as? [String: Any])?["requested"] as? String, "2027-01-01")
        let old = try rpc(["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
                          headers: ["mcp-protocol-version": "2025-03-26"])
        XCTAssertEqual(try code(old), -32022)
    }

    func testModernHeadersMustMatchTheBody() throws {
        func problem(_ headers: [String: String?], method: String = "tools/call",
                     line: UInt = #line) throws {
            let response = try modern(method, params: ["name": "limits"], headers: headers)
            XCTAssertEqual(response.status, 400, line: line)
            XCTAssertEqual(try code(response), -32020, line: line)
            XCTAssertEqual(try json(response)["id"] as? Int, 7, line: line)
        }
        try problem(["mcp-protocol-version": nil])
        try problem(["mcp-protocol-version": "2025-11-25"])
        try problem(["mcp-method": nil])
        try problem(["mcp-method": "tools/list"])
        try problem(["mcp-name": nil])
        try problem(["mcp-name": "spend"])
        try problem(["mcp-name": "Limits"])
        try problem(["mcp-name": "=?base64?%%%?="])
        XCTAssertNil(try code(try modern("tools/call", params: ["name": "limits"],
                                         headers: ["mcp-name": "=?base64?bGltaXRz?="])))
        let bare = try rpc(["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
                           headers: ["mcp-protocol-version": "2026-07-28", "mcp-method": "tools/list"])
        XCTAssertEqual(bare.status, 400)
        XCTAssertEqual(try code(bare), -32602, "no _meta")
        let capabilities = try modern("tools/list", params: ["_meta": [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28"]])
        XCTAssertEqual(try code(capabilities), -32602)
    }

    func testUnknownMethodsAndTools() throws {
        let method = try modern("resources/list")
        XCTAssertEqual(method.status, 404)
        XCTAssertEqual(try code(method), -32601)
        XCTAssertEqual(try code(try modern("ping")), -32601)
        let legacy = ["mcp-protocol-version": "2025-11-25"]
        let old = try rpc(["jsonrpc": "2.0", "id": 1, "method": "server/discover"], headers: legacy)
        XCTAssertEqual(old.status, 200, "a 404 would end an older client's session")
        XCTAssertEqual(try code(old), -32601)
        let pong = try json(try rpc(["jsonrpc": "2.0", "id": "p", "method": "ping"], headers: legacy))
        XCTAssertEqual(pong["id"] as? String, "p")
        XCTAssertEqual((pong["result"] as? [String: Any])?.count, 0)
        XCTAssertEqual(try code(try modern("tools/call", params: ["name": "approve"])), -32602)
        XCTAssertEqual(try code(try modern("tools/call", params: ["name": "limits", "arguments": [1]])), -32602)
    }

    func testToolResultsCarryTheSameJSONTwiceAndFailuresAreSentences() throws {
        let call = try XCTUnwrap(try outcome(Captured.first("claude", "tools/call").calling("limits")).toolCall)
        let result = try XCTUnwrap(try json(call.response(.data(["a": .usd(1.23456), "b": nil, "c": "x/y"])))["result"]
            as? [String: Any])
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertEqual(text, #"{"a":1.2346,"b":null,"c":"x/y"}"#)
        XCTAssertTrue(SettingsJSON.same(result["structuredContent"] as Any,
                                        try JSONSerialization.jsonObject(with: Data(text.utf8))))
        XCTAssertEqual(result["resultType"] as? String, "complete")
        XCTAssertNil(result["isError"])
        let failed = try XCTUnwrap(try json(call.response(.ledgerOpening))["result"] as? [String: Any])
        XCTAssertEqual(failed["isError"] as? Bool, true)
        XCTAssertNil(failed["structuredContent"])
    }

    func testEveryToolIsReadOnlyAndClosedWorld() throws {
        XCTAssertEqual(MCPTool.allCases.map(\.rawValue), ["sessions", "spend", "limits", "budget"])
        for tool in MCPTool.allCases {
            let definition = tool.definition
            XCTAssertEqual(definition["annotations"]?["readOnlyHint"], true, tool.rawValue)
            XCTAssertEqual(definition["annotations"]?["openWorldHint"], false, tool.rawValue)
            XCTAssertEqual(definition["inputSchema"]?["type"], "object")
            XCTAssertEqual(definition["inputSchema"]?["additionalProperties"], false)
        }
    }

    func testBadArgumentsAreToolErrorsNotProtocolErrors() throws {
        func message(_ tool: String, _ arguments: [String: Any]) throws -> String? {
            let result = try json(try modern("tools/call", params: ["name": tool, "arguments": arguments]))["result"]
            guard let result = result as? [String: Any], result["isError"] as? Bool == true else { return nil }
            return (result["content"] as? [[String: Any]])?.first?["text"] as? String
        }
        XCTAssertEqual(try message("sessions", ["cwd": "/r"]), "`sessions` has no argument `cwd`. It takes `folder`.")
        XCTAssertEqual(try message("sessions", ["folder": "app"]),
                       "`folder` must be an absolute path that starts with \"/\".")
        XCTAssertEqual(try message("limits", ["x": 1]), "`limits` has no argument `x`. It takes none.")
        XCTAssertEqual(try message("spend", ["from": "21.12.2026"]), "`from` must be a day like 2026-12-21.")
        XCTAssertEqual(try message("spend", ["from": "2026-02-31"]), "`from`: 2026-02-31 is not a real day.")
        XCTAssertEqual(try message("spend", ["to": "2026-02-01"]), "`to` needs `from`.")
        XCTAssertNotNil(try message("spend", ["period": "week"]))
        XCTAssertNotNil(try message("spend", ["period": "today", "from": "2026-12-01"]))
        XCTAssertNotNil(try message("spend", ["agent": "cursor"]))
        XCTAssertNotNil(try message("spend", ["session_id": "s", "folder": "/r"]))
        XCTAssertNotNil(try message("spend", ["session_id": "s", "period": "today"]))
        XCTAssertNotNil(try message("budget", ["folder": 4]))
    }
}

final class MCPSpendQueryTests: XCTestCase {
    private func query(_ values: [String: Any]) throws -> MCPSpendQuery {
        guard case .spend(let query) = try MCPTool.spend.call(values) else { throw URLError(.unknown) }
        return query
    }

    private func span(_ values: [String: Any], zone: String = "UTC") throws -> MCPSpendQuery.Span {
        var calendar = utc
        calendar.timeZone = TimeZone(identifier: zone)!
        return try query(values).span(now: ISO8601DateFormatter().date(from: "2026-12-21T23:30:00Z")!,
                                      calendar: calendar)
    }

    func testPeriodsAreLocalCalendarDays() throws {
        for (period, from, to) in [("today", "2026-12-21", "2026-12-21"), ("yesterday", "2026-12-20", "2026-12-20"),
                                   ("last_7_days", "2026-12-15", "2026-12-21"),
                                   ("last_30_days", "2026-11-22", "2026-12-21"),
                                   ("this_month", "2026-12-01", "2026-12-21")] {
            let span = try span(["period": period])
            XCTAssertEqual([span.name, span.from, span.to], [period, from, to])
        }
        XCTAssertEqual(try span([:]).name, "today")
        XCTAssertEqual(try span([:], zone: "Europe/Oslo").from, "2026-12-22", "local midnight has passed")
        let all = try span(["period": "all_time"])
        XCTAssertNil(all.interval)
        XCTAssertNil(all.from)
    }

    func testTypedDaysIncludeTheLastOne() throws {
        let month = try span(["from": "2026-11-01", "to": "2026-11-30"])
        XCTAssertEqual(month.interval, DateInterval(start: ISO8601DateFormatter().date(from: "2026-11-01T00:00:00Z")!,
                                                    end: ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!))
        XCTAssertEqual([month.name, month.from, month.to], ["custom", "2026-11-01", "2026-11-30"])
        XCTAssertEqual(try span(["from": "2026-12-20"]).to, "2026-12-21")
        XCTAssertThrowsError(try span(["from": "2026-12-02", "to": "2026-12-01"]))
        XCTAssertThrowsError(try span(["from": "2027-01-01"]))
    }
}

final class HubAccessTests: XCTestCase {
    private func handle(_ path: String, _ headers: [String: String], method: String = "POST") -> HubRouter.Outcome {
        let body = path.hasPrefix("/v1/") ? #"{"resourceLogs":[]}"#
            : #"{"hook_event_name":"UserPromptSubmit","session_id":"s1","cwd":"/r"}"#
        return HubRouter(port: 4318).handle(HTTPRequest(method: method, path: path, headers: headers,
                                                        body: Data(body.utf8)))
    }

    func testAnyOriginIsRefusedOnEveryRoute() {
        for path in ["/mcp", "/hooks/claude-code", "/v1/logs", "/v1/traces", "/v1/metrics", "/health", "/"] {
            for origin in ["https://example.com", "http://127.0.0.1:4318", "null", ""] {
                let outcome = handle(path, ["host": "127.0.0.1:4318", "origin": origin],
                                     method: path == "/health" || path == "/" ? "GET" : "POST")
                XCTAssertEqual(outcome.response.status, 403, "\(path) \(origin)")
                XCTAssertTrue(outcome.events.isEmpty)
                XCTAssertTrue(outcome.usage.isEmpty)
                XCTAssertTrue(outcome.note?.contains("Origin \"\(origin)\"") == true, outcome.note ?? "no note")
            }
        }
    }

    func testMCPAnswersOnlyItsOwnLoopbackNamesAndPort() {
        for host in ["127.0.0.1:4318", "localhost:4318", "LOCALHOST:4318", "[::1]:4318", "127.0.0.1", "[::1]"] {
            XCTAssertNotEqual(handle("/mcp", ["host": host]).response.status, 421, host)
        }
        for host in ["evil.example:4318", "127.0.0.1.evil.example", "127.0.0.1:80", "host.docker.internal:4318",
                     "127.0.0.1:", "localhost:4318:4318", "::1", "", "127.0.0.2:4318"] {
            let outcome = handle("/mcp", ["host": host])
            XCTAssertEqual(outcome.response.status, 421, host)
            XCTAssertNotNil(outcome.note, host)
        }
        XCTAssertEqual(handle("/mcp", [:]).response.status, 421, "no Host")
        XCTAssertEqual(handle("/mcp/", ["host": "evil.example"]).response.status, 421)
        XCTAssertEqual(handle("/mcp/", ["host": "localhost:4318"], method: "GET").response.status, 405)
    }

    func testHooksAndTelemetryAlsoTakeContainersAndTunnels() {
        for path in ["/hooks/claude-code", "/v1/logs"] {
            for host in ["127.0.0.1:4318", "localhost:14318", "[::1]:9", "host.docker.internal:4318", nil] {
                XCTAssertEqual(handle(path, host.map { ["host": $0] } ?? [:]).response.status, 200, host ?? "none")
            }
            for host in ["evil.example", "evil.example:4318", "192.168.1.5:4318", "localhost:x"] {
                let outcome = handle(path, ["host": host])
                XCTAssertEqual(outcome.response.status, 421, host)
                XCTAssertTrue(outcome.events.isEmpty)
                XCTAssertTrue(outcome.note?.contains(host) == true)
            }
        }
        XCTAssertEqual(handle("/health", ["host": "evil.example"], method: "GET").response.status, 421)
        XCTAssertEqual(handle("/health", ["host": "localhost:4318"], method: "GET").response.status, 200)
    }

    func testNotesNeverCarryControlCharactersOrEndlessText() throws {
        let note = try XCTUnwrap(handle("/mcp", ["origin": "a\u{1B}[31m" + String(repeating: "b", count: 500)]).note)
        XCTAssertFalse(note.contains("\u{1B}"))
        XCTAssertLessThan(note.count, 200)
    }
}

final class MCPOutputTests: XCTestCase {
    private let app = ProjectRef(id: 1, root: "/r/app", name: "app", displayName: "App", kind: .repo)
    private let web = ProjectRef(id: 2, root: "/r/web", name: "web", kind: .repo)

    private var projects: MCPProjects {
        MCPProjects(matcher: ProjectMatcher(roots: [
            ProjectMatcher.Root(path: "/r/app", projectID: 1, containsSubfolders: true),
            ProjectMatcher.Root(path: "/r/web", projectID: 2, containsSubfolders: true),
            ProjectMatcher.Root(path: "/trees/app-fix", projectID: 1, containsSubfolders: true),
        ]), refs: [app, web])
    }

    private func board(_ events: [AgentEvent]) -> [AgentSession] {
        var board = SessionBoard()
        for event in events { board.apply(event) }
        return board.ordered
    }

    private func event(_ source: AgentSource, _ id: String, _ kind: AgentEvent.Kind, cwd: String,
                       at seconds: TimeInterval = 0) -> AgentEvent {
        AgentEvent(key: SessionKey(source: source, id: id), kind: kind, time: t0.addingTimeInterval(seconds), cwd: cwd,
                   model: "claude-opus-5-5", fromHook: true)
    }

    private func rows(_ value: MCPValue, _ key: String) -> [MCPValue] {
        if case .array(let rows)? = value[key] { return rows }
        return []
    }

    private func ids(_ output: MCPValue) -> Set<String> {
        Set(rows(output, "sessions").compactMap { row -> String? in
            if case .string(let id)? = row["session_id"] { return id }
            return nil
        })
    }

    func testSessionsTellStateFolderAndCostButNeverPromptText() throws {
        let sessions = board([
            event(.claudeCode, "a", .promptSubmitted("SECRET prompt"), cwd: "/r/app/src"),
            event(.claudeCode, "a", .toolStarted("SECRET tool"), cwd: "/r/app/src", at: 5),
            event(.codexCLI, "b", .turnFinished("SECRET reply"), cwd: "/r/web"),
            event(.copilotCLI, "c", .needsPermission("SECRET question"), cwd: "/trees/app-fix"),
            event(.claudeCode, "d", .turnFailed(error: "SECRET", message: "SECRET"), cwd: "/elsewhere"),
            event(.claudeCode, "e", .sessionEnded(nil), cwd: "/r/app"),
        ])
        let facts = [SessionKey(source: .claudeCode, id: "a"): MCPSessionFacts(storedTitle: "Fix login",
                                                                               titleRank: 2, branch: "main",
                                                                               usd: 1.25, calls: 3, unpricedCalls: 1),
                     SessionKey(source: .codexCLI, id: "b"): MCPSessionFacts(calls: 2, unpricedCalls: 2)]
        let all = MCPOutput.sessions(sessions, facts: facts, projects: projects, now: t0, realPath: { $0 })
        XCTAssertFalse(String(decoding: all.encoded(), as: UTF8.self).contains("SECRET"))
        XCTAssertEqual(ids(all), ["a", "b", "c", "d"], "no ended one")
        let first = try XCTUnwrap(rows(all, "sessions").first { $0["session_id"] == "a" })
        XCTAssertEqual(first, [
            "session_id": "a", "agent": "claude-code", "agent_name": "Claude Code", "state": "working",
            "limited_until": nil, "title": "Fix login", "project": "App", "folder": "/r/app/src", "branch": "main",
            "model": "claude-opus-5-5", "started_at": "2026-12-21T12:00:00Z", "last_activity_at": "2026-12-21T12:00:05Z",
            "working_subagents": 0, "api_equivalent_usd": .double(1.25), "has_unpriced": true,
        ])
        let unpriced = try XCTUnwrap(rows(all, "sessions").first { $0["session_id"] == "b" })
        XCTAssertEqual(unpriced["api_equivalent_usd"], .null, "never $0")
        XCTAssertEqual(unpriced["state"], "turn_finished")
        XCTAssertEqual(rows(all, "sessions").first { $0["session_id"] == "c" }?["state"], "needs_permission")
    }

    func testOnlyTitlesTheAgentsModelWroteGoOut() {
        for source in AgentSource.allCases {
            for rank in 0...4 {
                let title = MCPSessionFacts(storedTitle: "x", titleRank: rank).title(of: source)
                let isGenerated = (source == .claudeCode && rank == ClaudeTitleKind.ai.rawValue)
                    || (source == .antigravityCLI && rank == AntigravityTranscriptParser.titleRank)
                XCTAssertEqual(title, isGenerated ? "x" : nil, "\(source.rawValue) rank \(rank)")
            }
        }
    }

    func testSessionsInAFolderIncludeItsRepositoryAndWorktrees() {
        let sessions = board([event(.claudeCode, "a", .sessionStarted, cwd: "/r/app"),
                              event(.codexCLI, "b", .sessionStarted, cwd: "/r/web"),
                              event(.copilotCLI, "c", .sessionStarted, cwd: "/trees/app-fix"),
                              event(.claudeCode, "d", .sessionStarted, cwd: "/new/place/deep")])
        func ids(_ folder: String) -> Set<String> {
            let output = MCPOutput.sessions(sessions, facts: [:], projects: projects, folder: folder, now: t0,
                                            realPath: { $0 })
            return self.ids(output)
        }
        XCTAssertEqual(ids("/r/app/src/deep"), ["a", "c"], "an agent's cwd inside the repository")
        XCTAssertEqual(ids("/r"), ["a", "b"], "a folder that holds repositories")
        XCTAssertEqual(ids("/new/place"), ["d"], "a folder the ledger never saw")
        XCTAssertEqual(ids("/nowhere"), [])
    }

    func testSpendSplitsByAgentAndModelAndKeepsUnpricedApart() throws {
        let output = MCPOutput.spend([
            MCPSpendRow(source: .claudeCode, model: "claude-opus-5-5", usd: 2, calls: 4,
                        tokens: TokenCounts(input: 10, output: 20, cacheRead: 5, cacheWrite5m: 1, cacheWrite1h: 2)),
            MCPSpendRow(source: .codexCLI, model: "mystery", usd: 0, calls: 1, unpricedCalls: 1,
                        tokens: TokenCounts(input: 7)),
        ], span: MCPSpendQuery.Span(name: "today", interval: nil, from: "2026-12-21", to: "2026-12-21"), project: app)
        XCTAssertEqual(output["scope"], "project")
        XCTAssertEqual(output["project"], ["name": "App", "folder": "/r/app"])
        XCTAssertEqual(output["period"], ["name": "today", "from": "2026-12-21", "to": "2026-12-21"])
        XCTAssertEqual(output["api_equivalent_usd"], .double(2))
        XCTAssertEqual(output["has_unpriced"], true)
        XCTAssertEqual(output["tokens"], ["input": 17, "output": 20, "cache_read": 5, "cache_write": 3, "total": 45])
        XCTAssertEqual(rows(output, "by_agent").map { $0["agent"] }, ["claude-code", "codex-cli"])
        XCTAssertEqual(rows(output, "by_agent").map { $0["api_equivalent_usd"] }, [.double(2), .null])
        XCTAssertEqual(rows(output, "by_model").map { $0["model"] }, ["claude-opus-5-5", "mystery"])
        let nothing = MCPOutput.spend([], span: nil)
        XCTAssertEqual(nothing["api_equivalent_usd"], .double(0), "no calls did cost nothing")
        XCTAssertEqual(nothing["has_unpriced"], false)
    }

    func testProjectsResolveByNameOrSayWhatToDo() throws {
        XCTAssertEqual(try projects.ref(name: "app").id, 1)
        XCTAssertEqual(try projects.ref(folder: "/r/web/x", realPath: { $0 }).id, 2)
        XCTAssertThrowsError(try projects.ref(folder: "/nowhere", realPath: { $0 }))
        XCTAssertThrowsError(try projects.ref(name: "nope"))
        let twice = MCPProjects(refs: [web, ProjectRef(id: 3, root: "/q/web", name: "web", kind: .repo)])
        XCTAssertThrowsError(try twice.ref(name: "web")) {
            XCTAssertTrue(($0 as? MCPArgumentError)?.message.contains("/q/web, /r/web") == true)
        }
    }

    func testLimitsTellUsePaceAndResetAndNothingAfterAReset() throws {
        let codex = try XCTUnwrap(LimitKind.codex(windowMinutes: 10_080))
        let current = [
            LimitSample(kind: .fiveHour, ts: t0, utilization: 60, resetsAt: t0.addingTimeInterval(3 * 3_600)),
            LimitSample(kind: codex, ts: t0.addingTimeInterval(-7_200), utilization: 90,
                        resetsAt: t0.addingTimeInterval(-60)),
        ]
        let history = [LimitSample(kind: .fiveHour, ts: t0.addingTimeInterval(-1_800), utilization: 50,
                                   resetsAt: t0.addingTimeInterval(3 * 3_600)),
                       LimitSample(kind: .sevenDayOpus, ts: t0, utilization: 5, resetsAt: nil)]
        let output = rows(MCPOutput.limits(current: current, history: LimitsProjection.projections(history), now: t0),
                          "limits")
        XCTAssertEqual(output.map { $0["provider"] }, ["claude", "codex"], "a window that went away stays away")
        XCTAssertEqual(output[0], [
            "provider": "claude", "agent": "claude-code", "window": "5-hour", "applies_to": nil,
            "used_percent": .double(60), "has_reset": false, "resets_at": "2026-12-21T15:00:00Z",
            "read_at": "2026-12-21T12:00:00Z",
            "pace": ["elapsed_percent": .double(40), "ahead_by_percent": .double(20), "state": "ahead"],
            "projected_percent_at_reset": .double(100), "runs_out_at": "2026-12-21T14:00:00Z",
        ])
        XCTAssertEqual(output[1]["used_percent"], .null)
        XCTAssertEqual(output[1]["has_reset"], true)
        XCTAssertEqual(output[1]["pace"], .null)
    }

    func testBudgetsTellWhatIsLeftForAFolder() throws {
        let interval = Budget.Period.daily.interval(containing: t0, calendar: utc)
        let ledger = BudgetLedger(day: interval, month: Budget.Period.monthly.interval(containing: t0, calendar: utc),
                                  rows: [.init(projectID: 1, source: .claudeCode, day: BudgetSpend(usd: 9),
                                               month: BudgetSpend(usd: 12)),
                                         .init(projectID: 2, source: .codexCLI, day: BudgetSpend(hasUnpriced: true),
                                               month: BudgetSpend(hasUnpriced: true))])
        let statuses = BudgetStatus.evaluate([
            Budget(id: "1", scope: .project(1), period: .daily, capUSD: 8, action: .deny),
            Budget(id: "2", scope: .project(2), period: .daily, capUSD: 5),
            Budget(id: "3", scope: .agent(.claudeCode), period: .monthly, capUSD: 20),
        ], ledger: ledger, projectNames: [1: "App", 2: "web"], now: t0, calendar: utc)
        let all = rows(MCPOutput.budgets(statuses, projects: projects, enforcement: [.claudeCode: .denies],
                                             realPath: { $0 }), "budgets")
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(all[0], [
            "name": "App daily", "scope": "project", "project": ["name": "App", "folder": "/r/app"], "agent": nil,
            "period": "daily", "cap_usd": .double(8), "spent_usd": .double(9), "left_usd": .double(0),
            "used_percent": .double(112.5), "projected_usd": .double(18), "has_unpriced": false, "state": "reached",
            "warns_at_percent": .double(80), "when_reached": "deny", "denies_now": true,
            "resets_at": "2026-12-22T00:00:00Z",
        ])
        XCTAssertEqual(all[1]["spent_usd"], .null, "unpriced is never $0")
        XCTAssertEqual(all[1]["left_usd"], .null)
        XCTAssertEqual(all[2]["left_usd"], .double(8))
        let here = rows(MCPOutput.budgets(statuses, projects: projects, folder: "/r/app/src", realPath: { $0 }),
                        "budgets")
        XCTAssertEqual(here.map { $0["name"] }, ["App daily", "Claude Code monthly"], "the per-agent one applies too")
        XCTAssertEqual(rows(MCPOutput.budgets(statuses, projects: projects, folder: "/x", realPath: { $0 }), "budgets")
            .map { $0["scope"] }, ["agent"])
    }
}

final class MCPBudgetEnforcementTests: XCTestCase {
    private func deniesNow(_ scope: Budget.Scope, _ enforcement: [AgentSource: BudgetEnforcement],
                           cap: Double = 5, action: Budget.Action = .deny) throws -> MCPValue? {
        let ledger = BudgetLedger(day: Budget.Period.daily.interval(containing: t0, calendar: utc),
                                  month: Budget.Period.monthly.interval(containing: t0, calendar: utc),
                                  rows: [.init(projectID: 1, source: .claudeCode, day: BudgetSpend(usd: 9),
                                               month: BudgetSpend(usd: 9))])
        let status = BudgetStatus.evaluate([Budget(id: "1", scope: scope, period: .daily, capUSD: cap, action: action)],
                                           ledger: ledger, now: t0, calendar: utc)
        let output = MCPOutput.budgets(status, projects: MCPProjects(), enforcement: enforcement, realPath: { $0 })
        guard case .array(let rows)? = output["budgets"] else { return nil }
        return try XCTUnwrap(rows.first)["denies_now"]
    }

    func testDeniesNowOnlyWhereAnAgentsHooksEnforceIt() throws {
        for scope in [Budget.Scope.project(1), .agent(.claudeCode)] {
            XCTAssertEqual(try deniesNow(scope, [.claudeCode: .denies]), true)
            XCTAssertEqual(try deniesNow(scope, [.claudeCode: .reconnectToEnforce]), false, "outdated hooks")
            XCTAssertEqual(try deniesNow(scope, [.claudeCode: .notConnected]), false)
            XCTAssertEqual(try deniesNow(scope, [:]), false, "unknown is not a claim")
            XCTAssertEqual(try deniesNow(scope, [.claudeCode: .denies], cap: 50), false, "not reached")
            XCTAssertEqual(try deniesNow(scope, [.claudeCode: .denies], action: .notify), false)
        }
        let mixed: [AgentSource: BudgetEnforcement] = [.claudeCode: .reconnectToEnforce, .copilotCLI: .denies,
                                                       .antigravityCLI: .notConnected, .codexCLI: .notifyOnly]
        XCTAssertEqual(try deniesNow(.project(1), mixed), true, "one agent still denies")
        XCTAssertEqual(try deniesNow(.agent(.claudeCode), mixed), false, "another agent's hooks don't count")
    }
}

final class MCPHubTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [MCPToolCall] = []
        private var notes: [String] = []
        func add(_ call: MCPToolCall) { lock.withLock { calls.append(call) } }
        func note(_ note: String) { lock.withLock { notes.append(note) } }
        var allCalls: [MCPToolCall] { lock.withLock { calls } }
        var allNotes: [String] { lock.withLock { notes } }
    }

    private var server: HubServer!
    private var port: UInt16 = 0
    private let box = Box()

    private func start(toolCallLimit: TimeInterval = 10,
                       onToolCall: (@Sendable (MCPToolCall, @escaping @Sendable (MCPToolResult) -> Void) -> Void)?)
        async throws {
        server = HubServer(version: "1.8.0", toolCallLimit: toolCallLimit)
        port = UInt16.random(in: 40_000...41_999)
        let listening = expectation(description: "listening")
        server.onStatus = { status in if case .listening = status { listening.fulfill() } }
        let box = box
        server.onNote = { box.note($0) }
        server.onToolCall = onToolCall
        server.start(port: port)
        await fulfillment(of: [listening], timeout: 5)
    }

    override func tearDown() async throws { server?.stop() }

    private func request(_ tool: String, headers: [String: String] = [:],
                         timeout: TimeInterval = 5) throws -> URLRequest {
        var captured = try Captured.first("claude", "tools/call").calling(tool)
        captured.headers["Host"] = nil
        captured.headers["Connection"] = nil
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/mcp")),
                                 timeoutInterval: timeout)
        request.httpMethod = "POST"
        for (name, value) in captured.headers.merging(headers, uniquingKeysWith: { $1 }) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: try XCTUnwrap(captured.body))
        return request
    }

    private static func send(_ request: URLRequest) async throws -> (status: Int, text: String, isError: Bool) {
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let result = root?["result"] as? [String: Any]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0,
                (result?["content"] as? [[String: Any]])?.first?["text"] as? String ?? "",
                result?["isError"] as? Bool ?? false)
    }

    func testTheAnswerMayComeLaterFromAnotherThread() async throws {
        let box = box
        try await start { call, answer in
            box.add(call)
            Task.detached {
                try? await Task.sleep(for: .milliseconds(200))
                answer(.data(["limits": []]))
                answer(.failure("a second answer is dropped"))
            }
        }
        let first = try request("limits")
        let second = try request("sessions")
        async let one = Self.send(first)
        async let two = Self.send(second)
        let answers = try await [one, two]
        XCTAssertEqual(answers.map(\.text), [#"{"limits":[]}"#, #"{"limits":[]}"#])
        XCTAssertEqual(answers.map(\.isError), [false, false])
        XCTAssertEqual(box.allCalls.count, 2)
    }

    func testNobodyAnsweringEndsInAToolError() async throws {
        try await start(toolCallLimit: 0.2) { _, _ in }
        let late = try await Self.send(try request("limits"))
        XCTAssertEqual(late.status, 200)
        XCTAssertTrue(late.isError)
        XCTAssertEqual(MCPToolResult.failure(late.text), .timedOut)
    }

    func testWithoutAnAppTheCallFailsAtOnce() async throws {
        try await start(onToolCall: nil)
        let answer = try await Self.send(try request("limits"))
        XCTAssertTrue(answer.isError)
        XCTAssertEqual(MCPToolResult.failure(answer.text), .notReady)
    }

    func testAPeerThatGivesUpIsForgottenAndTheHubGoesOn() async throws {
        let box = box
        try await start { call, answer in
            box.add(call)
            guard call == .limits else { return answer(.data(["sessions": []])) }
            Task.detached {
                try? await Task.sleep(for: .milliseconds(600))
                answer(.data(["limits": []]))
            }
        }
        do {
            _ = try await Self.send(try request("limits", timeout: 0.2))
            XCTFail("expected a timeout")
        } catch {}
        try await Task.sleep(for: .milliseconds(700))
        let next = try await Self.send(try request("sessions"))
        XCTAssertEqual(next.text, #"{"sessions":[]}"#)
        XCTAssertEqual(box.allCalls, [.limits, .sessions(folder: nil)])
    }

    func testStoppingAnswersWaitingCalls() async throws {
        let asked = expectation(description: "asked")
        try await start { _, _ in asked.fulfill() }
        let request = try request("limits")
        let waiting = Task { try await Self.send(request) }
        await fulfillment(of: [asked], timeout: 5)
        server.stop()
        let answer = try await waiting.value
        XCTAssertEqual(MCPToolResult.failure(answer.text), .stopping)
    }

    func testToolCallsAndHeldApprovalsNeverReleaseEachOther() async throws {
        let asked = expectation(description: "asked")
        let held = expectation(description: "held")
        let box = box
        try await start(toolCallLimit: 0.5) { call, answer in
            guard call == .limits else { return }
            asked.fulfill()
            Task.detached {
                try? await Task.sleep(for: .milliseconds(300))
                answer(.data(["limits": []]))
            }
        }
        server.onApproval = { approval, _ in
            box.note(approval.id)
            held.fulfill()
        }
        server.setHoldsApprovals(true)
        let tool = try request("limits")
        let early = Task { try await Self.send(tool) }
        await fulfillment(of: [asked], timeout: 5)
        server.setHoldsApprovals(false)
        server.setHoldsReplies(false)
        let answered = try await early.value
        XCTAssertEqual(answered.text, #"{"limits":[]}"#, "turning holds off answers no tool call")

        server.setHoldsApprovals(true)
        var hook = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/hooks/claude-code")))
        hook.httpMethod = "POST"
        hook.setValue("1", forHTTPHeaderField: "X-Hoply-Approve")
        hook.httpBody = try JSONSerialization.data(withJSONObject: try XCTUnwrap(
            Fixture.hookPayloads("claude_hooks.json")["PermissionRequest"]))
        let approvalRequest = hook
        let approval = Task { try await URLSession(configuration: .ephemeral).data(for: approvalRequest).0 }
        await fulfillment(of: [held], timeout: 5)
        let late = try await Self.send(try request("sessions"))
        XCTAssertEqual(MCPToolResult.failure(late.text), .timedOut)
        server.resolve(try XCTUnwrap(box.allNotes.last), .deny)
        let decision = String(decoding: try await approval.value, as: UTF8.self)
        XCTAssertTrue(decision.contains(#""behavior":"deny""#), "a tool call's timeout answered the approval: \(decision)")
    }

    func testAWebPageIsRefusedWithANote() async throws {
        let box = box
        try await start { call, answer in
            box.add(call)
            answer(.data([:]))
        }
        let refused = try await Self.send(try request("limits", headers: ["Origin": "https://example.com"]))
        XCTAssertEqual(refused.status, 403)
        XCTAssertTrue(box.allCalls.isEmpty)
        XCTAssertEqual(box.allNotes.count, 1)
    }
}
