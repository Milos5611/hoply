import Foundation

public enum ProviderAccountRefresh {
    public static let interval: TimeInterval = 300

    public static func isDue(lastAttempt: Date?, now: Date, manual: Bool = false) -> Bool {
        guard !manual, let lastAttempt else { return true }
        let elapsed = now.timeIntervalSince(lastAttempt)
        return elapsed >= interval || elapsed < 0
    }
}
