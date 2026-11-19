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

    /// Phase 3b: no dropped frames scrolling the Queue while 10 downloads run at once, each
    /// row's numbers and ferry line updating every second.
    func testScrollingTheQueueWithTenDownloadsRunning() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FERRY_PERF"] == "1", "device measurement; set FERRY_PERF=1")
        let server = ProcessInfo.processInfo.environment["FERRY_SERVER"] ?? "http://127.0.0.1:8765"
        let links = (1...14).map { "\"\(server)/big/Disk-Image-\($0).dmg?mb=2000\"" }
        let app = XCUIApplication()
        app.launchArguments = ["-ferryReset", "YES", "-ferryAdd", "(\(links.joined(separator: ",")))", "-downloadsAtOnce", "10",
                               "-removeChoice", "ask", "-saveFolderAsked", "YES"]
        app.launch()
        // Ten moving: each row reads "… of 2 GB" once its bytes arrive.
        let moving = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 2 GB'"))
        let deadline = Date().addingTimeInterval(30)
        while moving.count < 6, Date() < deadline { usleep(500_000) }
        XCTAssertGreaterThanOrEqual(moving.count, 6, "the downloads did not start together")
        let list = app.collectionViews.firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        let ours = ["tick", "sample"].map { XCTOSSignpostMetric(subsystem: "com.halderworks.ferry", category: "perf", name: $0) }
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric] + ours, options: options) {
            list.swipeUp(velocity: .fast)
            list.swipeDown(velocity: .fast)
        }
    }
}

