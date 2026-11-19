import Testing
@testable import FerryKit

@Suite("Why the queue holds")
struct QueueHoldTests {
    @Test func wiFiWithNothingOffRuns() {
        #expect(QueueHold.decide(connected: true, cellular: false, cellularAllowed: false, lowPower: false, pauseInLowPower: true) == nil)
    }

    @Test func cellularRunsOnlyWhenAllowed() {
        #expect(QueueHold.decide(connected: true, cellular: true, cellularAllowed: true, lowPower: false, pauseInLowPower: false) == nil)
        #expect(QueueHold.decide(connected: true, cellular: true, cellularAllowed: false, lowPower: false, pauseInLowPower: false) == .waitingForWiFi)
    }

    @Test func lowPowerPausesOnlyWhenTheOwnerAsked() {
        #expect(QueueHold.decide(connected: true, cellular: false, cellularAllowed: true, lowPower: true, pauseInLowPower: false) == nil)
        #expect(QueueHold.decide(connected: true, cellular: false, cellularAllowed: true, lowPower: true, pauseInLowPower: true) == .lowPower)
    }

    @Test func theOwnersSettingIsNamedBeforeAMissingConnection() {
        #expect(QueueHold.decide(connected: false, cellular: false, cellularAllowed: true, lowPower: true, pauseInLowPower: true) == .lowPower)
        #expect(QueueHold.decide(connected: false, cellular: false, cellularAllowed: true, lowPower: false, pauseInLowPower: true) == .noConnection)
    }
}
