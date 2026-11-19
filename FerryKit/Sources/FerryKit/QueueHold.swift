/// Why the queue is holding rather than downloading, or nil when nothing holds it. One place
/// decides it, so the engine, the rows and the tests agree on the same answer.
public enum QueueHold: Equatable, Sendable {
    /// The owner's own setting comes first: it explains the wait even with no connection.
    case lowPower
    case noConnection
    /// Connected over cellular with "Use cellular data" off.
    case waitingForWiFi

    public static func decide(connected: Bool, cellular: Bool, cellularAllowed: Bool, lowPower: Bool, pauseInLowPower: Bool) -> QueueHold? {
        if lowPower && pauseInLowPower { return .lowPower }
        if !connected { return .noConnection }
        if cellular && !cellularAllowed { return .waitingForWiFi }
        return nil
    }

    /// What a waiting row says.
    public var text: String {
        switch self {
        case .lowPower: "Waiting for Low Power Mode to end"
        case .noConnection: "Waiting for a connection"
        case .waitingForWiFi: "Waiting for Wi-Fi"
        }
    }

    /// The glyph beside it, the thing it waits for.
    public var symbol: String {
        switch self {
        case .lowPower: "battery.25percent"
        case .noConnection: "wifi.slash"
        case .waitingForWiFi: "wifi"
        }
    }
}
