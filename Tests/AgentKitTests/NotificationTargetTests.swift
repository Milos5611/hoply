import XCTest
@testable import AgentKit

final class NotificationTargetTests: XCTestCase {
    private let session = SessionKey(source: .codexCLI, id: "session-1")

    private func userInfo(kind: String?, source: String? = nil, session: String? = nil) -> [AnyHashable: Any] {
        var userInfo: [AnyHashable: Any] = [:]
        userInfo[NotificationTarget.kindKey] = kind
        userInfo[NotificationTarget.sourceKey] = source
        userInfo[NotificationTarget.sessionKey] = session
        return userInfo
    }

    func testEveryKindGivesItsTarget() {
        for kind in Set(NotificationCause.allCases.map(\.kind)) {
            let expected: NotificationTarget
            switch kind {
            case .permission, .yourTurn: expected = .session(session)
            case .limit: expected = .limits
            case .budget: expected = .spending
            case .localModelOffline: expected = .localModel
            case .update: expected = .update
            }
            let info = userInfo(kind: kind.rawValue, source: session.source.rawValue, session: session.id)
            XCTAssertEqual(NotificationTarget(userInfo: info), expected, kind.rawValue)
        }
    }

    func testUnknownOrMissingKindGivesNothing() {
        for kind in ["something-else", nil] {
            let info = userInfo(kind: kind, source: session.source.rawValue, session: session.id)
            XCTAssertNil(NotificationTarget(userInfo: info), kind ?? "missing")
        }
    }

    func testSessionKindsNeedAKnownSourceAndASession() {
        for kind in [NotificationKind.permission, .yourTurn] {
            let source = session.source.rawValue
            XCTAssertNil(NotificationTarget(userInfo: userInfo(kind: kind.rawValue, session: session.id)))
            XCTAssertNil(NotificationTarget(userInfo: userInfo(kind: kind.rawValue, source: source)))
            XCTAssertNil(NotificationTarget(userInfo: userInfo(kind: kind.rawValue, source: "unknown-agent",
                                                               session: session.id)))
        }
    }
}
