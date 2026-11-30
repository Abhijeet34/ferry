import Foundation

/// What Ferry tells iOS's continued-processing banner each beat, and when to end the task
/// itself. iOS posts its own "Task Failed" entry, which the owner cannot swipe away, when a task
/// reports no progress for about 30 seconds, whatever the app passes to `setTaskCompleted`
/// (Apple forums 808756, DTS, 2026). So progress counts all real work, checking a checksum
/// included, and a queue that has nothing moving ends its task first, with words of its own.
public struct ContinuedProgress: Sendable, Equatable {
    /// One unit is a KiB: in MiB a link slower than 35 KB/s reported no progress for 30 s.
    public static let unit: Int64 = 1 << 10
    /// Ends the task this long after the last advance, inside iOS's 30 seconds.
    public static let stallLimit: TimeInterval = 20

    public private(set) var completed: Int64 = 0
    public private(set) var total: Int64 = 1
    private var lastAdvance: Date

    public init(now: Date = Date()) {
        lastAdvance = now
    }

    /// `done` is bytes received plus bytes checked; `expected` is bytes to receive plus bytes
    /// to check. Both only ever grow on the banner, so it never runs backwards.
    public mutating func record(done: Int64, expected: Int64, at now: Date) {
        let units = done / Self.unit
        if units > completed {
            completed = units
            lastAdvance = now
        }
        // Never full while work remains: a full ring with work left reads as finished.
        total = max(total, expected / Self.unit, completed + 1)
    }

    /// Nothing has advanced for long enough that iOS would soon fail the task.
    public func stalled(at now: Date) -> Bool {
        now.timeIntervalSince(lastAdvance) >= Self.stallLimit
    }

    /// The banner's last words when Ferry ends its task: what the run achieved and what, if
    /// anything, waits on the owner, never the last "Downloading" line left standing.
    public static func summary(finished: Int, failed: Int, waiting: Int, bytes: Int64) -> (title: String, subtitle: String) {
        let files = { (count: Int) in count == 1 ? "1 download" : "\(count) downloads" }
        if failed > 0 {
            let done = finished > 0 ? "\(finished) finished · " : ""
            return (failed == 1 ? "1 download needs attention" : "\(failed) downloads need attention", "\(done)Open Ferry to see why")
        }
        if waiting > 0 {
            return ("\(files(waiting)) waiting", "Open Ferry to carry on")
        }
        if finished > 0 {
            return (finished == 1 ? "1 download finished" : "\(finished) downloads finished",
                    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        return ("Ferry", "Nothing left to download")
    }
}
