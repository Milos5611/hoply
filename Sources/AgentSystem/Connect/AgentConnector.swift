import AgentKit
import Foundation

public struct AgentConnectorError: Error, Equatable, LocalizedError, Sendable {
    public enum Kind: Equatable, Sendable {
        case unreadable
        case writeFailed
        case needsFolderAccess(AgentFolder)
        case linkOutsideGrant(AgentFolder, target: String, allow: String)
    }

    public let kind: Kind
    public let path: String
    public let message: String

    public var errorDescription: String? { message }
}

public struct ConnectOutcome: Equatable, Sendable {
    public let agent: ConnectableAgent
    public let path: String
    public let changed: Bool
    public var backupPath: String?
    public var renamedPath: String?
}

public struct AgentConnector: Sendable {
    public let claudeConfigDirectory: String
    public let copilotHome: String
    public let codexHome: String
    public let geminiHome: String
    public let port: Int
    public let edition: Edition
    public let home: String
    let grants: FolderGrants
    let environment: [String: String]
    let claudeCandidates: [String]
    private let now: @Sendable () -> Date

    public init(claudeConfigDirectory: String, copilotHome: String, codexHome: String, geminiHome: String? = nil,
                port: Int, edition: Edition = .current, grants: FolderGrants = .shared,
                home: String = UserHome.path,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                claudeCandidates: [String]? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.home = URL(fileURLWithPath: home).standardized.path
        self.environment = environment
        self.claudeCandidates = claudeCandidates ?? ClaudeCodeCLI.candidates(home: home)
        self.claudeConfigDirectory = URL(fileURLWithPath: claudeConfigDirectory).standardized.path
        self.copilotHome = URL(fileURLWithPath: copilotHome).standardized.path
        self.codexHome = URL(fileURLWithPath: codexHome).standardized.path
        let gemini = geminiHome ?? (URL(fileURLWithPath: codexHome).deletingLastPathComponent().path + "/.gemini")
        self.geminiHome = URL(fileURLWithPath: gemini).standardized.path
        self.port = port
        self.edition = edition
        self.grants = grants
        self.now = now
    }

    public init(settings: AppSettings, environment: [String: String] = ProcessInfo.processInfo.environment,
                home: String = UserHome.path, edition: Edition = .current, grants: FolderGrants = .shared) {
        self.init(claudeConfigDirectory: AgentFolder.claude.path(settings: settings, environment: environment, home: home),
                  copilotHome: AgentFolder.copilot.path(settings: settings, environment: environment, home: home),
                  codexHome: AgentFolder.codex.path(settings: settings, environment: environment, home: home),
                  geminiHome: AgentFolder.gemini.path(settings: settings, environment: environment, home: home),
                  port: settings.port, edition: edition, grants: grants, home: home, environment: environment)
    }

    public static func defaultClaudeConfigDirectory(environment: [String: String], home: String) -> String {
        AgentFolder.claude.defaultPath(environment: environment, home: home)
    }

    public static func defaultCopilotHome(environment: [String: String], home: String) -> String {
        AgentFolder.copilot.defaultPath(environment: environment, home: home)
    }

    public static func defaultCodexHome(environment: [String: String], home: String) -> String {
        AgentFolder.codex.defaultPath(environment: environment, home: home)
    }

    public var claudeSettingsPath: String { claudeConfigDirectory + "/settings.json" }
    public var claudeInstalledPluginsPath: String { claudeConfigDirectory + "/plugins/installed_plugins.json" }
    public var copilotHooksDirectory: String { copilotHome + "/hooks" }
    public var copilotHooksPath: String { copilotHooksDirectory + "/" + CopilotCLIHooks.fileName }
    public var codexHooksPath: String { codexHome + "/" + CodexHooks.fileName }
    public var antigravityConfigDirectory: String { geminiHome + "/" + AntigravityHooks.folderName }
    public var antigravityDataDirectory: String { geminiHome + "/" + AntigravityHooks.dataFolderName }
    public var antigravityHooksPath: String { antigravityConfigDirectory + "/" + AntigravityHooks.fileName }
    public var claudePlugin: ClaudeCodePlugin { ClaudeCodePlugin(port: port) }
    public var claudeHooks: ClaudeCodeHooks { ClaudeCodeHooks(port: port) }
    public var copilotHooks: CopilotCLIHooks { CopilotCLIHooks(port: port) }
    public var codexHooks: CodexHooks { CodexHooks(port: port) }
    public var antigravityHooks: AntigravityHooks { AntigravityHooks(port: port) }

