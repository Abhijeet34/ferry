import Foundation
import Synchronization

/// One budget of bytes shared by every connection of every download, refilled at the owner's
/// speed limit; an overdrawn budget is repaid over time, so the total
/// rate holds at the limit however many connections share it. Readers charge what arrives;
/// connections ask for their next range only once the budget is back in credit.
public final class RateLimit: Sendable {
    private struct Budget {
        var available: Double = 0
        var refilled = ContinuousClock.now
    }

    private let limit: @Sendable () -> Int64?
    private let budget = Mutex(Budget())
    /// A quarter second's worth: enough that small reads never pause, small enough that the
    /// rate over any second stays close to the limit.
    private static let burst = 0.25

    /// - Parameter bytesPerSecond: asked on each read, so a change applies at once; nil or 0 is no limit.
    public init(bytesPerSecond: @escaping @Sendable () -> Int64?) {
        self.limit = bytesPerSecond
    }

    /// The limit now, nil when there is none.
    public var bytesPerSecond: Int64? {
        limit().flatMap { $0 > 0 ? $0 : nil }
    }

    /// Spends `bytes` and returns how long the reader should pause before reading more.
    public func spend(_ bytes: Int) -> Duration {
        let now = ContinuousClock.now
        return budget.withLock { budget in
            guard let rate = limit(), rate > 0 else {
                budget = Budget(available: 0, refilled: now)
                return .zero
            }
            let elapsed = (now - budget.refilled) / .seconds(1)
            budget.refilled = now
            let perSecond = Double(rate)
            // Debt is capped at three seconds' worth, above what every connection's reserved
            // piece adds up to: bytes already on their way when the limit was set must not stall
            // the download for minutes (244 MB owed froze it, 2026-11-19).
            budget.available = max(-3 * perSecond, min(perSecond * Self.burst, budget.available + elapsed * perSecond) - Double(bytes))
            return budget.available >= 0 ? .zero : .seconds(-budget.available / perSecond)
        }
    }
}
