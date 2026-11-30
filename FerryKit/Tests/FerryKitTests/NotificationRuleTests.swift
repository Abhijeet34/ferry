@testable import FerryKit
import Foundation
import Testing

@Suite("Notification rules")
struct NotificationRuleTests {
    /// Nothing while Ferry is in front or iOS refuses; otherwise each kind follows its own switch.
    @Test func eachKindFollowsItsSwitchAndNothingPostsWithFerryInFront() {
        let away = { (kind: NotificationRule.Kind, finished: Bool, attention: Bool) in
            NotificationRule.posts(kind, ferryInFront: false, authorized: true, finishedOn: finished, attentionOn: attention)
        }
        #expect(away(.finished, true, false))
        #expect(!away(.finished, false, true))
        #expect(away(.needsAttention, false, true))
        #expect(!away(.needsAttention, true, false))
        #expect(away(.startedWithRoom, true, false))
        #expect(!away(.startedWithRoom, false, true))
        #expect(!NotificationRule.posts(.finished, ferryInFront: true, authorized: true, finishedOn: true, attentionOn: true))
        #expect(!NotificationRule.posts(.needsAttention, ferryInFront: false, authorized: false, finishedOn: true, attentionOn: true))
    }
}
