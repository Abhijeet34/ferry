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
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "20000", "-removeChoice", "ask", "-saveFolderAsked", "YES"]
        app.launch()
        app.buttons["Finished"].firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Older'")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Archive-00033.zip"].waitForExistence(timeout: 60))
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

    /// Goal 12: search results inside 50 ms of each keystroke, and Finished's first page read for
    /// its first frame, over 20,000 finished downloads.
    func testSearchAndFirstPageOverTwentyThousand() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FERRY_PERF"] == "1", "device measurement; set FERRY_PERF=1")
        let app = XCUIApplication()
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "20000", "-removeChoice", "ask", "-saveFolderAsked", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["Finished"].firstMatch.waitForExistence(timeout: 60))
        let metrics = ["search", "firstPage"].map { XCTOSSignpostMetric(subsystem: "com.halderworks.ferry", category: "perf", name: $0) }
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: metrics, options: options) {
            app.buttons["Search"].firstMatch.tap()
            let field = app.searchFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText("Archive-1234")
            XCTAssertTrue(app.staticTexts["Archive-12345.zip"].waitForExistence(timeout: 10))
            // The ✕ beside the field ends the search and brings the tab bar back.
            app.buttons.allElementsBoundByIndex.first { $0.isHittable && $0.frame.minX >= field.frame.maxX - 1 && abs($0.frame.midY - field.frame.midY) < 22 }?.tap()
            app.buttons["Finished"].firstMatch.tap()
        }
    }
}

