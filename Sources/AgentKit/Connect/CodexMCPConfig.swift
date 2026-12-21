import Foundation

public struct CodexMCPError: Error, Equatable, Sendable {
    public let reason: String
}

// A text edit, not a TOML rewrite: config.toml is the user's main Codex file, and every byte outside
// Hoply's own table has to stay as it is.
public struct CodexMCPConfig: Equatable, Sendable {
    public static let fileName = "config.toml"
    private static let table = ["mcp_servers", MCPRegistration.serverName]

    public let registration: MCPRegistration

    public init(port: Int) {
        registration = MCPRegistration(port: port)
    }

    public var snippet: String { snippetLines.joined(separator: "\n") }

    private var snippetLines: [String] {
        ["[\(Self.table.joined(separator: "."))]", "url = \(SettingsJSON.quoted(registration.url))"]
    }

    private struct Analysis {
        var status: MCPStatus
        var statements: [TOMLStatement] = []
        var owned: Set<Int> = []
        var url: Range<Int>?
        var definedElsewhere = false
    }

    public func status(of data: Data?) -> MCPStatus {
        analyze([UInt8](data ?? Data())).status
    }

    public func connect(_ data: Data?) throws(CodexMCPError) -> Data? {
        let bytes = [UInt8](data ?? Data())
        let found = analyze(bytes)
        let edited: [UInt8]
        switch found.status {
        case .registered:
            return nil
        case .notRegistered:
            edited = appending(to: bytes)
        case .outdated:
            guard let url = found.url, !found.definedElsewhere else { throw unplaceable }
            var result = bytes
            result.replaceSubrange(url, with: Array(SettingsJSON.quoted(registration.url).utf8))
            edited = result
        case .foreign(let other):
            throw CodexMCPError(reason: "already has a server named \(MCPRegistration.serverName) that isn't Hoply's "
                + "(\(other))")
        case .unreadable(let reason):
            throw CodexMCPError(reason: reason)
        case .notInstalled, .unknown:
            return nil
        }
        guard analyze(edited).status == .registered else { throw unplaceable }
        return Data(edited)
    }

    public func disconnect(_ data: Data?) throws(CodexMCPError) -> Data? {
        let bytes = [UInt8](data ?? Data())
        let found = analyze(bytes)
        switch found.status {
        case .registered, .outdated:
            guard !found.definedElsewhere else { throw unplaceable }
            let edited = removing(found, from: bytes)
            guard analyze(edited).status == .notRegistered else { throw unplaceable }
            return Data(edited)
        case .unreadable(let reason):
            throw CodexMCPError(reason: reason)
        case .notInstalled, .notRegistered, .foreign, .unknown:
            return nil
        }
    }

    private var unplaceable: CodexMCPError {
        CodexMCPError(reason: "defines \(Self.table.joined(separator: ".")) in a way Hoply can't edit safely")
    }