    public func configDirectory(for agent: ConnectableAgent) -> String {
        switch agent {
        case .claudeCode: return claudeConfigDirectory
        case .copilotCLI: return copilotHome
        case .codexCLI: return codexHome
        case .antigravityCLI: return antigravityConfigDirectory
        }
    }

    public func configPath(for agent: ConnectableAgent) -> String {
        switch agent {
        case .claudeCode: return claudeSettingsPath
        case .copilotCLI: return copilotHooksPath
        case .codexCLI: return codexHooksPath
        case .antigravityCLI: return antigravityHooksPath
        }
    }

    // `~/.gemini` alone may be Gemini CLI's; `agy` makes its own data folder on first run.
    public func isInstalled(_ agent: ConnectableAgent) -> Bool {
        var isDirectory: ObjCBool = false
        let marker = agent == .antigravityCLI ? antigravityDataDirectory : configDirectory(for: agent)
        return FileManager.default.fileExists(atPath: marker, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    public func status(of agent: ConnectableAgent) -> ConnectionStatus {
        guard isInstalled(agent) else { return .notInstalled }
        if let problem = accessProblem(for: agent), case .linkOutsideGrant = problem.kind {
            return .unreadable(problem.message)
        }
        let data: Data?
        do {
            data = try Self.read(configPath(for: agent))
        } catch {
            return .unreadable(error.message)
        }
        switch agent {
        case .claudeCode:
            guard let data else { return .notConnected }
            do {
                let settings = try SettingsJSON.parse(data)
                let hooks = claudeHooks.status(of: settings)
                guard edition.needsFolderGrants, hooks == .notConnected else { return hooks }
                return pluginStatus(settings: settings)
            } catch {
                return .unreadable(Self.unreadable(claudeSettingsPath, error).message)
            }
        case .copilotCLI:
            return copilotHooks.status(ofFile: data)
        case .codexCLI:
            guard let data else { return .notConnected }
            do {
                return codexHooks.status(of: try SettingsJSON.parse(data))
            } catch {
                return .unreadable(Self.unreadable(codexHooksPath, error).message)
            }
        case .antigravityCLI:
            guard let data else { return .notConnected }
            do {
                return antigravityHooks.status(of: try SettingsJSON.parse(data))
            } catch {
                return .unreadable(Self.unreadable(antigravityHooksPath, error).message)
            }
        }
    }

    func pluginStatus(settings: [String: Any]) -> ConnectionStatus {
        let keys = ClaudeCodePlugin.enabledKeys(inSettings: settings)
        guard !keys.isEmpty,
              let installed = (try? Self.read(claudeInstalledPluginsPath)).flatMap({ $0 }),
              let plugins = try? SettingsJSON.parse(installed),
              let folder = ClaudeCodePlugin.installPath(forKeys: keys, installedPlugins: plugins) else {
            return .notConnected
        }
        let hooks = (try? Self.read(folder + "/" + ClaudeCodePlugin.hooksPath)).flatMap { $0 }
        return claudePlugin.status(installedHooks: hooks.flatMap { try? SettingsJSON.parse($0) })
    }

    public func statuses() -> [ConnectableAgent: ConnectionStatus] {
        Dictionary(uniqueKeysWithValues: ConnectableAgent.allCases.map { ($0, status(of: $0)) })
    }

    @discardableResult
    public func connect(_ agent: ConnectableAgent) throws(AgentConnectorError) -> ConnectOutcome {
        if let problem = accessProblem(for: agent) { throw problem }
        switch agent {
        case .claudeCode: return try editJSON(.claudeCode) { settings throws(SettingsJSONError) in
            try claudeHooks.connect(settings)
        }
        case .copilotCLI: return try connectCopilot()
        case .codexCLI: return try editJSON(.codexCLI) { file throws(SettingsJSONError) in
            try codexHooks.connect(file)
        }
        case .antigravityCLI: return try editJSON(.antigravityCLI) { file in antigravityHooks.connect(file) }
        }
    }

    @discardableResult
    public func disconnect(_ agent: ConnectableAgent) throws(AgentConnectorError) -> ConnectOutcome {
        if let problem = accessProblem(for: agent, followingLink: agent != .copilotCLI) { throw problem }
        switch agent {
        case .claudeCode: return try editJSON(.claudeCode) { settings in claudeHooks.disconnect(settings) }
        case .copilotCLI: return try disconnectCopilot()
        case .codexCLI: return try editJSON(.codexCLI) { file in codexHooks.disconnect(file) }
        case .antigravityCLI: return try editJSON(.antigravityCLI) { file in antigravityHooks.disconnect(file) }
        }
    }

    public func accessProblem(for agent: ConnectableAgent) -> AgentConnectorError? {
        accessProblem(for: agent, followingLink: true)
    }

    func accessProblem(for agent: ConnectableAgent, followingLink: Bool) -> AgentConnectorError? {
        accessProblem(for: agent, path: configPath(for: agent), followingLink: followingLink, adding: "its hooks")
    }

    // Sandboxed, the write lands where the path really is: a settings file linked elsewhere (or a linked hooks
    // folder) needs a grant there too, and Copilot's disconnect renames only the link.
    func accessProblem(for agent: ConnectableAgent, path: String, followingLink: Bool,
                       adding: String) -> AgentConnectorError? {
        guard edition.agentConfigWrites != .always else { return nil }
        let granted = grants.grants
        let folder = agent.folder
        let directory = FolderGrants.canonical(configDirectory(for: agent))
        guard edition.writesAgentConfig(at: directory, grants: granted) else {
            let message = granted.contains { $0.covers(directory, needsWrite: false) }
                ? "Hoply may only read \(Self.display(directory)). Allow it again so Hoply can add \(adding)."
                : "Allow \(Self.display(directory)) so Hoply can add \(adding) to \(Self.display(path))."
            return AgentConnectorError(kind: .needsFolderAccess(folder), path: path, message: message)
        }
        let written = followingLink ? [path, Self.resolvingLinks(path)] : [path]
        for file in written {
            let parent = FolderGrants.canonical((file as NSString).deletingLastPathComponent)
            guard !edition.writesAgentConfig(at: parent, grants: granted) else { continue }
            let target = (parent as NSString).appendingPathComponent((file as NSString).lastPathComponent)
            let allow = FolderGrantRules.covering(directory, parent)
            return AgentConnectorError(
                kind: .linkOutsideGrant(folder, target: target, allow: allow), path: path,
                message: "\(Self.display(path)) links to \(Self.display(target)), outside the folders Hoply may "
                    + "change. Allow \(Self.display(allow)), which holds both, so Hoply can add \(adding).")
        }
        return nil
    }

    private func editJSON(
        _ agent: ConnectableAgent, _ transform: ([String: Any]) throws(SettingsJSONError) -> [String: Any]?
    ) throws(AgentConnectorError) -> ConnectOutcome {
        let path = configPath(for: agent)
        return try edit(agent, path: path) { original throws(AgentConnectorError) in
            do throws(SettingsJSONError) {
                return try transform(original.map(SettingsJSON.parse) ?? [:]).map(SettingsJSON.encode)
            } catch {
                throw Self.unreadable(path, error)
            }
        }
    }

    // A nil from `transform` means nothing to change: no write, no backup.
    func edit(
        _ agent: ConnectableAgent, path: String, _ transform: (Data?) throws(AgentConnectorError) -> Data?
    ) throws(AgentConnectorError) -> ConnectOutcome {
        let original = try Self.read(path)
        guard let edited = try transform(original) else {
            return ConnectOutcome(agent: agent, path: path, changed: false)
        }
        try Self.createDirectory(configDirectory(for: agent))
        let target = Self.resolvingLinks(path)
        let permissions = Self.permissions(of: target) ?? 0o600
        var backup: String?
        if let original {
            backup = try Self.writeBackup(original, of: path, stamp: stamp(), permissions: permissions)
        }
        try Self.writeAtomically(edited, to: target, permissions: permissions)
        return ConnectOutcome(agent: agent, path: path, changed: true, backupPath: backup)
    }

    private func connectCopilot() throws(AgentConnectorError) -> ConnectOutcome {
        let path = copilotHooksPath
        let hooks = copilotHooks
        if hooks.status(ofFile: try? Self.read(path)) == .connected {
            return ConnectOutcome(agent: .copilotCLI, path: path, changed: false)
        }
        try Self.createDirectory((path as NSString).deletingLastPathComponent)
        let target = Self.resolvingLinks(path)
        try Self.writeAtomically(hooks.fileContents, to: target, permissions: Self.permissions(of: target) ?? 0o644)
        return ConnectOutcome(agent: .copilotCLI, path: path, changed: true)
    }

    private func disconnectCopilot() throws(AgentConnectorError) -> ConnectOutcome {
        let path = copilotHooksPath
        var info = stat()
        guard lstat(path, &info) == 0 else { return ConnectOutcome(agent: .copilotCLI, path: path, changed: false) }
        let base = "\(path).removed-\(stamp())"
        for attempt in 1...100 {
            let destination = attempt == 1 ? base : "\(base)-\(attempt)"
            if renamex_np(path, destination, UInt32(RENAME_EXCL)) == 0 {
                return ConnectOutcome(agent: .copilotCLI, path: path, changed: true, renamedPath: destination)
            }
            guard errno == EEXIST else { throw Self.writeFailed(path, errno) }
        }
        throw Self.writeFailed(path, EEXIST)
    }

    private func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: now())
    }

