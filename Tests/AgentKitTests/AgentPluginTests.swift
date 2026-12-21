import AgentKit
import Foundation
import XCTest

final class AgentPluginTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func json(_ path: String) throws -> [String: Any] {
        try SettingsJSON.parse(try Data(contentsOf: root.appendingPathComponent(path)))
    }

    func testThePluginIsNotTakenForTheHooksPlugin() throws {
        let marketplace = try json(".claude-plugin/marketplace.json")
        let entry = try XCTUnwrap((marketplace["plugins"] as? [[String: Any]])?.first)
        let name = try XCTUnwrap(entry["name"] as? String)
        let marketplaceName = try XCTUnwrap(marketplace["name"] as? String)
        XCTAssertNotEqual(marketplaceName, ClaudeCodePlugin.marketplace)
        XCTAssertEqual(ClaudeCodePlugin.enabledKeys(inSettings: ["enabledPlugins": ["\(name)@\(marketplaceName)": true]]),
                       [], "an enabled `hoply@…` reads as Hoply's hooks plugin: connected, and hooks installed twice")
        let folder = try XCTUnwrap(entry["source"] as? String)
        XCTAssertEqual(try json(folder + "/.claude-plugin/plugin.json")["name"] as? String, name)
    }

    func testThePluginServerIsTheEntryConnectRegisters() throws {
        let file = try json("plugins/hoply-tools/.mcp.json")
        let config = MCPJSONConfig(style: .claudeCode, port: HoplyEndpoint.defaultPort)
        XCTAssertEqual(config.status(of: file), .registered,
                       "Claude Code connects a plugin and a user server once only when their URLs match")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".mcp.json").path),
                       "a root .mcp.json would configure everyone who opens the repository")
    }

    func testTheSkillNamesEveryToolAndTheInstallSteps() throws {
        let skill = try String(contentsOf: root.appendingPathComponent("plugins/hoply-tools/skills/hoply/SKILL.md"),
                               encoding: .utf8)
        XCTAssertTrue(skill.hasPrefix("---\nname: hoply\ndescription: "))
        for tool in ["sessions", "spend", "limits", "budget"] {
            XCTAssertTrue(skill.contains("`\(tool)`"), tool)
        }
        for agent in ConnectableAgent.allCases {
            XCTAssertTrue(skill.contains("`\(agent.rawValue)`"), agent.rawValue)
        }
    }
}
