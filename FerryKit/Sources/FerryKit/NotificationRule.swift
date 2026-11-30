import Foundation

/// When Ferry posts a notification (PLAN.md Phase 5), decided apart from iOS's notification center
/// so the rules are tested on their own. The engines say what happened (`onNotice`), since the
/// store cannot be read while iOS holds Ferry suspended in the background.
public enum NotificationRule {
    public enum Kind: Sendable, Equatable {
        /// Arrived: passive, grouped into one thread.
        case finished
        /// Failed, a checksum mismatch included: active, with Retry, Paste a new link and Remove.
        case needsAttention
        /// Started once there was room, after the owner chose to wait for it (PLAN.md Phase 3b):
        /// good news like a finish, so passive and under the same switch.
        case startedWithRoom
    }

    /// Never while Ferry is in front, where the row already says it; otherwise only when iOS allows
    /// notifications and the owner's switch for that kind is on.
    public static func posts(_ kind: Kind, ferryInFront: Bool, authorized: Bool, finishedOn: Bool, attentionOn: Bool) -> Bool {
        guard !ferryInFront, authorized else { return false }
        return kind == .needsAttention ? attentionOn : finishedOn
    }

    /// One identifier per download, so a later state replaces the earlier notification.
    public static func identifier(_ id: Int64) -> String { "download-\(id)" }
}
