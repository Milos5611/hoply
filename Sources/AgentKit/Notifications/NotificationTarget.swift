public enum NotificationTarget: Sendable, Equatable {
    case session(SessionKey)
    case limits
    case spending
    case localModel
    case update
    case panel

    public static let kindKey = "kind"
    public static let sourceKey = "source"
    public static let sessionKey = "session"

    public init?(userInfo: [AnyHashable: Any]) {
        guard let raw = userInfo[Self.kindKey] as? String, let kind = NotificationKind(rawValue: raw) else {
            return nil
        }
        switch kind {
        case .permission, .yourTurn:
            guard let source = (userInfo[Self.sourceKey] as? String).flatMap(AgentSource.init(rawValue:)),
                  let id = userInfo[Self.sessionKey] as? String else { return nil }
            self = .session(SessionKey(source: source, id: id))
        case .limit:
            self = .limits
        case .budget:
            self = .spending
        case .localModelOffline:
            self = .localModel
        case .update:
            self = .update
        }
    }
}
