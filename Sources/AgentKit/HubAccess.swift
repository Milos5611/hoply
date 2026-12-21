import Foundation

public enum HubAccess {
    public struct Rejection: Sendable, Equatable {
        public var response: HTTPResponse
        public var note: String
    }

    static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "[::1]"]
    static let containerHost = "host.docker.internal"

    static func isMCP(_ path: String) -> Bool {
        path == MCPRegistration.serverPath || path == MCPRegistration.serverPath + "/"
    }

    // Loopback binding doesn't stop a web page in the user's browser: a browser puts `Origin` on every POST, and a
    // page that rebinds its own name to 127.0.0.1 still sends that name as `Host`. Agents send no `Origin`.
    public static func rejection(of request: HTTPRequest, port: Int) -> Rejection? {
        if let origin = request.headers["origin"] {
            return Rejection(response: .text("Hoply does not answer web pages", status: 403, reason: "Forbidden"),
                             note: "Rejected a request from a web page (Origin \(shown(origin))) to \(shown(request.path))")
        }
        guard !allows(host: request.headers["host"], path: request.path, port: port) else { return nil }
        let host = request.headers["host"].map { "Host \(shown($0))" } ?? "no Host"
        return Rejection(response: .text("Hoply answers only as 127.0.0.1, localhost or [::1]", status: 421,
                                         reason: "Misdirected Request"),
                         note: "Rejected a request with \(host) to \(shown(request.path))")
    }

    // Hooks and OTLP may come from a container or through an SSH tunnel on another port; refusing those would make
    // their sessions vanish without a word.
    static func allows(host: String?, path: String, port: Int) -> Bool {
        let isMCP = isMCP(path)
        guard let host else { return !isMCP }
        guard let (name, hostPort) = split(host) else { return false }
        if isMCP { return loopbackHosts.contains(name) && (hostPort == nil || hostPort == port) }
        return loopbackHosts.contains(name) || name == containerHost
    }

    private static func split(_ host: String) -> (name: String, port: Int?)? {
        let host = host.lowercased()
        let nameEnd = host.hasPrefix("[") ? host.firstIndex(of: "]").map(host.index(after:)) : host.firstIndex(of: ":")
        guard let nameEnd, nameEnd != host.endIndex else { return (host, nil) }
        let rest = host[nameEnd...]
        guard rest.first == ":", rest.dropFirst().allSatisfy({ ("0"..."9").contains($0) }),
              let port = Int(rest.dropFirst()), HoplyEndpoint.isValidPort(port) else { return nil }
        return (String(host[..<nameEnd]), port)
    }

    private static func shown(_ value: String) -> String {
        let printable = value.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }
        return "\"" + String(String.UnicodeScalarView(printable.prefix(80))) + "\""
    }
}
