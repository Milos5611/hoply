import AgentKit
@testable import AgentSystem
import Foundation
import os
import XCTest

func fakeClaude(in temp: TempDirectory) throws -> String {
    let path = try temp.write("bin/claude", """
        #!/bin/sh
        echo "$* [${CLAUDE_CONFIG_DIR:-default}]" >> "$HOME/../claude-calls"
        if [ -f "$HOME/../claude-fails" ]; then echo "boom: config is locked"; exit 1; fi
        if [ "$2" = add ] && [ -f "$HOME/../claude-add-fails" ]; then echo "boom: add failed"; exit 1; fi
        dir="${CLAUDE_CONFIG_DIR:-$HOME}"
        mkdir -p "$dir"
        if [ "$2" = add ]; then
          if grep -q '"hoply"' "$dir/.claude.json" 2>/dev/null; then echo "MCP server hoply already exists"; exit 1; fi
          printf '{"mcpServers":{"hoply":{"type":"http","url":"%s"}}}' "$8" > "$dir/.claude.json"
        else
          printf '{"mcpServers":{}}' > "$dir/.claude.json"
        fi
        """)
    XCTAssertEqual(chmod(path, 0o755), 0)
    return path
}

final class MCPConnectorTests: XCTestCase {
    private let fixedNow: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_794_330_000) }
    private let url = "http://127.0.0.1:4318/mcp"

    private func connector(_ temp: TempDirectory, port: Int = 4318, edition: Edition = .direct,
                           grants: FolderGrants? = nil, claude: String? = nil,
                           claudeDirectory: String = "claude") -> AgentConnector {
        AgentConnector(claudeConfigDirectory: temp.path(claudeDirectory), copilotHome: temp.path("copilot"),
                       codexHome: temp.path("codex"), geminiHome: temp.path("gemini"), port: port, edition: edition,
                       grants: grants ?? self.grants(), home: temp.path("home"), environment: [:],
                       claudeCandidates: claude.map { [$0] } ?? [], now: fixedNow)
    }

    private func grants() -> FolderGrants {
        let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)
        return FolderGrants(edition: .appStore, load: { saved.withLock { $0 } },
                            store: { data in saved.withLock { $0 = data } })
    }

    private func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

    private func files(in directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        XCTAssertEqual(stat(path, &info), 0)
        return info.st_mode & 0o777
    }

    private func calls(_ temp: TempDirectory) -> [String] {
        ((try? text(temp.path("claude-calls"))) ?? "").split(separator: "\n").map(String.init)
    }

    private let fileAgents: [ConnectableAgent] = [.copilotCLI, .codexCLI, .antigravityCLI]

    private func installAll(_ temp: TempDirectory) throws {
        for folder in ["home", "claude", "copilot", "codex", "gemini/antigravity-cli"] { try temp.mkdir(folder) }
    }

    func testPaths() throws {
        let temp = try TempDirectory()
        let connector = connector(temp)
        XCTAssertEqual(connector.mcpConfigPath(for: .copilotCLI), temp.path("copilot/mcp-config.json"))
        XCTAssertEqual(connector.mcpConfigPath(for: .codexCLI), temp.path("codex/config.toml"))
        XCTAssertEqual(connector.mcpConfigPath(for: .antigravityCLI), temp.path("gemini/config/mcp_config.json"))
        XCTAssertEqual(connector.mcpConfigPath(for: .claudeCode), temp.path("claude/.claude.json"))
        XCTAssertEqual(self.connector(temp, claudeDirectory: "home/.claude").claudeStatePath,
                       URL(fileURLWithPath: temp.path("home")).standardized.path + "/.claude.json",
                       "the default config folder keeps its state file in the home folder")
    }

    func testRegisterAndRemoveForTheAgentsHoplyWritesItself() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let toml = "model = \"x\"\n"
        let codex = try temp.write("codex/config.toml", toml)
        XCTAssertEqual(chmod(codex, 0o600), 0)
        let gemini = try temp.write("gemini/config/mcp_config.json", "")
        let connector = connector(temp)
        for agent in fileAgents {
            XCTAssertEqual(connector.mcpStatus(of: agent), .notRegistered, "\(agent)")
            XCTAssertEqual(try connector.connectMCP(agent).change, .added, "\(agent)")
            XCTAssertEqual(connector.mcpStatus(of: agent), .registered, "\(agent)")
            let written = try Data(contentsOf: URL(fileURLWithPath: connector.mcpConfigPath(for: agent)))
            XCTAssertEqual(try connector.connectMCP(agent).change, .unchanged, "\(agent)")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: connector.mcpConfigPath(for: agent))), written)
            XCTAssertEqual(connector.status(of: agent), .notConnected, "the MCP entry says nothing about the hooks")
        }
        XCTAssertEqual(mode(codex), 0o600)
        let stamp = files(in: temp.path("codex")).filter { $0.hasPrefix("config.toml.hoply-backup-") }
        XCTAssertEqual(stamp.count, 1)
        XCTAssertEqual(try text(temp.path("codex/" + stamp[0])), toml)
        XCTAssertEqual(files(in: temp.path("codex")), ["config.toml", stamp[0]], "no temporary file left")
        XCTAssertTrue(try text(gemini).contains(url))
        XCTAssertEqual(mode(temp.path("copilot/mcp-config.json")), 0o600)

        for agent in fileAgents {
            let other = self.connector(temp, port: 4400)
            XCTAssertEqual(other.mcpStatus(of: agent), .outdated, "\(agent)")
            let updated = try other.connectMCP(agent)
            XCTAssertEqual(updated.change, .updated, "\(agent)")
            XCTAssertNotNil(updated.backupPath, "\(agent)")
            XCTAssertEqual(try other.disconnectMCP(agent).change, .removed, "\(agent)")
            XCTAssertEqual(other.mcpStatus(of: agent), .notRegistered, "\(agent)")
            XCTAssertEqual(try other.disconnectMCP(agent).change, .unchanged, "\(agent)")
        }
        XCTAssertEqual(try text(codex), toml)
    }

    func testTheHooksAndTheMCPEntryAreReadApart() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let connector = connector(temp, claude: try fakeClaude(in: temp))
        for agent in ConnectableAgent.allCases {
            let setUp = connector.setUp(agent, connecting: true)
            XCTAssertTrue(try setUp.hooks.get().changed, "\(agent)")
            XCTAssertEqual(try setUp.mcp.get().change, .added, "\(agent)")
        }
        XCTAssertEqual(Set(connector.mcpStatuses().values.map { "\($0)" }), ["registered"])
        try connector.disconnectMCP(.copilotCLI)
        XCTAssertEqual(connector.status(of: .copilotCLI), .connected)
        XCTAssertEqual(connector.mcpStatus(of: .copilotCLI), .notRegistered)
        try connector.disconnect(.codexCLI)
        XCTAssertEqual(connector.status(of: .codexCLI), .notConnected)
        XCTAssertEqual(connector.mcpStatus(of: .codexCLI), .registered)
        for agent in ConnectableAgent.allCases {
            let setUp = connector.setUp(agent, connecting: false)
            XCTAssertNoThrow(try setUp.hooks.get(), "\(agent)")
            XCTAssertNoThrow(try setUp.mcp.get(), "\(agent)")
            XCTAssertEqual(connector.mcpStatus(of: agent), .notRegistered, "\(agent)")
        }
    }

    func testOneFailedHalfDoesNotLoseTheOther() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let broken = "{ not json"
        let mcp = try temp.write("copilot/mcp-config.json", broken)
        let hooks = try temp.write("codex/hooks.json", broken)
        let connector = connector(temp)

        let copilot = connector.setUp(.copilotCLI, connecting: true)
        XCTAssertTrue(try copilot.hooks.get().changed)
        XCTAssertThrowsError(try copilot.mcp.get()) { error in
            XCTAssertTrue(error.localizedDescription.contains("is not valid JSON"), error.localizedDescription)
        }
        XCTAssertEqual(try text(mcp), broken)
        guard case .unreadable = connector.mcpStatus(of: .copilotCLI) else { return XCTFail("expected unreadable") }

        let codex = connector.setUp(.codexCLI, connecting: true)
        XCTAssertThrowsError(try codex.hooks.get())
        XCTAssertEqual(try codex.mcp.get().change, .added)
        XCTAssertEqual(try text(hooks), broken)
    }

    func testAUsersOwnServerIsRefusedAndLeft() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let toml = "[mcp_servers.hoply]\nurl = \"https://example.com/mcp\"\n"
        let json = "{\"mcpServers\": {\"hoply\": {\"url\": \"https://example.com/mcp\"}}}"
        try temp.write("codex/config.toml", toml)
        try temp.write("copilot/mcp-config.json", json)
        try temp.write("gemini/config/mcp_config.json", json)
        let connector = connector(temp)
        for agent in fileAgents {
            XCTAssertEqual(connector.mcpStatus(of: agent), .foreign("https://example.com/mcp"), "\(agent)")
            XCTAssertThrowsError(try connector.connectMCP(agent)) { error in
                XCTAssertTrue(error.localizedDescription.contains("isn't Hoply's"), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("[mcp_servers.hoply]"),
                               "adding a second table would break the file")
            }
            XCTAssertEqual(try connector.disconnectMCP(agent).change, .leftForeign("https://example.com/mcp"))
        }
        XCTAssertEqual(try text(temp.path("codex/config.toml")), toml)
        XCTAssertEqual(try text(temp.path("copilot/mcp-config.json")), json)
        XCTAssertEqual(files(in: temp.path("copilot")), ["mcp-config.json"])
    }

    func testAnUnplaceableCodexConfigShowsTheLinesToAdd() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let toml = "mcp_servers = {}\n"
        let path = try temp.write("codex/config.toml", toml)
        XCTAssertThrowsError(try connector(temp).connectMCP(.codexCLI)) { error in
            XCTAssertTrue(error.localizedDescription.hasSuffix("as its own table it is:\n"
                + "[mcp_servers.hoply]\nurl = \"\(url)\""), error.localizedDescription)
        }
        XCTAssertEqual(try text(path), toml)
        XCTAssertEqual(files(in: temp.path("codex")), ["config.toml"])
    }

    func testALinkedConfigStaysALink() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let target = try temp.write("dotfiles/config.toml", "a = 1\n")
        let link = temp.path("codex/config.toml")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../dotfiles/config.toml")
        try connector(temp).connectMCP(.codexCLI)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), "../dotfiles/config.toml")
        XCTAssertTrue(try text(target).contains("[mcp_servers.hoply]"))
    }

    func testClaudeCodeRegistersThroughItsOwnCommand() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let claude = try fakeClaude(in: temp)
        let connector = connector(temp, claude: claude)
        XCTAssertNil(connector.manualMCPCommand(for: .claudeCode))
        XCTAssertEqual(connector.mcpStatus(of: .claudeCode), .notRegistered)
        XCTAssertEqual(try connector.connectMCP(.claudeCode).change, .added)
        XCTAssertEqual(connector.mcpStatus(of: .claudeCode), .registered)
        XCTAssertEqual(try connector.connectMCP(.claudeCode).change, .unchanged)
        let folder = URL(fileURLWithPath: temp.path("claude")).standardized.path
        XCTAssertEqual(calls(temp), ["mcp add --scope user --transport http hoply \(url) [\(folder)]"])

        let other = self.connector(temp, port: 4400, claude: claude)
        XCTAssertEqual(other.mcpStatus(of: .claudeCode), .outdated)
        XCTAssertEqual(try other.connectMCP(.claudeCode).change, .updated)
        XCTAssertEqual(Array(calls(temp).dropFirst()), [
            "mcp remove hoply --scope user [\(folder)]",
            "mcp add --scope user --transport http hoply http://127.0.0.1:4400/mcp [\(folder)]",
        ])
        XCTAssertEqual(try other.disconnectMCP(.claudeCode).change, .removed)
        XCTAssertEqual(try other.disconnectMCP(.claudeCode).change, .unchanged)
        XCTAssertEqual(calls(temp).count, 4)
    }

    func testTheDefaultClaudeFolderIsNotPassedToTheChild() throws {
        let temp = try TempDirectory()
        try temp.mkdir("home/.claude")
        let connector = connector(temp, claude: try fakeClaude(in: temp), claudeDirectory: "home/.claude")
        XCTAssertEqual(try connector.connectMCP(.claudeCode).change, .added)
        XCTAssertEqual(calls(temp).first?.hasSuffix("[default]"), true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path("home/.claude.json")))
        XCTAssertEqual(connector.mcpStatus(of: .claudeCode), .registered)
    }

    func testAFailingClaudeCommandReportsTheCommandToRun() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        try temp.write("claude-fails", "")
        let connector = connector(temp, claude: try fakeClaude(in: temp))
        XCTAssertThrowsError(try connector.connectMCP(.claudeCode)) { error in
            XCTAssertEqual(error.localizedDescription, "`claude mcp add` failed (boom: config is locked). "
                + "Run it yourself: claude mcp add --scope user --transport http hoply \(url)")
        }
    }

    func testAHalfDonePortChangeOffersOnlyTheStepThatIsLeft() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let claude = try fakeClaude(in: temp)
        try connector(temp, port: 4000, claude: claude).connectMCP(.claudeCode)
        let connector = connector(temp, claude: claude)
        let add = "claude mcp add --scope user --transport http hoply \(url)"

        try temp.write("claude-fails", "")
        XCTAssertThrowsError(try connector.connectMCP(.claudeCode)) { error in
            XCTAssertEqual(error.localizedDescription, "`claude mcp remove` failed (boom: config is locked). "
                + "Run it yourself: claude mcp remove hoply --scope user && \(add)")
        }
        XCTAssertEqual(connector.mcpStatus(of: .claudeCode), .outdated)

        try FileManager.default.removeItem(atPath: temp.path("claude-fails"))
        try temp.write("claude-add-fails", "")
        XCTAssertThrowsError(try connector.connectMCP(.claudeCode)) { error in
            XCTAssertEqual(error.localizedDescription,
                           "`claude mcp add` failed (boom: add failed). Run it yourself: \(add)")
        }
        XCTAssertEqual(connector.mcpStatus(of: .claudeCode), .notRegistered, "the old entry is already gone")
    }

    func testClaudeFromPATHRunsWithANodeFromPATH() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let script = try String(contentsOfFile: try fakeClaude(in: temp), encoding: .utf8)
        let claude = try temp.write("npm/bin/claude",
                                    script.replacingOccurrences(of: "#!/bin/sh", with: "#!/usr/bin/env node"))
        let node = try temp.write("node/bin/node", """
            #!/bin/sh
            echo "$1" >> "$HOME/../node-calls"
            exec /bin/sh "$@"
            """)
        XCTAssertEqual(chmod(claude, 0o755), 0)
        XCTAssertEqual(chmod(node, 0o755), 0)
        try temp.mkdir("folder/claude")
        let path = [".", "", temp.path("folder"), temp.path("npm/bin"), temp.path("node/bin")].joined(separator: ":")
        let connector = AgentConnector(
            claudeConfigDirectory: temp.path("claude"), copilotHome: temp.path("copilot"),
            codexHome: temp.path("codex"), port: 4318, edition: .direct, grants: grants(), home: temp.path("home"),
            environment: ["PATH": path], claudeCandidates: [])

        XCTAssertNil(connector.manualMCPCommand(for: .claudeCode))
        XCTAssertEqual(try connector.connectMCP(.claudeCode).change, .added)
        XCTAssertEqual(try text(temp.path("node-calls")), claude + "\n")
        XCTAssertEqual(connector.mcpStatus(of: .claudeCode), .registered)
    }

    func testOnlyAbsolutePATHFoldersAreSearchedOrPassedOn() {
        let environment = ["PATH": ".:bin::~/bin:/a/b:/c"]
        XCTAssertEqual(ClaudeCodeCLI.pathCandidates(environment), ["/a/b/claude", "/c/claude"])
        XCTAssertEqual(ClaudeCodeCLI.pathCandidates([:]), [])
        let child = ClaudeCodeCLI.childEnvironment(from: environment, executable: "/x/claude", home: "/h",
                                                   configDirectory: nil)
        XCTAssertEqual(child["PATH"], "/x:/a/b:/c:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    }

    func testAUsersOwnClaudeServerRunsNoCommand() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let json = "{\"mcpServers\": {\"hoply\": {\"type\": \"http\", \"url\": \"https://example.com/mcp\"}}}"
        let path = try temp.write("claude/.claude.json", json)
        let connector = connector(temp, claude: try fakeClaude(in: temp))
        XCTAssertThrowsError(try connector.connectMCP(.claudeCode))
        XCTAssertEqual(try connector.disconnectMCP(.claudeCode).change, .leftForeign("https://example.com/mcp"))
        XCTAssertEqual(calls(temp), [])
        XCTAssertEqual(try text(path), json)
    }

    func testWithoutTheClaudeBinaryTheCommandIsHandedBack() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let connector = connector(temp)
        let add = "claude mcp add --scope user --transport http hoply \(url)"
        XCTAssertEqual(connector.manualMCPCommand(for: .claudeCode), add)
        XCTAssertEqual(connector.manualMCPCommand(for: .claudeCode, connecting: false),
                       "claude mcp remove hoply --scope user")
        XCTAssertNil(connector.manualMCPCommand(for: .codexCLI))
        XCTAssertEqual(try connector.connectMCP(.claudeCode).change, .manual(add))
        XCTAssertEqual(try connector.disconnectMCP(.claudeCode).change, .unchanged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("claude/.claude.json")))
    }

    func testTheStoreEditionNeverRunsClaude() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let claude = try fakeClaude(in: temp)
        let add = "claude mcp add --scope user --transport http hoply \(url)"
        let connector = connector(temp, edition: .appStore, claude: claude)
        XCTAssertEqual(connector.mcpStatus(of: .claudeCode), .unknown, "outside every grant")
        XCTAssertEqual(connector.manualMCPCommand(for: .claudeCode), add)
        XCTAssertEqual(try connector.connectMCP(.claudeCode).change, .manual(add))
        XCTAssertEqual(try connector.disconnectMCP(.claudeCode).change,
                       .manual("claude mcp remove hoply --scope user"))
        XCTAssertEqual(calls(temp), [])

        let grants = grants()
        try grants.grant(temp.url, for: .claude)
        let granted = self.connector(temp, edition: .appStore, grants: grants, claude: claude)
        XCTAssertEqual(granted.mcpStatus(of: .claudeCode), .notRegistered)
        XCTAssertEqual(try granted.connectMCP(.claudeCode).change, .manual(add))
        XCTAssertEqual(calls(temp), [])
    }

    func testTheStoreEditionWritesOnlyInsideAGrant() throws {
        let temp = try TempDirectory()
        try installAll(temp)
        let grants = grants()
        let connector = connector(temp, edition: .appStore, grants: grants)
        for agent in fileAgents {
            XCTAssertEqual(connector.mcpAccessProblem(for: agent)?.kind, .needsFolderAccess(agent.folder))
            XCTAssertThrowsError(try connector.connectMCP(agent)) { error in
                XCTAssertEqual((error as? AgentConnectorError)?.kind, .needsFolderAccess(agent.folder))
                XCTAssertTrue(error.localizedDescription.contains("its MCP server"), error.localizedDescription)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path("codex/config.toml")))
        try grants.grant(temp.url, for: .codex)
        for agent in fileAgents {
            XCTAssertEqual(try connector.connectMCP(agent).change, .added, "\(agent)")
            XCTAssertEqual(connector.mcpStatus(of: agent), .registered, "\(agent)")
        }
    }
}
