import AgentKit
import Foundation

public struct AntigravityTranscriptIngester: Sendable {
    public let home: String

    public static var defaultHome: String {
        AgentFolder.gemini.defaultPath(environment: ProcessInfo.processInfo.environment, home: UserHome.path)
    }

    public init(home: String = AntigravityTranscriptIngester.defaultHome) {
        self.home = ClaudeTranscriptIngester.canonical(home)
    }

    public var dataDirectory: String { home + "/" + AntigravityHooks.dataFolderName }
    public var brainDirectory: String { dataDirectory + "/brain" }
    public var metadataPath: String { dataDirectory + "/cache/conversation_metadata.json" }
    public var lastConversationsPath: String { dataDirectory + "/cache/last_conversations.json" }
    public var indexFiles: [String] { [metadataPath, lastConversationsPath] }
    public var watchedDirectories: [String] { [brainDirectory] }

    public func transcriptPath(conversationID id: String) -> String {
        brainDirectory + "/" + id + "/.system_generated/logs/" + AntigravityTranscriptParser.fileName
    }

    public func fullTranscriptPath(conversationID id: String) -> String {
        brainDirectory + "/" + id + "/.system_generated/logs/" + AntigravityTranscriptParser.fullFileName
    }

    public func discover() -> [ClaudeTranscriptIngester.TranscriptFile] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: brainDirectory)) ?? []
        return names.filter(ResumeScript.isPlausibleSessionID).compactMap { id in
            let path = transcriptPath(conversationID: id)
            return FileTailer.status(of: path).map { ClaudeTranscriptIngester.TranscriptFile(path: path, stat: $0) }
        }
        .sorted { $0.stat.modified > $1.stat.modified }
    }

    public func isTranscript(_ path: String) -> Bool {
        guard let id = AntigravityTranscriptParser.conversationID(fromPath: path) else { return false }
        return path == transcriptPath(conversationID: id)
    }

    // The hooks name `transcript_full.jsonl`; the ledger reads its smaller sibling, which carries the same usage.
    public func ledgerPath(for path: String) -> String? {
        guard let id = AntigravityTranscriptParser.conversationID(fromPath: path),
              path == transcriptPath(conversationID: id) || path == fullTranscriptPath(conversationID: id) else {
            return nil
        }
        return transcriptPath(conversationID: id)
    }

    // Interactive conversations can lack workspace folders in the metadata; the newest one per folder is named apart.
    public func conversations() -> [String: AntigravityConversationInfo]? {
        let metadata = (try? Data(contentsOf: URL(fileURLWithPath: metadataPath))).flatMap(AntigravityConversationIndex.parse)
        let latest = (try? Data(contentsOf: URL(fileURLWithPath: lastConversationsPath)))
            .flatMap(AntigravityConversationIndex.latestByFolder)
        guard metadata != nil || latest != nil else { return nil }
        var result = metadata ?? [:]
        for (id, folder) in latest ?? [:] where result[id]?.cwd == nil {
            result[id, default: AntigravityConversationInfo()].cwd = folder
        }
        return result
    }
}
