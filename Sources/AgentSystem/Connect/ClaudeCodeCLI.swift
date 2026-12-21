import Darwin
import Foundation

struct ClaudeCodeCLI: Sendable {
    let executable: String
    let environment: [String: String]
    var timeout: TimeInterval = 30

    static func candidates(home: String) -> [String] {
        [(home as NSString).appendingPathComponent(".local/bin/claude"),
         (home as NSString).appendingPathComponent(".claude/local/claude"),
         "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    }

    static func pathCandidates(_ environment: [String: String]) -> [String] {
        folders(inPath: environment["PATH"]).map { ($0 as NSString).appendingPathComponent("claude") }
    }

    private static func folders(inPath path: String?) -> [String] {
        (path ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
    }

    static func isProgram(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    static func childEnvironment(from environment: [String: String], executable: String, home: String,
                                 configDirectory: String?) -> [String: String] {
        var result = environment
        result["HOME"] = home
        result["CLAUDE_CONFIG_DIR"] = configDirectory
        // An npm install of `claude` needs `node`, and an app opened from Finder has a bare PATH.
        let folder = (executable as NSString).deletingLastPathComponent
        result["PATH"] = ([folder] + folders(inPath: environment["PATH"])
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]).joined(separator: ":")
        return result
    }

    func run(_ arguments: [String]) -> String? {
        let output = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoply-claude-mcp-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: output.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: output) else { return "no temporary file" }
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do {
            try process.run()
        } catch {
            try? handle.close()
            return error.localizedDescription
        }
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            ended.wait()
            try? handle.close()
            return "no answer in \(Int(timeout)) seconds"
        }
        try? handle.close()
        guard process.terminationStatus != 0 else { return nil }
        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "exit \(process.terminationStatus)" : line
    }
}