    static func read(_ path: String) throws(AgentConnectorError) -> Data? {
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw AgentConnectorError(kind: .unreadable, path: path,
                                      message: "\(display(path)) can't be read: \(error.localizedDescription)")
        }
    }

    static func unreadable(_ path: String, _ error: SettingsJSONError) -> AgentConnectorError {
        AgentConnectorError(kind: .unreadable, path: path, message: "\(display(path)) \(error.reason); fix it first.")
    }

    static func writeFailed(_ path: String, _ code: Int32) -> AgentConnectorError {
        AgentConnectorError(kind: .writeFailed, path: path,
                            message: "\(display(path)) can't be written: \(String(cString: strerror(code)))")
    }

    static func display(_ path: String) -> String {
        UserHome.abbreviating(path)
    }

    static func createDirectory(_ path: String) throws(AgentConnectorError) {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            throw AgentConnectorError(kind: .writeFailed, path: path,
                                      message: "\(display(path)) can't be created: \(error.localizedDescription)")
        }
    }

    // Dotfile managers link settings.json into a repo: edit the file the link points to, keep the link.
    static func resolvingLinks(_ path: String) -> String {
        var current = path
        for _ in 0..<32 {
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else { break }
            current = destination.hasPrefix("/")
                ? destination
                : ((current as NSString).deletingLastPathComponent as NSString).appendingPathComponent(destination)
        }
        return current
    }

    static func permissions(of path: String) -> mode_t? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return info.st_mode & 0o7777
    }

    static func writeBackup(_ data: Data, of path: String, stamp: String,
                            permissions: mode_t) throws(AgentConnectorError) -> String {
        let base = "\(path).hoply-backup-\(stamp)"
        for attempt in 1...100 {
            let backup = attempt == 1 ? base : "\(base)-\(attempt)"
            let descriptor = open(backup, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, permissions)
            if descriptor < 0 {
                guard errno == EEXIST else { throw writeFailed(backup, errno) }
                continue
            }
            try write(data, to: descriptor, path: backup, permissions: permissions)
            return backup
        }
        throw writeFailed(base, EEXIST)
    }

    static func writeAtomically(_ data: Data, to path: String, permissions: mode_t) throws(AgentConnectorError) {
        let directory = (path as NSString).deletingLastPathComponent
        let temporary = "\(directory)/.\((path as NSString).lastPathComponent).hoply-\(UUID().uuidString)"
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, permissions)
        guard descriptor >= 0 else { throw writeFailed(path, errno) }
        do {
            try write(data, to: descriptor, path: path, permissions: permissions)
        } catch {
            unlink(temporary)
            throw error
        }
        guard rename(temporary, path) == 0 else {
            let code = errno
            unlink(temporary)
            throw writeFailed(path, code)
        }
    }

    private static func write(_ data: Data, to descriptor: Int32, path: String,
                              permissions: mode_t) throws(AgentConnectorError) {
        defer { close(descriptor) }
        // open() applies the umask; the copy must keep the original's mode (settings.json is often 0600).
        guard fchmod(descriptor, permissions) == 0 else { throw writeFailed(path, errno) }
        let failure: Int32? = data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                offset += written
            }
            return fsync(descriptor) == 0 ? nil : errno
        }
        if let failure { throw writeFailed(path, failure) }
    }
}
