import Foundation
import Testing
@testable import FerryKit

@Suite("Continued-task banner")
struct ContinuedProgressTests {
    private let start = Date(timeIntervalSince1970: 1_000)
    private let mib: Int64 = 1 << 20

    @Test func checkingAChecksumKeepsTheBannerMoving() {
        var progress = ContinuedProgress(now: start)
        // A 6 GB file has arrived; its bytes stop, and hashing them is the work now.
        progress.record(done: 6_000 * mib, expected: 12_000 * mib, at: start)
        for second in 1...60 {
            let hashed = Int64(second) * 100 * mib
            progress.record(done: 6_000 * mib + hashed, expected: 12_000 * mib, at: start.addingTimeInterval(Double(second)))
        }
        #expect(!progress.stalled(at: start.addingTimeInterval(60)), "a minute of hashing read as a stall")
    }

    @Test func aSlowLinkIsNotAStall() {
        var progress = ContinuedProgress(now: start)
        // 2 KB a second: under one MiB in 30 s, which a MiB unit reported as no progress.
        for second in 0...40 {
            progress.record(done: Int64(second) * 2_048, expected: 100 * mib, at: start.addingTimeInterval(Double(second)))
        }
        #expect(!progress.stalled(at: start.addingTimeInterval(40)))
    }

    @Test func nothingMovingForTwentySecondsIsAStall() {
        var progress = ContinuedProgress(now: start)
        progress.record(done: 10 * mib, expected: 100 * mib, at: start)
        progress.record(done: 10 * mib, expected: 100 * mib, at: start.addingTimeInterval(19))
        #expect(!progress.stalled(at: start.addingTimeInterval(19)))
        #expect(progress.stalled(at: start.addingTimeInterval(20)))
    }

    @Test func theBannerNeverRunsBackwardsOrFillsWithWorkLeft() {
        var progress = ContinuedProgress(now: start)
        progress.record(done: 50 * mib, expected: 100 * mib, at: start)
        // A download leaves the queue: the sums shrink, the banner does not.
        progress.record(done: 20 * mib, expected: 40 * mib, at: start.addingTimeInterval(1))
        #expect(progress.completed == 50 * 1_024)
        #expect(progress.total == 100 * 1_024)
        progress.record(done: 100 * mib, expected: 100 * mib, at: start.addingTimeInterval(2))
        #expect(progress.total > progress.completed, "the ring filled while the run was still going")
    }

    @Test(arguments: [
        (2, 0, 0, "2 downloads finished"),
        (1, 0, 0, "1 download finished"),
        (3, 1, 0, "1 download needs attention"),
        (0, 2, 0, "2 downloads need attention"),
        (0, 0, 2, "2 downloads waiting"),
        (0, 0, 0, "Ferry"),
    ])
    func theLastWordsSayWhatHappened(finished: Int, failed: Int, waiting: Int, title: String) {
        #expect(ContinuedProgress.summary(finished: finished, failed: failed, waiting: waiting, bytes: 5 * mib).title == title)
    }
}
