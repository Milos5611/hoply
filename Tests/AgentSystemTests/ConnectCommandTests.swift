import AgentKit
import AgentSystem
import Foundation
import XCTest

final class ConnectCommandTests: XCTestCase {
    private struct Run {
        var code: Int32
        var output: [String]
        var errors: [String]
    }

    private let url = "http://127.0.0.1:4318/mcp"

    private func run(_ arguments: [String], temp: TempDirectory, environment extra: [String: String] = [:],
                     settings: AppSettings = AppSettings(), claude: Bool = true,
                     edition: Edition = .direct) throws -> Run {
        let binary = claude ? try fakeClaude(in: temp) : nil
        var environment = ["CLAUDE_CONFIG_DIR": temp.path("claude"), "COPILOT_HOME": temp.path("copilot"),
                           "CODEX_HOME": temp.path("codex")]
        environment.merge(extra) { $1 }
        var output: [String] = []
        var errors: [String] = []
        let code = ConnectCommand.run(arguments: arguments, environment: environment.filter { !$0.value.isEmpty },
                                      settings: settings, home: temp.path("home"), edition: edition,
                                      claudeCandidates: binary.map { [$0] } ?? [],
                                      output: { output.append($0) }, errors: { errors.append($0) })
        return Run(code: code, output: output, errors: errors)
    }

    private func connector(_ temp: TempDirectory, port: Int = 4318) -> AgentConnector {
        AgentConnector(claudeConfigDirectory: temp.path("claude"), copilotHome: temp.path("copilot"), codexHome: temp.path("codex"), port: port)
    }

    func testRequestDetection() {
        XCTAssertTrue(ConnectCommand.isRequested(["--connect"]))
        XCTAssertTrue(ConnectCommand.isRequested(["--disconnect", "copilot-cli"]))
        XCTAssertFalse(ConnectCommand.isRequested([]))
        XCTAssertFalse(ConnectCommand.isRequested(["--snapshot", "build/snapshots"]))
    }

