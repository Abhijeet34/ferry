import XCTest

/// A walk through every Phase 3a screen in light and dark, for design review: screenshots only,
/// no assertions beyond reaching each screen. Run with `TEST_RUNNER_FERRY_TOUR=1`.
@MainActor
final class FerryTourTests: XCTestCase {
    /// scripts/uitest.sh sets FERRY_SERVER to the Mac's LAN address when the tests run on a phone.
    private let server = ProcessInfo.processInfo.environment["FERRY_SERVER"] ?? "http://127.0.0.1:8765"
    private let app = XCUIApplication()

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// iOS's progress banner sits over Back for several seconds after a run starts, and the
    /// tap lands on the banner; XCUITest cannot see another process's view, so tap until the
    /// screen leaves (iPhone 13, 2026-11-19).
    private func back() {
        let button = app.buttons["BackButton"].firstMatch
        for _ in 0..<8 where button.exists {
            button.tap()
            if button.waitForNonExistence(timeout: 2) { return }
        }
    }

    func testTour() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FERRY_TOUR"] == "1", "design review only; set FERRY_TOUR=1")
        let links = ["/small/Field-Notes-2026.pdf?mb=4", "/missing/linux-6.18.tar.xz", "/big/ubuntu-26.04-desktop-arm64.iso?mb=6200",
                     "/big/Xcode_27.1.xip?mb=3100", "/big/Blender-5.2-macos.dmg?mb=420", "/big/Archive-Photos-2025.zip?mb=900"]
            .map { "\"\(server)\($0)\"" }
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .light ? "light" : "dark"
            app.launchArguments = ["-ferryReset", "YES", "-ferryAdd", "(\(links.joined(separator: ",")))", "-ferrySeedFinished", "40", "-removeChoice", "ask", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
            app.launch()
            XCTAssertTrue(app.staticTexts["ubuntu-26.04-desktop-arm64.iso"].waitForExistence(timeout: 20))
            sleep(3)
            shot("\(mode)-01-queue")
            // Pause then resume from the row, for the recording of rows moving between sections.
            app.buttons["Pause"].firstMatch.tap()
            sleep(2)
            app.buttons["Resume"].firstMatch.tap()
            sleep(2)
            app.staticTexts["ubuntu-26.04-desktop-arm64.iso"].tap()
            sleep(2)
            shot("\(mode)-02-detail-downloading")
            back()
            // The 404 reaches Needs attention only once the server has answered.
            XCTAssertTrue(app.staticTexts["linux-6.18.tar.xz"].waitForExistence(timeout: 20))
            app.staticTexts["linux-6.18.tar.xz"].tap()
            sleep(1)
            shot("\(mode)-03-detail-failed")
            back()
            // Slow tab switches, for the screen recording of the tab bar's glass.
            for name in ["Finished", "Queue", "Finished"] {
                app.buttons[name].firstMatch.tap()
                sleep(2)
            }
            shot("\(mode)-04-finished")
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Older'")).firstMatch.tap()
            sleep(2)
            shot("\(mode)-04b-finished-older")
            back()
            sleep(1)
            app.staticTexts["Field-Notes-2026.pdf"].firstMatch.tap()
            sleep(1)
            shot("\(mode)-05-detail-finished")
            back()
            app.buttons["Settings"].firstMatch.tap()
            sleep(2)
            shot("\(mode)-06-settings")
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ferry uses'")).firstMatch.tap()
            if app.buttons["Cancel"].waitForExistence(timeout: 10) {
                sleep(2)
                shot("\(mode)-06b-folder")
                app.buttons["Cancel"].tap()
                sleep(1)
            }
            // The folder sheet's dismissal must end before About can open.
            let about = app.buttons["About Ferry"]
            // The last row, built only once scrolled to.
            for _ in 0..<3 where !about.exists { app.swipeUp() }
            XCTAssertTrue(about.waitForExistence(timeout: 10))
            sleep(1)
            about.tap()
            let licences = app.buttons["Open-source licences"]
            XCTAssertTrue(licences.waitForExistence(timeout: 10), "About did not open")
            shot("\(mode)-07-about")
            licences.tap()
            sleep(1)
            shot("\(mode)-08-licences")
            back()
            app.buttons["Done"].firstMatch.tap()
            app.buttons["Queue"].firstMatch.tap()
            app.buttons["Add"].firstMatch.tap()
            let field = app.textFields["Link"]
            if field.waitForExistence(timeout: 5) {
                field.tap()
                field.typeText("\(server)/small/Report-Q3.pdf?mb=1")
                sleep(2)
                shot("\(mode)-09-add")
                app.buttons["Cancel"].firstMatch.tap()
            }
            app.staticTexts["Xcode_27.1.xip"].press(forDuration: 1.2)
            sleep(1)
            shot("\(mode)-10-press-and-hold")
            app.buttons["Remove…"].firstMatch.tap()
            if app.buttons["Remove download"].waitForExistence(timeout: 5) {
                sleep(1)
                shot("\(mode)-10b-remove")
            }
            // Tapping above the sheet cancels it.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
            sleep(1)
            app.buttons["Search"].firstMatch.tap()
            sleep(1)
            shot("\(mode)-11-search")
            app.terminate()
        }
    }
}
