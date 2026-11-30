import Foundation
import Testing
@testable import FerryKit

@Suite("Live numbers")
struct LiveMeterTests {
    static let mib = 1_048_576.0

    /// Feeds one sample a second for the given speeds, in MiB/s, and returns the reading after each.
    private func readings(_ speeds: [Double], total: Int64? = nil) -> [LiveMeter.Reading] {
        var meter = LiveMeter(total: total)
        var bytes: Int64 = 0
        meter.record(received: 0, at: 0)
        return speeds.enumerated().map { second, speed in
            bytes += Int64(speed * Self.mib)
            meter.record(received: bytes, at: Double(second + 1))
            return meter.reading()
        }
    }

    @Test func speedIsTheRealBytesOfTheLastTwoSeconds() {
        // The table from the design review: a real dip must show within two seconds.
        let shown = readings([3.4, 3.9, 2.1, 2.0, 3.6]).map { ($0.bytesPerSecond ?? -1) / Self.mib }
        let expected = [3.4, (3.4 + 3.9) / 2, (3.9 + 2.1) / 2, (2.1 + 2.0) / 2, (2.0 + 3.6) / 2]
        for (got, want) in zip(shown, expected) {
            #expect(abs(got - want) < 0.001, "shown \(got), real \(want)")
        }
    }

    @Test func noSpeedIsClaimedBeforeASecondHasPassed() {
        var meter = LiveMeter()
        meter.record(received: 0, at: 0)
        meter.record(received: 500_000, at: 0.4)
        #expect(meter.reading().bytesPerSecond == nil)
    }

    @Test func timeLeftUsesThirtySecondsAndMayRiseOrFall() {
        let total = Int64(400 * Self.mib)
        // Thirty seconds at 4 MiB/s, then ten at 1 MiB/s.
        let all = readings(Array(repeating: 4, count: 30) + Array(repeating: 1, count: 10), total: total)
        let steady = all[29]
        #expect(abs(steady.secondsLeft! - Double(total - steady.received) / (4 * Self.mib)) < 0.01)
        // After the slowdown the window holds twenty seconds at 4 and ten at 1.
        let slow = all[39]
        let windowRate = (20 * 4 + 10 * 1) * Self.mib / 30
        #expect(abs(slow.secondsLeft! - Double(total - slow.received) / windowRate) < 0.01)
        #expect(slow.secondsLeft! > steady.secondsLeft!, "a real slowdown must be allowed to raise the estimate")
        #expect(slow.minutesLeft == Int((slow.secondsLeft! / 60).rounded(.up)))
    }

    @Test func aReadingIsOneSnapshotSoValuesChangeTogether() {
        var meter = LiveMeter(total: 1_000)
        meter.record(received: 0, at: 0)
        meter.record(received: 100, at: 1)
        let first = meter.reading()
        // Nothing recorded, nothing changes, however often the screen asks.
        #expect(meter.reading() == first)
        meter.record(received: 300, at: 2)
        let second = meter.reading()
        #expect(second.received == 300 && second.percent == 30 && second.bytesPerSecond == 150)
    }

    @Test func percentIsExactAndRoundsDown() {
        var meter = LiveMeter(total: 1_050)
        meter.record(received: 1_049, at: 0)
        #expect(meter.reading().percent == 99)
        meter.record(received: 1_050, at: 1)
        #expect(meter.reading().percent == 100)
        #expect(LiveMeter().reading().percent == nil)
    }

    @Test func aRestartFromZeroClearsTheOldSpeed() {
        var meter = LiveMeter(total: 1_000)
        meter.record(received: 0, at: 0)
        meter.record(received: 800, at: 1)
        meter.record(received: 10, at: 2)
        #expect(meter.reading().bytesPerSecond == nil)
        #expect(meter.reading().received == 10)
    }

    /// No readings for a while means the download was not running (the network dropped, or it was
    /// paused); time left after it resumes comes from the pace since then, not the idle gap.
    @Test func timeLeftAfterAGapUsesOnlyThePaceSinceTheResume() {
        let mb: Int64 = 1_000_000
        var meter = LiveMeter(total: 100 * mb)
        for second in 0...5 { meter.record(received: Int64(second) * mb, at: Double(second)) }
        for second in 25...27 { meter.record(received: Int64(second - 20) * mb, at: Double(second)) }
        let reading = meter.reading()
        #expect(reading.received == 7 * mb)
        #expect(reading.bytesPerSecond == Double(mb))
        #expect(reading.secondsLeft == 93)
    }
}

