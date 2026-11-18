import XCTest

/// Goal 12 on the iPhone 13: no dropped frames while scrolling 20,000 finished downloads.
/// Run on the device only: `TEST_RUNNER_FERRY_PERF=1 scripts/uitest.sh <udid>
/// -only-testing:FerryUITests/FerryPerformanceTests`; the simulator's frame timing says nothing
/// about the phone.
@MainActor
final class FerryPerformanceTests: XCTestCase {
    func testScrollingTwentyThousandFinishedDownloads() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FERRY_PERF"] == "1", "device measurement; set FERRY_PERF=1")
        let app = XCUIApplication()
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "20000", "-removeChoice", "ask"]
        app.launch()
        app.buttons["Finished"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Archive-00000.zip"].waitForExistence(timeout: 60))
        let list = app.collectionViews.firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        // The app's own intervals show where main-thread time goes while the list scrolls.
        let ours = ["tick", "days", "page", "sample"].map { XCTOSSignpostMetric(subsystem: "com.halderworks.ferry", category: "perf", name: $0) }
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric] + ours, options: options) {
            list.swipeUp(velocity: .fast)
            list.swipeUp(velocity: .fast)
            list.swipeUp(velocity: .fast)
        }
    }
}
