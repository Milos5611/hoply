import Foundation

public struct MCPSpendQuery: Sendable, Equatable {
    public enum Target: Sendable, Equatable {
        case everything
        case folder(String)
        case project(String)
        case session(String)
    }

    public enum Period: String, CaseIterable, Sendable {
        case today
        case yesterday
        case last7Days = "last_7_days"
        case last30Days = "last_30_days"
        case thisMonth = "this_month"
        case allTime = "all_time"
    }

    public struct Day: Sendable, Equatable {
        public var year: Int
        public var month: Int
        public var day: Int

        public init(year: Int, month: Int, day: Int) {
            (self.year, self.month, self.day) = (year, month, day)
        }
    }

    public enum Range: Sendable, Equatable {
        case period(Period)
        case days(from: Day, to: Day?)
    }

    public struct Span: Sendable, Equatable {
        public var name: String
        public var interval: DateInterval?
        public var from: String?
        public var to: String?
    }

    public var target: Target
    public var agent: AgentSource?
    public var range: Range

    public init(target: Target = .everything, agent: AgentSource? = nil, range: Range = .period(.today)) {
        self.target = target
        self.agent = agent
        self.range = range
    }

    init(_ values: [String: String]) throws(MCPArgumentError) {
        let targets = ["session_id", "folder", "project"].filter { values[$0] != nil }
        guard targets.count < 2 else {
            throw MCPArgumentError("Give only one of `session_id`, `folder` and `project`.")
        }
        if let id = values["session_id"] {
            target = .session(id)
        } else if let folder = values["folder"] {
            target = .folder(folder)
        } else {
            target = values["project"].map { .project($0) } ?? .everything
        }
        if let name = values["agent"] {
            guard let source = AgentSource(rawValue: name) else {
                throw MCPArgumentError("`agent` must be one of " + Self.list(AgentSource.allCases.map(\.rawValue)) + ".")
            }
            agent = source
        }
        let hasRange = ["period", "from", "to"].contains { values[$0] != nil }
        if case .session = target, hasRange {
            throw MCPArgumentError("`session_id` counts the whole session: leave out `period`, `from` and `to`.")
        }
        if let from = values["from"] {
            guard values["period"] == nil else { throw MCPArgumentError("Give `period` or `from`, not both.") }
            range = .days(from: try Self.day(from, "from"), to: try values["to"].map { text throws(MCPArgumentError) in
                try Self.day(text, "to")
            })
        } else if values["to"] != nil {
            throw MCPArgumentError("`to` needs `from`.")
        } else if let name = values["period"] {
            guard let period = Period(rawValue: name) else {
                throw MCPArgumentError("`period` must be one of " + Self.list(Period.allCases.map(\.rawValue)) + ".")
            }
            range = .period(period)
        } else {
            range = .period(.today)
        }
    }

    private static func list(_ values: [String]) -> String { values.joined(separator: ", ") }

    private static func day(_ text: String, _ key: String) throws(MCPArgumentError) -> Day {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        let lengths = parts.map(\.count) == [4, 2, 2]
        let numbers = parts.compactMap { part in part.allSatisfy { ("0"..."9").contains($0) } ? Int(part) : nil }
        guard lengths, numbers.count == 3 else { throw MCPArgumentError("`\(key)` must be a day like 2026-12-21.") }
        let day = Day(year: numbers[0], month: numbers[1], day: numbers[2])
        guard day.start(in: .gmt) != nil else { throw MCPArgumentError("`\(key)`: \(text) is not a real day.") }
        return day
    }

    // `calendar` decides where a day or month starts, like the panel's totals; typed days are always Gregorian.
    public func span(now: Date, calendar: Calendar) throws(MCPArgumentError) -> Span {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        func back(_ days: Int) -> Date { calendar.date(byAdding: .day, value: -days, to: today) ?? today }
        let start: Date
        var end = tomorrow
        let name: String
        switch range {
        case .period(let period):
            name = period.rawValue
            switch period {
            case .today: start = today
            case .yesterday: (start, end) = (back(1), today)
            case .last7Days: start = back(6)
            case .last30Days: start = back(29)
            case .thisMonth: start = calendar.dateInterval(of: .month, for: now)?.start ?? today
            case .allTime: return Span(name: name, interval: nil, from: nil, to: nil)
            }
        case .days(let from, let to):
            name = "custom"
            guard let first = from.start(in: calendar.timeZone) else { throw MCPArgumentError("`from` is not a real day.") }
            start = first
            if let to {
                guard let last = to.start(in: calendar.timeZone),
                      let next = Day.gregorian(calendar.timeZone).date(byAdding: .day, value: 1, to: last) else {
                    throw MCPArgumentError("`to` is not a real day.")
                }
                end = next
            }
            guard start < end else {
                throw MCPArgumentError(to == nil ? "`from` is in the future." : "`from` must not be after `to`.")
            }
        }
        return Span(name: name, interval: DateInterval(start: start, end: end),
                    from: Day.text(start, in: calendar.timeZone),
                    to: Day.text(end.addingTimeInterval(-1), in: calendar.timeZone))
    }
}

extension MCPSpendQuery.Day {
    static func gregorian(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    func start(in zone: TimeZone) -> Date? {
        let calendar = Self.gregorian(zone)
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return parts.year == year && parts.month == month && parts.day == day ? date : nil
    }

    static func text(_ date: Date, in zone: TimeZone) -> String {
        let parts = gregorian(zone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
