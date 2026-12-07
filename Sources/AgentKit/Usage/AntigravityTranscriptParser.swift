import Foundation

public struct AntigravityConversationInfo: Sendable, Equatable {
    public var title: String?
    public var cwd: String?

    public init(title: String? = nil, cwd: String? = nil) {
        self.title = title
        self.cwd = cwd
    }
}

public enum AntigravityTranscriptParser {
    public static let keyPrefix = "ag:"
    public static let titleRank = CodexSessionIndex.titleRank
    public static let fileName = "transcript.jsonl"
    public static let fullFileName = "transcript_full.jsonl"

    public static func conversationID(fromPath path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 5, [fileName, fullFileName].contains(String(parts[parts.count - 1])),
              parts[parts.count - 2] == "logs", parts[parts.count - 3] == ".system_generated",
              parts[parts.count - 5] == "brain" else { return nil }
        let id = String(parts[parts.count - 4])
        return ResumeScript.isPlausibleSessionID(id) ? id : nil
    }

    public static func batch<Lines: Sequence>(lines: Lines, conversationID: String, transcriptPath: String,
                                              startsAtFileStart: Bool, conversation: AntigravityConversationInfo? = nil)
        -> LedgerBatch where Lines.Element == Data {
        let key = SessionKey(source: .antigravityCLI, id: conversationID)
        let cwd = conversation?.cwd.flatMap { $0.isEmpty ? nil : $0 }
        var usage: [UsageRecord] = []
        var firstAt: Date?
        var lastAt: Date?
        var prompts = 0
        for line in lines {
            guard let step = try? decoder.decode(Step.self, from: line) else { continue }
            let time = step.createdAt.flatMap(Timestamps.parse)
            if let time {
                firstAt = min(firstAt ?? time, time)
                lastAt = max(lastAt ?? time, time)
            }
            switch step.type {
            case "USER_INPUT":
                if step.source == nil || step.source == "USER_EXPLICIT" { prompts += 1 }
            case "PLANNER_RESPONSE":
                guard let index = step.stepIndex, let time else { continue }
                // `input_tokens` excludes the cached part; `output_tokens` includes thinking.
                let tokens = TokenCounts(input: max(step.inputTokens ?? 0, 0), output: max(step.outputTokens ?? 0, 0),
                                         cacheRead: max(step.cacheReadTokens ?? 0, 0))
                guard tokens.total > 0 else { continue }
                usage.append(UsageRecord(dedupeKey: "\(keyPrefix)\(conversationID):\(index)", source: .antigravityCLI,
                                         sessionID: conversationID, timestamp: time, model: step.model,
                                         tokens: tokens, cwd: cwd))
            default:
                continue
            }
        }
        guard firstAt != nil || !usage.isEmpty || startsAtFileStart else { return LedgerBatch(usage: usage) }
        let title = conversation?.title.flatMap { $0.isEmpty ? nil : $0 }
        let session = SessionUpdate(key: key, firstAt: firstAt, lastAt: lastAt, cwd: cwd,
                                    placeIsAuthoritative: cwd != nil, title: title,
                                    titleRank: title == nil ? 0 : titleRank, transcriptPath: transcriptPath,
                                    prompts: prompts, resetsTurns: startsAtFileStart)
        return LedgerBatch(usage: usage, sessions: [session])
    }

    private static let decoder = JSONDecoder()

    struct Step: Decodable {
        var stepIndex: Int?
        var source: String?
        var type: String?
        var createdAt: String?
        var model: String?
        var inputTokens: Int?
        var cacheReadTokens: Int?
        var outputTokens: Int?

        enum CodingKeys: String, CodingKey {
            case source, type, model
            case stepIndex = "step_index"
            case createdAt = "created_at"
            case inputTokens = "input_tokens"
            case cacheReadTokens = "cache_read_tokens"
            case outputTokens = "output_tokens"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            stepIndex = c.lenient(Int.self, .stepIndex)
            source = c.lenient(String.self, .source)
            type = c.lenient(String.self, .type)
            createdAt = c.lenient(String.self, .createdAt)
            model = c.lenient(String.self, .model)
            inputTokens = c.lenient(Int.self, .inputTokens)
            cacheReadTokens = c.lenient(Int.self, .cacheReadTokens)
            outputTokens = c.lenient(Int.self, .outputTokens)
        }
    }
}

public enum AntigravityConversationIndex {
    public static func parse(_ data: Data) -> [String: AntigravityConversationInfo]? {
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        var result: [String: AntigravityConversationInfo] = [:]
        for (id, entry) in file.conversations ?? [:] {
            guard let summary = entry.summary else { continue }
            let title = summary.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = summary.workspaceURIs?.lazy.compactMap(path(fromURI:)).first
            result[id] = AntigravityConversationInfo(title: title?.isEmpty == false ? title : nil, cwd: cwd)
        }
        return result
    }

    public static func latestByFolder(_ data: Data) -> [String: String]? {
        guard let folders = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        var result: [String: String] = [:]
        for (folder, id) in folders.sorted(by: { $0.key < $1.key }) where folder.hasPrefix("/") { result[id] = folder }
        return result
    }

    static func path(fromURI uri: String) -> String? {
        guard let url = URL(string: uri), url.isFileURL else { return uri.hasPrefix("/") ? uri : nil }
        let path = url.path
        return path.hasPrefix("/") ? path : nil
    }

    struct File: Decodable {
        var conversations: [String: Entry]?
    }

    struct Entry: Decodable {
        var summary: Summary?
    }

    struct Summary: Decodable {
        var title: String?
        var workspaceURIs: [String]?

        enum CodingKeys: String, CodingKey {
            case title = "Title"
            case workspaceURIs = "WorkspaceURIs"
        }
    }
}

public enum AntigravityUsage {
    public static func samples(from data: Data, at time: Date) -> [LimitSample]? {
        guard let output = try? JSONDecoder().decode(Output.self, from: data),
              let groups = output.command?.data?.groups else { return nil }
        var samples: [LimitSample] = []
        for bucket in groups.flatMap({ $0.buckets ?? [] }) {
            guard let id = bucket.id, let window = bucket.window, let remaining = bucket.remainingFraction,
                  remaining.isFinite, let kind = LimitKind.antigravity(bucketID: id, window: window) else { continue }
            let used = (1 - min(max(remaining, 0), 1)) * 100
            samples.append(LimitSample(kind: kind, ts: time, utilization: used,
                                       resetsAt: bucket.resetTime.flatMap(Timestamps.parse)))
        }
        return samples
    }

    struct Output: Decodable {
        var command: Command?
    }

    struct Command: Decodable {
        var data: Payload?
    }

    struct Payload: Decodable {
        var groups: [Group]?
    }

    struct Group: Decodable {
        var buckets: [Bucket]?
    }

    struct Bucket: Decodable {
        var id: String?
        var window: String?
        var remainingFraction: Double?
        var resetTime: String?

        enum CodingKeys: String, CodingKey {
            case id, window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }
}
