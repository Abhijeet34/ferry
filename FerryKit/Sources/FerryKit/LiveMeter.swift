import Foundation

/// Turns a download's running byte count into the numbers the screen shows. Nothing is
/// smoothed or held back: speed is the bytes of the last two seconds, time left uses the last
/// thirty, and every value comes from one reading, so the screen changes them together.
public struct LiveMeter: Sendable {
    public struct Reading: Sendable, Equatable {
        public var received: Int64
        public var total: Int64?
        /// Bytes a second over the last two seconds; nil until a second has been measured.
        public var bytesPerSecond: Double?
        /// From the last thirty seconds' speed; nil without a length or while nothing arrives.
        public var secondsLeft: Double?

        /// A reading from stored figures alone, before the meter has measured anything.
        public init(received: Int64, total: Int64?, bytesPerSecond: Double? = nil, secondsLeft: Double? = nil) {
            self.received = received
            self.total = total
            self.bytesPerSecond = bytesPerSecond
            self.secondsLeft = secondsLeft
        }

        /// Whole percent, rounded down, so 100 means every byte is here.
        public var percent: Int? {
            guard let total, total > 0 else { return nil }
            return Int(min(received, total) * 100 / total)
        }
    }

    public static let speedWindow: Double = 2
    public static let estimateWindow: Double = 30
    public static let resumeGap: Double = 5

    private var samples: [(time: Double, bytes: Int64)] = []
    private var total: Int64?

    public init(total: Int64? = nil) {
        self.total = total
    }

    /// Records the byte count seen at `time` (seconds on any steady clock).
    public mutating func record(received: Int64, total: Int64? = nil, at time: Double) {
        if let total { self.total = total }
        // A restart from zero (the server's file changed) makes earlier samples meaningless.
        if let last = samples.last, received < last.bytes { samples.removeAll() }
        // Readings come every second while a download runs; a longer silence means it was not
        // running (no network, paused), and that idle stretch is not its pace.
        if let last = samples.last, time - last.time > Self.resumeGap { samples.removeAll() }
        samples.append((time, received))
        samples.removeAll { time - $0.time > Self.estimateWindow }
    }

    public func reading() -> Reading {
        guard let now = samples.last else { return Reading(received: 0, total: total) }
        let speed = rate(over: Self.speedWindow, now: now)
        var left: Double?
        if let total, let average = rate(over: Self.estimateWindow, now: now), average > 0 {
            left = Double(max(0, total - now.bytes)) / average
        }
        return Reading(received: now.bytes, total: total, bytesPerSecond: speed, secondsLeft: left)
    }

    /// Bytes a second between the newest sample and the oldest one inside `window`; nil when
    /// they are less than a second apart, which is too short to call a speed.
    private func rate(over window: Double, now: (time: Double, bytes: Int64)) -> Double? {
        guard let from = samples.first(where: { now.time - $0.time <= window + 1e-9 }) else { return nil }
        let span = now.time - from.time
        guard span >= 1 - 1e-9 else { return nil }
        return Double(now.bytes - from.bytes) / span
    }
}

extension LiveMeter.Reading {
    /// "about 3 min"; a minute at least, since "about 0 min" says nothing.
    public var minutesLeft: Int? {
        secondsLeft.map { max(1, Int(($0 / 60).rounded(.up))) }
    }
}
