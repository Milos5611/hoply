import Darwin
import Foundation

public enum ProcessDirectory {
    public static func cwd(of pid: Int32, notStartedAfter: Date? = nil) -> String? {
        guard pid > 0 else { return nil }
        if let limit = notStartedAfter, let started = startTime(of: pid), started > limit.addingTimeInterval(1) {
            return nil
        }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty || path == "/" ? nil : path
    }

    // Gone only when the kernel says so (ESRCH) or the pid now names a process started after `seen`; a process the
    // sandbox won't let Hoply look at counts as running, so the session waits for the 4 h sweep instead.
    public static func isRunning(_ pid: Int32, seen: Date) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) != 0, errno == ESRCH { return false }
        if let started = startTime(of: pid), started > seen.addingTimeInterval(1) { return false }
        return true
    }

    public static func startTime(of pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1e6)
    }
}
