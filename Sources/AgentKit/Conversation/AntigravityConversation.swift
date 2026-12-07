import Foundation

enum AntigravityConversation {
    static func messages<Lines: Sequence>(_ lines: Lines, cwd: String?) -> [RemoteTranscript.Message]
    where Lines.Element == Data {
        var builder = ConversationBuilder(cwd: cwd)
        for line in lines {
            guard let step = try? decoder.decode(Step.self, from: line) else { continue }
            let time = step.createdAt.flatMap(Timestamps.parse)
            switch step.type {
            case "USER_INPUT":
                guard step.source == nil || step.source == "USER_EXPLICIT", let content = step.content else { continue }
                builder.user(request(in: content), at: time)
            case "PLANNER_RESPONSE":
                if let content = step.content { builder.assistant(content, at: time) }
                for call in step.toolCalls ?? [] {
                    builder.tool(tool(call, cwd: builder.cwd), at: time)
                }
            default:
                continue
            }
        }
        return builder.messages
    }

    // `agy` wraps a typed prompt in `<USER_REQUEST>` and appends metadata blocks the user never wrote.
    static func request(in content: String) -> String {
        guard let open = content.range(of: "<USER_REQUEST>"),
              let close = content.range(of: "</USER_REQUEST>", range: open.upperBound..<content.endIndex)
        else { return content }
        return String(content[open.upperBound..<close.lowerBound])
    }

    static func tool(_ call: ToolCall, cwd: String?) -> String? {
        let name = call.name ?? ""
        let input = ToolInput(call.arguments.reduce(into: [:]) { result, entry in
            result[argumentNames[entry.key] ?? entry.key] = entry.value
        })
        return ToolLines.line(toolNames[name] ?? name, input, cwd: cwd)
    }

    static let toolNames = [
        "run_command": "bash", "read_file": "read", "view_file": "read", "write_to_file": "write",
        "replace_file_content": "edit", "multi_replace_file_content": "edit", "edit_file": "edit",
        "grep_search": "grep", "find_by_name": "glob", "search_web": "web_search", "read_url_content": "web_fetch",
    ]

    static let argumentNames = [
        "CommandLine": "command", "Path": "path", "AbsolutePath": "path", "TargetFile": "path",
        "DirectoryPath": "path", "Query": "query", "Pattern": "pattern", "Url": "url",
    ]

    private static let decoder = JSONDecoder()

    struct Step: Decodable {
        var source: String?
        var type: String?
        var createdAt: String?
        var content: String?
        var toolCalls: [ToolCall]?

        enum CodingKeys: String, CodingKey {
            case source, type, content
            case createdAt = "created_at"
            case toolCalls = "tool_calls"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            source = c.lenient(String.self, .source)
            type = c.lenient(String.self, .type)
            createdAt = c.lenient(String.self, .createdAt)
            content = c.lenient(String.self, .content)
            toolCalls = c.lenient([ToolCall].self, .toolCalls)
        }
    }

    struct ToolCall: Decodable {
        var name: String?
        var arguments: [String: String] = [:]

        enum CodingKeys: String, CodingKey { case name, args }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.lenient(String.self, .name)
            guard let args = try? c.nestedContainer(keyedBy: ToolInput.AnyKey.self, forKey: .args) else { return }
            for key in args.allKeys {
                guard let text = try? args.decode(String.self, forKey: key) else { continue }
                arguments[key.stringValue] = Self.unquoted(text)
            }
        }

        // `transcript.jsonl` stores each argument as its JSON text (`"\"ls\""`); `transcript_full.jsonl` stores the value.
        static func unquoted(_ text: String) -> String {
            guard text.hasPrefix("\""), let value = try? JSONDecoder().decode(String.self, from: Data(text.utf8))
            else { return text }
            return value
        }
    }
}
