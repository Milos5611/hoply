import AgentKit
import Darwin
import Foundation

public struct LocalStorageFacts: StoragePathFacts {
    public init() {}

    public func type(of path: String) -> StoragePathType {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        case S_IFLNK: return .symlink
        default: return .other
        }
    }

    public func children(of directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
    }
}

struct DirectoryTotals: Equatable, Sendable {
    var size: Int64 = 0
    var items = 0
    var modified: Date?

    mutating func add(_ info: stat, countsAsItem: Bool) {
        size += Int64(info.st_blocks) * 512
        if countsAsItem { items += 1 }
        let time = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                        + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        modified = max(modified ?? time, time)
    }
}

enum DirectoryWalk {
    // FTS_PHYSICAL reports a symlink as an entry (lstat) and never walks through it.
    static func totals(of path: String) throws -> DirectoryTotals {
        var totals = DirectoryTotals()
        guard let root = strdup(path) else { return totals }
        defer { free(root) }
        var roots: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let fts = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return totals }
        defer { fts_close(fts) }
        var visited = 0
        while let entry = fts_read(fts) {
            visited += 1
            if visited.isMultiple(of: 1024) { try Task.checkCancellation() }
            let info = Int32(entry.pointee.fts_info)
            switch info {
            case FTS_D:
                if let stat = entry.pointee.fts_statp?.pointee { totals.add(stat, countsAsItem: false) }
            case FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                if let stat = entry.pointee.fts_statp?.pointee { totals.add(stat, countsAsItem: true) }
            default:
                break
            }
        }
        return totals
    }
}