    private func analyze(_ bytes: [UInt8]) -> Analysis {
        guard String(data: Data(bytes), encoding: .utf8) != nil else {
            return Analysis(status: .unreadable("is not UTF-8 text"))
        }
        let statements: [TOMLStatement]
        do {
            var scanner = TOMLScanner(bytes: bytes)
            statements = try scanner.statements()
        } catch {
            return Analysis(status: .unreadable("can't be read as TOML (line \(error.line))"))
        }

        var current: [String] = []
        var owned: Set<Int> = []
        var mains = 0
        var mainURL: TOMLValue?
        var mainCommand = false
        var subtables: Set<String> = []
        var elsewhere: [(path: [String], value: TOMLValue)] = []
        for (index, statement) in statements.enumerated() {
            switch statement.kind {
            case .table(let path, let isArray):
                current = path
                if isArray, path == [Self.table[0]] || path.starts(with: Self.table) {
                    return Analysis(status: .unreadable("defines \(path.joined(separator: ".")) as an array of tables"))
                }
                guard path.starts(with: Self.table) else { continue }
                owned.insert(index)
                if path.count == Self.table.count { mains += 1 } else { subtables.insert(path[Self.table.count]) }
            case .pair(let key, let value):
                if current.starts(with: Self.table) {
                    owned.insert(index)
                    guard current == Self.table else { continue }
                    if key == ["url"] { mainURL = value }
                    if key.first == "command" { mainCommand = true }
                    continue
                }
                let full = current + key
                if full == [Self.table[0]] {
                    return Analysis(status: .unreadable("defines mcp_servers as an inline table"))
                }
                if full.starts(with: Self.table) { elsewhere.append((full, value)) }
            }
        }

        if mains > 1 {
            return Analysis(status: .unreadable("has [\(Self.table.joined(separator: "."))] twice"))
        }
        var found = Analysis(status: .notRegistered, statements: statements, owned: owned)
        if !elsewhere.isEmpty {
            found.definedElsewhere = true
            let url = elsewhere.first { $0.path == Self.table + ["url"] }?.value.string
            if let url, !MCPRegistration.isHoplyURL(url) {
                found.status = .foreign(url)
            } else if owned.isEmpty, url == registration.url {
                found.status = .registered
            } else {
                found.status = .unreadable(unplaceable.reason)
            }
            return found
        }
        if mains == 0 {
            if !subtables.subtracting(["tools"]).isEmpty { found.status = .foreign("has no URL") }
            return found
        }
        if mainCommand {
            found.status = .foreign("runs a command")
        } else if let value = mainURL, let url = value.string {
            found.url = value.range
            if !MCPRegistration.isHoplyURL(url) {
                found.status = .foreign(url)
            } else {
                found.status = url == registration.url ? .registered : .outdated
            }
        } else {
            found.status = .foreign("has no URL")
        }
        return found
    }

    private func appending(to bytes: [UInt8]) -> [UInt8] {
        let newline: [UInt8] = zip(bytes, bytes.dropFirst()).contains { $0 == 0x0D && $1 == 0x0A } ? [0x0D, 0x0A] : [0x0A]
        var result = bytes
        let body = result.starts(with: TOMLScanner.byteOrderMark)
            ? result.count - TOMLScanner.byteOrderMark.count : result.count
        if body > 0 {
            if result.last != 0x0A { result += newline }
            let lastLine = result.dropLast().split(separator: 0x0A, omittingEmptySubsequences: false).last ?? []
            if !Self.isBlank(lastLine) { result += newline }
        }
        for line in snippetLines {
            result += Array(line.utf8) + newline
        }
        return result
    }

    private func removing(_ found: Analysis, from bytes: [UInt8]) -> [UInt8] {
        var runs: [[Range<Int>]] = []
        var previous = -2
        for index in found.owned.sorted() {
            if index == previous + 1 {
                runs[runs.count - 1].append(found.statements[index].lines)
            } else {
                runs.append([found.statements[index].lines])
            }
            previous = index
        }
        var result = bytes
        for run in runs.reversed() {
            guard let first = run.first, let last = run.last else { continue }
            var comments: [UInt8] = []
            for (before, after) in zip(run, run.dropFirst()) {
                for line in bytes[before.upperBound..<after.lowerBound].split(separator: 0x0A) where !Self.isBlank(line) {
                    comments += line + [0x0A]
                }
            }
            var start = first.lowerBound
            let end = last.upperBound
            if comments.isEmpty, start > 0, end == bytes.count || Self.isBlank(bytes[end...].prefix { $0 != 0x0A }) {
                let lineStart = bytes[..<(start - 1)].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
                if Self.isBlank(bytes[lineStart..<(start - 1)]) { start = lineStart }
            }
            result.replaceSubrange(start..<end, with: comments)
        }
        return result
    }

    private static func isBlank(_ line: some Sequence<UInt8>) -> Bool {
        line.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A }
    }
}
