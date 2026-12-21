import AgentKit
import Foundation
import XCTest

final class CodexMCPConfigTests: XCTestCase {
    private let config = CodexMCPConfig(port: 4318)
    private let snippet = "[mcp_servers.hoply]\nurl = \"http://127.0.0.1:4318/mcp\"\n"

    private func connect(_ text: String, port: Int = 4318) throws -> String? {
        try CodexMCPConfig(port: port).connect(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    private func disconnect(_ text: String) throws -> String? {
        try config.disconnect(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    private func status(_ text: String) -> MCPStatus { config.status(of: Data(text.utf8)) }

    func testAMissingOrEmptyFileGetsOnlyTheTable() throws {
        XCTAssertEqual(config.status(of: nil), .notRegistered)
        XCTAssertEqual(try config.connect(nil), Data(snippet.utf8))
        XCTAssertEqual(try connect(""), snippet)
        XCTAssertEqual(try disconnect(snippet), "")
        XCTAssertNil(try connect(snippet), "nothing to change, nothing written")
        XCTAssertNil(try disconnect(""))
        XCTAssertNil(try config.disconnect(nil))
    }

    func testEveryOtherByteStays() throws {
        let user = """
            # top comment
            model = "gpt-5.5"   # trailing
            approval_policy    =   'on-request'
            notify = [
              "say", # inside an array
              "[mcp_servers.hoply]",
            ]

            [mcp_servers.other]
            command = "npx"
            args = ["-y", "server"]

            [projects."/Users/x/my project"]
            trust_level = "trusted"

            """
        let connected = try XCTUnwrap(try connect(user))
        XCTAssertEqual(connected, user + "\n" + snippet)
        XCTAssertEqual(status(connected), .registered)
        XCTAssertEqual(try disconnect(connected), user)
    }

    func testNoTrailingNewlineAndBlankEndings() throws {
        XCTAssertEqual(try connect("a = 1"), "a = 1\n\n" + snippet)
        XCTAssertEqual(try connect("a = 1\n\n"), "a = 1\n\n" + snippet)
        XCTAssertEqual(try connect("# only a comment"), "# only a comment\n\n" + snippet)
    }

    func testCRLFAndByteOrderMarkSurvive() throws {
        let user = "\u{FEFF}model = \"x\"\r\n\r\n[tui]\r\nanimations = false\r\n"
        let connected = try XCTUnwrap(try connect(user))
        XCTAssertEqual(Array(connected.utf8),
                       Array((user + "\r\n" + snippet.replacingOccurrences(of: "\n", with: "\r\n")).utf8))
        XCTAssertEqual(try disconnect(connected).map { Array($0.utf8) }, Array(user.utf8))
        let moved = try XCTUnwrap(try connect(connected, port: 4400))
        XCTAssertEqual(Array(moved.utf8), Array(connected.replacingOccurrences(of: "4318", with: "4400").utf8))
    }

    func testAHeaderInsideAStringOrCommentIsNotATable() throws {
        let texts = [
            "note = \"\"\"\n[mcp_servers.hoply]\nurl = \"https://example.com/mcp\"\n\"\"\"\n",
            "note = '''\n[mcp_servers.hoply]\n'''\n",
            "note = \"\"\"\nescaped \\\"\"\" still inside\n[mcp_servers.hoply]\n\"\"\"\n",
            "note = \"\"\"ends with two quotes\"\"\"\"\"\n# [mcp_servers.hoply]\n",
            "# [mcp_servers.hoply]\n# mcp_servers = {}\nx = \"[mcp_servers.hoply]\"\n",
        ]
        for text in texts {
            XCTAssertEqual(status(text), .notRegistered, text)
            let connected = try XCTUnwrap(try connect(text), text)
            XCTAssertEqual(connected, text + "\n" + snippet)
            XCTAssertEqual(try disconnect(connected), text)
        }
    }

    func testAnOtherPortReadsOutdatedAndOnlyTheURLChanges() throws {
        let user = """
            [mcp_servers.hoply]
              url = 'http://127.0.0.1:4000/mcp'  # mine
            startup_timeout_sec = 20
            enabled = true

            [mcp_servers.hoply.tools.sessions]
            approval_mode = "approve"

            [mcp_servers.other]
            url = "https://example.com/mcp"

            """
        XCTAssertEqual(status(user), .outdated)
        XCTAssertEqual(try connect(user),
                       user.replacingOccurrences(of: "'http://127.0.0.1:4000/mcp'", with: "\"http://127.0.0.1:4318/mcp\""))
    }

    func testDisconnectRemovesTheTableAndItsSubtablesAndKeepsComments() throws {
        let user = """
            model = "x"

            [mcp_servers.hoply]
            # why I kept this
            url = "http://127.0.0.1:4318/mcp"

            [mcp_servers.hoply.tools.sessions]
            approval_mode = "approve"

            # about the next one
            [mcp_servers.other]
            command = "x"

            [mcp_servers.hoply.tools.spend]
            approval_mode = "approve"

            """
        let removed = try XCTUnwrap(try disconnect(user))
        XCTAssertEqual(status(removed), .notRegistered)
        XCTAssertFalse(removed.contains("hoply"), removed)
        XCTAssertFalse(removed.contains("approval_mode"), removed)
        XCTAssertTrue(removed.contains("# why I kept this\n"), removed)
        XCTAssertTrue(removed.contains("# about the next one\n[mcp_servers.other]\ncommand = \"x\"\n"), removed)
        XCTAssertTrue(removed.hasPrefix("model = \"x\"\n"), removed)
    }

    func testOtherSpellingsOfTheHeaderAreFound() throws {
        for header in ["[ mcp_servers . hoply ]", "[mcp_servers.\"hoply\"]", "['mcp_servers'.'hoply'] # c",
                       "[\"mcp\\u005Fservers\".hoply]"] {
            let text = header + "\nurl = \"http://localhost:4318/mcp\"\n"
            XCTAssertEqual(status(text), .outdated, header)
            XCTAssertEqual(try connect(text), header + "\nurl = \"http://127.0.0.1:4318/mcp\"\n")
            XCTAssertEqual(try disconnect(text), "")
        }
    }

    func testAUsersOwnServerNamedHoplyIsLeftAlone() throws {
        for text in ["[mcp_servers.hoply]\nurl = \"https://example.com/mcp\"\n",
                     "[mcp_servers.hoply]\nurl = \"http://127.0.0.1:9000/sse\"\n",
                     "[mcp_servers.hoply]\ncommand = \"npx\"\nargs = [\"hoply\"]\n",
                     "[mcp_servers.hoply]\nenabled = false\n",
                     "[mcp_servers.hoply.env]\nA = \"1\"\n",
                     "mcp_servers.hoply.url = \"https://example.com/mcp\"\n"] {
            guard case .foreign = status(text) else { return XCTFail("\(text): \(status(text))") }
            XCTAssertThrowsError(try connect(text), text) { error in
                XCTAssertTrue((error as? CodexMCPError)?.reason.contains("isn't Hoply's") == true, "\(error)")
            }
            XCTAssertNil(try disconnect(text), text)
        }
    }

    func testWhatCantBePlacedSafelyIsRefused() throws {
        let texts = [
            "mcp_servers = {}\n",
            "mcp_servers = { other = { url = \"https://example.com/mcp\" } }\n",
            "[mcp_servers]\nhoply = { url = \"http://127.0.0.1:4000/mcp\" }\n",
            "[mcp_servers]\nhoply.url = \"http://127.0.0.1:4000/mcp\"\n",
            "mcp_servers.hoply.url = \"http://127.0.0.1:4000/mcp\"\n",
            "mcp_servers.hoply.enabled = true\n",
            "[[mcp_servers]]\nname = \"x\"\n",
            "[[mcp_servers.hoply]]\n",
            "[mcp_servers.hoply]\nurl = \"http://127.0.0.1:4318/mcp\"\n[mcp_servers.hoply]\n",
            "note = \"\"\"\nnever closed\n",
            "note = '''never closed",
            "a = \"no end\n",
            "a = [1, 2\n",
            "a = { b = 1\n",
            "[broken\n",
            "a = \"x\" b = 2\n",
            "just words\n",
            "a =\n",
        ]
        for text in texts {
            guard case .unreadable = status(text) else { return XCTFail("\(text): \(status(text))") }
            XCTAssertThrowsError(try connect(text), text)
            XCTAssertThrowsError(try disconnect(text), text)
        }
        XCTAssertThrowsError(try config.connect(Data([0x61, 0x20, 0x3D, 0x20, 0x22, 0xFF, 0x22])))
    }

    func testADottedEntryThatIsAlreadyRightReadsRegistered() throws {
        let text = "mcp_servers.hoply.url = \"http://127.0.0.1:4318/mcp\"\n"
        XCTAssertEqual(status(text), .registered)
        XCTAssertNil(try connect(text))
        XCTAssertThrowsError(try disconnect(text), "removing it safely isn't possible")
    }

    func testOtherServersWrittenWithDottedKeysDontStopAnAppend() throws {
        let text = "mcp_servers.other.url = \"https://example.com/mcp\"\nwhen = 1979-05-27 07:32:00\nn = -1.5e+3\n"
        XCTAssertEqual(try connect(text), text + "\n" + snippet)
    }
}

final class MCPJSONConfigTests: XCTestCase {
    private func parsed(_ text: String) throws -> [String: Any] { try SettingsJSON.parse(Data(text.utf8)) }

    private func json(_ object: [String: Any]?) -> String? {
        object.map { String(decoding: SettingsJSON.encode($0), as: UTF8.self) }
    }

    func testOnlyALoopbackMCPAddressIsHoplys() {
        for url in ["http://127.0.0.1:4318/mcp", "http://localhost:9/mcp", "http://[::1]:4318/mcp/",
                    "HTTP://LocalHost:4318/mcp"] {
            XCTAssertTrue(MCPRegistration.isHoplyURL(url), url)
        }
        for url in ["https://127.0.0.1:4318/mcp", "http://127.0.0.1:4318/sse", "http://192.168.1.2:4318/mcp",
                    "http://hoply.dev/mcp", "http://127.0.0.1.example.com/mcp", "http://a@127.0.0.1:4318/mcp",
                    "http://127.0.0.1:4318/mcp?x=1", "127.0.0.1:4318/mcp", ""] {
            XCTAssertFalse(MCPRegistration.isHoplyURL(url), url)
        }
    }

    func testEachAgentsEntry() throws {
        let url = "http://127.0.0.1:4318/mcp"
        let expected: [(MCPJSONConfig.Style, String)] = [
            (.copilotCLI, "{\"mcpServers\":{\"hoply\":{\"type\":\"http\",\"url\":\"\(url)\",\"tools\":[\"*\"]}}}"),
            (.antigravityCLI, "{\"mcpServers\":{\"hoply\":{\"url\":\"\(url)\"}}}"),
        ]
        for (style, text) in expected {
            let config = MCPJSONConfig(style: style, port: 4318)
            XCTAssertEqual(config.status(of: [:]), .notRegistered)
            let written = try XCTUnwrap(config.connect([:]))
            XCTAssertEqual(json(written), json(try parsed(text)))
            XCTAssertEqual(config.status(of: written), .registered)
            XCTAssertNil(config.connect(written))
            XCTAssertEqual(MCPJSONConfig(style: style, port: 4400).status(of: written), .outdated)
            XCTAssertEqual(json(config.disconnect(written)), json(["mcpServers": [String: Any]()]))
            XCTAssertNil(config.disconnect([:]))
        }
    }

    func testOtherServersAndTheUsersKeysStay() throws {
        let config = MCPJSONConfig(style: .copilotCLI, port: 4400)
        let file = try parsed("""
            {"other": 1, "mcpServers": {"x": {"command": "a"},
              "hoply": {"type": "http", "url": "http://127.0.0.1:4318/mcp", "tools": ["spend"]}}}
            """)
        let written = try XCTUnwrap(config.connect(file))
        XCTAssertEqual(json(written), json(try parsed("""
            {"other": 1, "mcpServers": {"x": {"command": "a"},
              "hoply": {"type": "http", "url": "http://127.0.0.1:4400/mcp", "tools": ["spend"]}}}
            """)))
        XCTAssertEqual(json(config.disconnect(written)),
                       json(try parsed("{\"other\": 1, \"mcpServers\": {\"x\": {\"command\": \"a\"}}}")))
    }

    func testAntigravityDropsTheOtherAddressKeys() throws {
        let config = MCPJSONConfig(style: .antigravityCLI, port: 4318)
        let file = try parsed("{\"mcpServers\": {\"hoply\": {\"serverUrl\": \"http://localhost:4318/mcp\"}}}")
        XCTAssertEqual(config.status(of: file), .outdated)
        XCTAssertEqual(json(config.connect(file)),
                       json(try parsed("{\"mcpServers\": {\"hoply\": {\"url\": \"http://127.0.0.1:4318/mcp\"}}}")))
    }

    func testAUsersOwnServerNamedHoplyIsNeverChanged() throws {
        let config = MCPJSONConfig(style: .copilotCLI, port: 4318)
        for entry in ["{\"url\": \"https://example.com/mcp\"}", "{\"command\": \"npx\"}", "{}", "\"x\"",
                      "{\"url\": \"http://127.0.0.1:4318/mcp\", \"serverUrl\": \"https://example.com/mcp\"}"] {
            let file = try parsed("{\"mcpServers\": {\"hoply\": \(entry)}}")
            guard case .foreign = config.status(of: file) else { return XCTFail(entry) }
            XCTAssertNil(config.connect(file), entry)
            XCTAssertNil(config.disconnect(file), entry)
        }
        let wrong = try parsed("{\"mcpServers\": []}")
        guard case .unreadable = config.status(of: wrong) else { return XCTFail("expected unreadable") }
        XCTAssertNil(config.connect(wrong))
    }

    func testClaudeStatusAndCommands() throws {
        let config = MCPJSONConfig(style: .claudeCode, port: 4318)
        let registration = config.registration
        XCTAssertEqual(registration.claudeAddCommand,
                       "claude mcp add --scope user --transport http hoply http://127.0.0.1:4318/mcp")
        XCTAssertEqual(registration.claudeRemoveCommand, "claude mcp remove hoply --scope user")
        let file = try parsed("{\"mcpServers\": {\"hoply\": {\"type\": \"http\", \"url\": \"http://127.0.0.1:4318/mcp\"}}}")
        XCTAssertEqual(config.status(of: file), .registered)
        let sse = try parsed("{\"mcpServers\": {\"hoply\": {\"type\": \"sse\", \"url\": \"http://127.0.0.1:4318/mcp\"}}}")
        XCTAssertEqual(config.status(of: sse), .outdated)
    }
}
