import AgentKit
import AgentSystem
import Foundation
import Testing

@Suite("Real storage (opt-in: HOPLY_REAL_STORAGE=1)")
struct RealStorageTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HOPLY_REAL_STORAGE"] == "1"))
    func scansTheRealFoldersQuickly() async throws {
        let map = StorageMap(settings: AppSettings())
        let access = Dictionary(uniqueKeysWithValues: StorageArea.ID.allCases.map { ($0, StorageAccess.full) })
        let scanner = StorageScanner(map: map)
        let clock = ContinuousClock()
        var areas: [StorageAreaSummary] = []
        let overview = try await clock.measure { areas = try await scanner.overview(access: access, running: []) }
        for area in areas {
            print("\(area.area.agent.rawValue) \(area.area.title): \(area.entry?.size ?? -1) bytes, \(area.entry?.items ?? 0) files")
        }
        let scratch = try #require(areas.first { $0.id == .claudeScratchpads }?.entry)
        var children: [StorageEntry] = []
        let level = try await clock.measure { children = try await scanner.children(of: scratch, access: access, running: []) }
        print("overview \(overview), scratch children \(level): \(children.count) rows")
        #expect(overview < .seconds(10))
        #expect(children.reduce(0) { $0 + $1.size } <= scratch.size)
    }
}
