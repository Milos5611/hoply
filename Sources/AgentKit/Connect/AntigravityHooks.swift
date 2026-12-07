import Foundation

public struct AntigravityHooks: Equatable, Sendable {
    public static let folderName = "config"
    public static let fileName = "hooks.json"
    public static let dataFolderName = "antigravity-cli"
    public static let hookName = "hoply"
    public static let events = ["SessionStart", "PreInvocation", "PostToolUse", "Stop"]
    public static let toolEvents: Set<String> = ["PostToolUse"]
    public static let hookTimeout = 5

    public let port: Int

    public init(port: Int) {
        self.port = port
    }

    public var endpoint: String { HoplyEndpoint.baseURL(port: port) }

    // `agy` reads a JSON object from every hook's stdout: always print `{}` and exit 0, also when Hoply is down.
    public var hookCommand: String {
        "curl -s -m 2 -o /dev/null -H 'Expect:' -H 'Content-Type: application/json' -H \"X-Hoply-Pid: $PPID\" "
            + "--data-binary @- \(endpoint)/hooks/antigravity-cli || true; echo '{}' \(ClaudeCodeHooks.marker)"
    }

    public var handler: [String: Any] {
        ["type": "command", "command": hookCommand, "timeout": Self.hookTimeout]
    }

    public var namedHook: [String: Any] {
        var hook: [String: Any] = [:]
        for event in Self.events {
            hook[event] = Self.toolEvents.contains(event) ? [["matcher": "*", "hooks": [handler]]] : [handler]
        }
        return hook
    }

    public func status(of file: [String: Any]) -> ConnectionStatus {
        guard let ours = file[Self.hookName], !SettingsJSON.isNull(ours) else { return .notConnected }
        return SettingsJSON.same(ours, namedHook) ? .connected : .outdated
    }

    public func connect(_ file: [String: Any]) -> [String: Any]? {
        guard status(of: file) != .connected else { return nil }
        var result = file
        result[Self.hookName] = namedHook
        return result
    }

    public func disconnect(_ file: [String: Any]) -> [String: Any]? {
        guard file[Self.hookName] != nil else { return nil }
        var result = file
        result[Self.hookName] = nil
        return result
    }
}
