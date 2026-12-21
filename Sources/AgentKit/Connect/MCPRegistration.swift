import Foundation

public enum MCPStatus: Equatable, Sendable {
    case notInstalled
    case notRegistered
    case registered
    case outdated
    case foreign(String)
    case unreadable(String)
    case unknown
}

public struct MCPRegistration: Equatable, Sendable {
    public static let serverName = "hoply"
    public static let serverPath = "/mcp"
    public static let serversKey = "mcpServers"

    public let port: Int

    public init(port: Int) {
        self.port = port
    }

    public var url: String { HoplyEndpoint.baseURL(port: port) + Self.serverPath }

    public var claudeAddArguments: [String] {
        ["mcp", "add", "--scope", "user", "--transport", "http", Self.serverName, url]
    }

    public var claudeRemoveArguments: [String] { ["mcp", "remove", Self.serverName, "--scope", "user"] }

    public var claudeAddCommand: String { (["claude"] + claudeAddArguments).joined(separator: " ") }

    public var claudeRemoveCommand: String { (["claude"] + claudeRemoveArguments).joined(separator: " ") }

    public static func isHoplyURL(_ string: String) -> Bool {
        guard let parts = URLComponents(string: string), parts.scheme?.lowercased() == "http",
              let host = parts.host?.lowercased(), ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              parts.user == nil, parts.query == nil else { return false }
        return parts.path == serverPath || parts.path == serverPath + "/"
    }
}

public struct MCPJSONConfig: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case claudeCode
        case copilotCLI
        case antigravityCLI
    }

    public static let copilotFileName = "mcp-config.json"
    public static let antigravityFileName = "mcp_config.json"
    private static let addressKeys = ["url", "serverUrl", "httpUrl"]

    public let style: Style
    public let registration: MCPRegistration

    public init(style: Style, port: Int) {
        self.style = style
        registration = MCPRegistration(port: port)
    }

    public func status(of file: [String: Any]) -> MCPStatus {
        guard !SettingsJSON.isNull(file[MCPRegistration.serversKey]) else { return .notRegistered }
        guard let servers = file[MCPRegistration.serversKey] as? [String: Any] else {
            return .unreadable("\"\(MCPRegistration.serversKey)\" is not an object")
        }
        let found = servers[MCPRegistration.serverName]
        guard !SettingsJSON.isNull(found) else { return .notRegistered }
        guard let entry = found as? [String: Any] else { return .foreign("not an object") }
        if entry["command"] != nil { return .foreign("runs a command") }
        let addresses = Self.addressKeys.compactMap { entry[$0] as? String }
        guard !addresses.isEmpty else { return .foreign("has no URL") }
        if let other = addresses.first(where: { !MCPRegistration.isHoplyURL($0) }) { return .foreign(other) }
        return isCurrent(entry) ? .registered : .outdated
    }

    public func connect(_ file: [String: Any]) -> [String: Any]? {
        let status = status(of: file)
        guard status == .notRegistered || status == .outdated else { return nil }
        var result = file
        var servers = file[MCPRegistration.serversKey] as? [String: Any] ?? [:]
        servers[MCPRegistration.serverName] = entry(updating: servers[MCPRegistration.serverName] as? [String: Any] ?? [:])
        result[MCPRegistration.serversKey] = servers
        return result
    }

    public func disconnect(_ file: [String: Any]) -> [String: Any]? {
        let status = status(of: file)
        guard status == .registered || status == .outdated,
              var servers = file[MCPRegistration.serversKey] as? [String: Any] else { return nil }
        servers[MCPRegistration.serverName] = nil
        var result = file
        result[MCPRegistration.serversKey] = servers
        return result
    }

    // Keys the user or the agent added to Hoply's entry (a narrowed `tools`, `disabled`) stay.
    private func entry(updating old: [String: Any]) -> [String: Any] {
        var entry = old
        entry["url"] = registration.url
        switch style {
        case .claudeCode:
            entry["type"] = "http"
        case .copilotCLI:
            entry["type"] = "http"
            if !(entry["tools"] is [Any]) { entry["tools"] = ["*"] }
        case .antigravityCLI:
            entry["serverUrl"] = nil
            entry["httpUrl"] = nil
        }
        return entry
    }

    private func isCurrent(_ entry: [String: Any]) -> Bool {
        guard entry["url"] as? String == registration.url else { return false }
        switch style {
        case .claudeCode: return entry["type"] as? String == "http"
        case .copilotCLI: return entry["type"] as? String == "http" && entry["tools"] is [Any]
        case .antigravityCLI: return entry["serverUrl"] == nil && entry["httpUrl"] == nil
        }
    }
}
