import AgentKit
import Darwin
import Foundation

public struct AntigravityUsageReader: Sendable {
    public static let arguments = ["usage", "--json"]

    public let executable: String
    public let timeout: Duration

    public init(executable: String, timeout: Duration = .seconds(20)) {
        self.executable = executable
        self.timeout = timeout
    }

    public init?(home: String = UserHome.path, edition: Edition = .current) {
        guard edition.runsAgentCommands else { return nil }
        let candidates = [(home as NSString).appendingPathComponent(".local/bin/agy"), "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        guard let found = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        executable = found
        timeout = .seconds(20)
    }

    public func read(at time: Date = Date()) async -> [LimitSample]? {
        guard let data = await run() else { return nil }
        return AntigravityUsage.samples(from: data, at: time)
    }

    func run() async -> Data? {
        let output = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoply-agy-usage-\(UUID().uuidString).json")
        guard FileManager.default.createFile(atPath: output.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: output) else { return nil }
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Self.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
        process.standardInput = FileHandle.nullDevice
        // A file, not a pipe: a helper `agy` leaves running would hold a pipe open past the exit.
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        let (finished, ended) = AsyncStream.makeStream(of: Int32.self)
        process.terminationHandler = { process in
            ended.yield(process.terminationStatus)
            ended.finish()
        }
        do {
            try process.run()
        } catch {
            try? handle.close()
            return nil
        }
        let pid = process.processIdentifier
        let deadline = timeout
        let timer = Task.detached {
            do { try await Task.sleep(for: deadline) } catch { return }
            kill(pid, SIGTERM)
        }
        var status: Int32?
        for await code in finished { status = code }
        timer.cancel()
        try? handle.close()
        guard status == 0 else { return nil }
        return try? Data(contentsOf: output)
    }
}
