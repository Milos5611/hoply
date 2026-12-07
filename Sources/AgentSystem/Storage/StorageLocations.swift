import AgentKit
import Darwin
import Foundation

public enum StorageGrantError: Error, Equatable, Sendable {
    case outsideFolder(expected: String, picked: String)
    case notOwnedFolder(String)
}

extension FolderGrants {
    public static let claudeScratchDefaultsKey = "HoplyScratchGrants"
    public static let claudeScratch = FolderGrants(defaultsKey: claudeScratchDefaultsKey)
}

extension StorageMap {
    public init(settings: AppSettings, environment: [String: String] = ProcessInfo.processInfo.environment,
                home: String = UserHome.path, uid: UInt32 = getuid()) {
        func path(_ folder: AgentFolder) -> String {
            ClaudeTranscriptIngester.canonical(folder.path(settings: settings, environment: environment, home: home))
        }
        let scratch = StorageMap.claudeScratchRoot(uid: uid)
        self.init(claudeConfig: path(.claude), claudeScratch: scratch, copilotHome: path(.copilot),
                  codexHome: path(.codex), geminiHome: path(.gemini), claudeScratchTrusted: StorageMap.isOwnedFolder(scratch, uid: uid))
    }

    // Anyone can create this name in sticky /private/tmp before Claude does: never resolve it, never trust a link.
    static func isOwnedFolder(_ path: String, uid: UInt32) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == uid
    }
}

public enum StorageGrants {
    public static func access(for map: StorageMap, folders: FolderGrants = .shared,
                              scratch: FolderGrants = .claudeScratch) -> [StorageArea.ID: StorageAccess] {
        var result: [StorageArea.ID: StorageAccess] = [:]
        for area in map.areas {
            guard map.trusts(area) else {
                result[area.id] = .notFound
                continue
            }
            let grants = area.grantScope == .claudeScratch ? scratch : folders
            result[area.id] = StorageAccess(grants.access(for: area.folder, at: area.root))
        }
        return result
    }

    @discardableResult
    public static func grantClaudeScratch(_ url: URL, map: StorageMap,
                                          scratch: FolderGrants = .claudeScratch) throws -> FolderGrant {
        let expected = map.claudeScratch
        guard map.claudeScratchTrusted else { throw StorageGrantError.notOwnedFolder(expected) }
        let picked = ClaudeTranscriptIngester.canonical(url.path)
        guard FolderGrantRules.pick(picked, expected: expected) != .other else {
            throw StorageGrantError.outsideFolder(expected: expected, picked: picked)
        }
        return try scratch.grant(url, for: .claude)
    }
}
