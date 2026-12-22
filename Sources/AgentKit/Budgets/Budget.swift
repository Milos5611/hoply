import Foundation

public struct Budget: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum Scope: Equatable, Hashable, Sendable {
        case project(Int64)
        case agent(AgentSource)
    }

    public enum Period: String, Codable, CaseIterable, Sendable {
        case daily
        case monthly

        public func interval(containing date: Date, calendar: Calendar) -> DateInterval {
            let component: Calendar.Component = self == .daily ? .day : .month
            return calendar.dateInterval(of: component, for: date)
                ?? DateInterval(start: calendar.startOfDay(for: date), duration: 86_400)
        }

        var phrase: String { self == .daily ? "today" : "this month" }
        var perPhrase: String { self == .daily ? "per day" : "per month" }
        var nextPhrase: String { self == .daily ? "tomorrow" : "next month" }
    }

    public enum Action: String, Codable, CaseIterable, Sendable {
        case notify
        case deny
    }

    public static let defaultWarnShare = 0.8

    public var id: String
    public var name: String
    public var scope: Scope {
        didSet { if !canDeny { action = .notify } }
    }
    public var period: Period
    public var capUSD: Double
    public var warnShare: Double
    public var action: Action

    public init(id: String = UUID().uuidString, name: String = "", scope: Scope, period: Period, capUSD: Double,
                warnShare: Double = Budget.defaultWarnShare, action: Action = .notify) {
        self.id = id
        self.name = name
        self.scope = scope
        self.period = period
        self.capUSD = capUSD
        self.warnShare = warnShare
        self.action = action
        if !canDeny { self.action = .notify }
    }

    public var deniesSources: [AgentSource] {
        switch scope {
        case .agent(let source): return PreToolRequest.denyingSources.contains(source) ? [source] : []
        case .project: return PreToolRequest.denyingSources
        }
    }

    public var canDeny: Bool { !deniesSources.isEmpty }

    public var isValid: Bool {
        !id.isEmpty && capUSD.isFinite && capUSD > 0 && warnShare.isFinite && warnShare > 0 && warnShare < 1
    }

    public func title(projectName: String? = nil) -> String {
        let own = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        let scopeName: String
        switch scope {
        case .agent(let source): scopeName = source.displayName
        case .project: scopeName = projectName.flatMap { $0.isEmpty ? nil : $0 } ?? "Project"
        }
        return "\(scopeName) \(period == .daily ? "daily" : "monthly")"
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, scope, project, agent, period, capUSD, warnShare, action
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = container.lenient(String.self, .name) ?? ""
        switch try container.decode(String.self, forKey: .scope) {
        case "project": scope = .project(try container.decode(Int64.self, forKey: .project))
        case "agent": scope = .agent(try container.decode(AgentSource.self, forKey: .agent))
        default: throw DecodingError.dataCorruptedError(forKey: .scope, in: container, debugDescription: "scope")
        }
        period = try container.decode(Period.self, forKey: .period)
        capUSD = try container.decode(Double.self, forKey: .capUSD)
        warnShare = container.lenient(Double.self, .warnShare) ?? Self.defaultWarnShare
        action = container.lenient(Action.self, .action) ?? .notify
        if !canDeny { action = .notify }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        switch scope {
        case .project(let id):
            try container.encode("project", forKey: .scope)
            try container.encode(id, forKey: .project)
        case .agent(let source):
            try container.encode("agent", forKey: .scope)
            try container.encode(source, forKey: .agent)
        }
        try container.encode(period, forKey: .period)
        try container.encode(capUSD, forKey: .capUSD)
        try container.encode(warnShare, forKey: .warnShare)
        try container.encode(action, forKey: .action)
    }
}