    func testUsageErrors() throws {
        let temp = try TempDirectory()
        for arguments in [["claude-code", "--connect"], ["--connect", "qwen-code"], ["--connect", "--disconnect"]] {
            let result = try run(arguments, temp: temp)
            XCTAssertEqual(result.code, 2, "\(arguments)")
            XCTAssertTrue(result.output.isEmpty)
            XCTAssertTrue(result.errors.joined().contains(ConnectCommand.usage), "\(arguments)")
        }
        XCTAssertTrue(try run(["--connect", "qwen-code"], temp: temp).errors.joined().contains("Unknown agent \"qwen-code\""))
        for port in ["abc", "0", "70000"] {
            let result = try run(["--connect"], temp: temp, environment: ["HOPLY_PORT": port])
            XCTAssertEqual(result.code, 2, port)
            XCTAssertTrue(result.errors.joined().contains("HOPLY_PORT"), port)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("claude")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("copilot")))
    }

    func testNoNamesConnectsEveryAgentFound() throws {
        let temp = try TempDirectory()
        try temp.mkdir("claude")
        let result = try run(["--connect"], temp: temp)
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(result.errors, [])
        XCTAssertEqual(result.output, [
            "Claude Code hooks: connected to http://127.0.0.1:4318 (\(temp.path("claude/settings.json")))",
            "Claude Code MCP server: registered \(url) (\(temp.path("claude/.claude.json")))",
            "Copilot CLI: not found, skipped",
            "Codex CLI: not found, skipped",
            "Antigravity CLI: not found, skipped",
            "Next: restart running Claude Code sessions.",
            "Next: keep Hoply open, it serves the MCP server at \(url).",
            "Next: an agent may ask before it first uses a Hoply tool; the user approves it there.",
        ])
        XCTAssertEqual(connector(temp).status(of: .claudeCode), .connected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("copilot")))

        let again = try run(["--connect"], temp: temp)
        XCTAssertEqual(Array(again.output.prefix(2)), [
            "Claude Code hooks: already connected (\(temp.path("claude/settings.json")))",
            "Claude Code MCP server: already registered (\(temp.path("claude/.claude.json")))",
        ])
        XCTAssertFalse(again.output.contains { $0.hasPrefix("Next:") }, "nothing changed, nothing to do")

        let disconnect = try run(["--disconnect"], temp: temp)
        XCTAssertEqual(disconnect.code, 0)
        XCTAssertEqual(disconnect.output.count, 6)
        XCTAssertTrue(disconnect.output[0].hasPrefix(
            "Claude Code hooks: disconnected (\(temp.path("claude/settings.json")), backup: \(temp.path("claude/settings.json")).hoply-backup-"),
                      disconnect.output[0])
        XCTAssertEqual(Array(disconnect.output.dropFirst()), [
            "Claude Code MCP server: removed (\(temp.path("claude/.claude.json")))",
            "Copilot CLI: not found, skipped",
            "Codex CLI: not found, skipped",
            "Antigravity CLI: not found, skipped",
            "Next: restart running Claude Code sessions.",
        ])
        XCTAssertEqual(connector(temp).status(of: .claudeCode), .notConnected)
    }

    func testExplicitNamesConnectEvenWithoutTheFolder() throws {
        let temp = try TempDirectory()
        let result = try run(["--connect", "copilot-cli", "copilot-cli"], temp: temp)
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(Array(result.output.prefix(2)), [
            "Copilot CLI hooks: connected to http://127.0.0.1:4318 (\(temp.path("copilot/hooks/hoply.json")))",
            "Copilot CLI MCP server: registered \(url) (\(temp.path("copilot/mcp-config.json")))",
        ])
        XCTAssertEqual(connector(temp).status(of: .copilotCLI), .connected)
        XCTAssertEqual(connector(temp).status(of: .claudeCode), .notInstalled)

        let removed = try run(["--disconnect", "copilot-cli", "claude-code"], temp: temp)
        XCTAssertEqual(removed.code, 0)
        XCTAssertEqual(removed.output.count, 5)
        XCTAssertTrue(removed.output[0].hasPrefix("Copilot CLI hooks: disconnected (\(temp.path("copilot/hooks/hoply.json")), renamed to hoply.json.removed-"),
                      removed.output[0])
        XCTAssertEqual(Array(removed.output[2...]), [
            "Claude Code hooks: not connected, nothing to change (\(temp.path("claude/settings.json")))",
            "Claude Code MCP server: not registered, nothing to change (\(temp.path("claude/.claude.json")))",
            "Next: restart running Copilot CLI sessions.",
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("claude")))
    }

    func testPortComesFromTheEnvironmentThenTheSavedSettings() throws {
        let temp = try TempDirectory()
        var settings = AppSettings()
        settings.port = 4400
        XCTAssertEqual(try run(["--connect", "copilot-cli"], temp: temp, settings: settings).code, 0)
        XCTAssertEqual(connector(temp, port: 4400).status(of: .copilotCLI), .connected)

        let result = try run(["--connect", "copilot-cli"], temp: temp, environment: ["HOPLY_PORT": "4500"], settings: settings)
        XCTAssertEqual(result.output.first?.contains("connected to http://127.0.0.1:4500"), true)
        XCTAssertEqual(result.output[1].contains("updated to http://127.0.0.1:4500/mcp"), true, result.output[1])
        XCTAssertEqual(connector(temp, port: 4500).status(of: .copilotCLI), .connected)
    }

    func testFoldersComeFromTheEnvironmentThenSettingsThenHome() throws {
        let temp = try TempDirectory()
        var settings = AppSettings()
        settings.claudeConfigDir = temp.path("saved-claude")
        XCTAssertEqual(try run(["--connect", "claude-code"], temp: temp, settings: settings).code, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("saved-claude")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("claude/settings.json")))

        XCTAssertEqual(try run(["--connect", "claude-code"], temp: temp, environment: ["CLAUDE_CONFIG_DIR": ""],
                           settings: settings).code, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("saved-claude/settings.json")))

        let homeRun = try run(["--connect", "claude-code", "copilot-cli"], temp: temp,
                          environment: ["CLAUDE_CONFIG_DIR": "", "COPILOT_HOME": ""])
        XCTAssertEqual(homeRun.code, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("home/.claude/settings.json")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("home/.copilot/hooks/hoply.json")))
    }

    func testAScratchRunNeverEditsTheRealGeminiFolder() throws {
        let temp = try TempDirectory()
        try temp.mkdir("claude")
        try temp.mkdir("home/.gemini/antigravity-cli")
        let scratch = try run(["--connect"], temp: temp)
        XCTAssertEqual(scratch.code, 0)
        XCTAssertTrue(scratch.output.contains("Antigravity CLI: skipped, set HOPLY_GEMINI_HOME for a scratch copy too"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("home/.gemini/config/mcp_config.json")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("home/.gemini/config/hooks.json")))

        try temp.mkdir("gemini/antigravity-cli")
        let copy = try run(["--connect"], temp: temp, environment: ["HOPLY_GEMINI_HOME": temp.path("gemini")])
        XCTAssertTrue(copy.output.contains {
            $0.hasPrefix("Antigravity CLI hooks: connected to http://127.0.0.1:4318 (\(temp.path("gemini/config/hooks.json"))")
        }, copy.output.joined(separator: "\n"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("gemini/config/mcp_config.json")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("home/.gemini/config/hooks.json")))

        let named = try run(["--connect", "antigravity-cli"], temp: temp)
        XCTAssertEqual(named.code, 0, "naming the agent is a choice: the folder is the saved or default one")
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("home/.gemini/config/hooks.json")))

        var settings = AppSettings()
        settings.geminiHome = temp.path("saved-gemini")
        try temp.mkdir("saved-gemini/antigravity-cli")
        let saved = try run(["--connect", "antigravity-cli"], temp: temp, settings: settings)
        XCTAssertEqual(saved.code, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("saved-gemini/config/hooks.json")))
    }

    func testScratchRunsSkipEveryFolderOnlyHoplysVariableMoves() {
        XCTAssertEqual(AgentFolder.allCases.filter(\.hasHoplyOnlyVariable), [.gemini],
                       "agy reads no variable; Claude Code, Codex and Copilot read their own")
        XCTAssertEqual(ConnectCommand.skippedInScratchRun([:]), [], "a plain run uses the real folders")
        XCTAssertEqual(ConnectCommand.skippedInScratchRun(["CODEX_HOME": "/tmp/codex"]), [.gemini])
        XCTAssertEqual(ConnectCommand.skippedInScratchRun(["CODEX_HOME": "/tmp/codex", "HOPLY_GEMINI_HOME": "/tmp/g"]), [])
        XCTAssertEqual(ConnectCommand.skippedInScratchRun(["HOPLY_GEMINI_HOME": "/tmp/g"]), [])
        XCTAssertEqual(ConnectCommand.skippedInScratchRun(["CLAUDE_CONFIG_DIR": ""]), [], "an empty variable is unset")
    }

    func testAFailureReportsOnStderrAndContinues() throws {
        let temp = try TempDirectory()
        try temp.write("claude/settings.json", "{ not json")
        try temp.mkdir("copilot")
        let result = try run(["--connect"], temp: temp)
        XCTAssertEqual(result.code, 1)
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertTrue(result.errors[0].hasPrefix("Claude Code hooks: "), result.errors[0])
        XCTAssertTrue(result.errors[0].contains("is not valid JSON"), result.errors[0])
        XCTAssertTrue(result.output[0].hasPrefix("Claude Code MCP server: registered"), "the other half still runs")
        XCTAssertTrue(result.output[1].hasPrefix("Copilot CLI hooks: connected"), result.output[1])
        XCTAssertEqual(try String(contentsOfFile: temp.path("claude/settings.json"), encoding: .utf8), "{ not json")
    }

    func testHelpExitsZeroAndTouchesNothing() throws {
        let temp = try TempDirectory()
        XCTAssertTrue(ConnectCommand.isRequested(["--help"]))
        XCTAssertTrue(ConnectCommand.isRequested(["-h"]))
        for arguments in [["--help"], ["-h"], ["--connect", "--help"], ["--disconnect", "codex-cli", "-h"]] {
            for edition in [Edition.direct, .appStore] {
                let result = try run(arguments, temp: temp, edition: edition)
                XCTAssertEqual(result.code, 0, "\(arguments)")
                XCTAssertEqual(result.output, [ConnectCommand.help])
                XCTAssertEqual(result.errors, [])
            }
        }
        for part in ConnectableAgent.allCases.map(\.rawValue) + AgentFolder.allCases.map(\.environmentKey)
            + ["HOPLY_PORT", "Exit codes:", "  0 ", "  1 ", "  2 "] {
            XCTAssertTrue(ConnectCommand.help.contains(part), part)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("claude")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("codex")))
    }

    func testCodexNamesTheTrustStep() throws {
        let temp = try TempDirectory()
        let result = try run(["--connect", "codex-cli"], temp: temp)
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.output.contains("Next: run /hooks in Codex and trust Hoply's hooks."), "\(result.output)")
        XCTAssertTrue(result.output.contains("Codex CLI MCP server: registered \(url) (\(temp.path("codex/config.toml")))"))
    }

    func testAManualStepExitsOneWithTheCommandOnStderr() throws {
        let temp = try TempDirectory()
        let result = try run(["--connect", "claude-code"], temp: temp, claude: false)
        XCTAssertEqual(result.code, 1)
        XCTAssertEqual(result.errors, ["Claude Code MCP server: not registered, Hoply can't run `claude` here. "
            + "Run: claude mcp add --scope user --transport http hoply \(url)"])
        XCTAssertTrue(result.output.first?.hasPrefix("Claude Code hooks: connected") == true)
    }

    func testTheStoreEditionSaysWhatTheUserHasToDo() throws {
        let temp = try TempDirectory()
        var settings = AppSettings()
        settings.port = 4400
        let result = try run(["--connect"], temp: temp, settings: settings, edition: .appStore)
        XCTAssertEqual(result.code, 1)
        XCTAssertEqual(result.output, [])
        XCTAssertTrue(result.errors.first?.contains("Settings → Agents, and click Connect on each agent") == true)
        XCTAssertTrue(result.errors.first?.hasSuffix(
            "claude mcp add --scope user --transport http hoply http://127.0.0.1:4400/mcp") == true, "\(result.errors)")
    }
}
