import XCTest

/// Drives every Phase 3a screen against scripts/test-server.py, which scripts/uitest.sh starts.
/// One launch seeds two finished files, one 404, one running and four waiting downloads.
@MainActor
final class FerryUITests: XCTestCase {
    /// scripts/uitest.sh sets FERRY_SERVER to the Mac's LAN address when the tests run on a phone.
    private let server = ProcessInfo.processInfo.environment["FERRY_SERVER"] ?? "http://127.0.0.1:8765"
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        // Add fills in a fresh copy, and -ferryReset makes every copy fresh again; each test
        // starts with nothing copied unless it copies itself. Text, not a link, so nothing is offered.
        UIPasteboard.general.items = []
        _ = copyOutsideFerry("")
        app = XCUIApplication()
        let links = [
            "/small/Field-Notes-2026.pdf?mb=4",
            "/small/IMG_4410.HEIC?mb=6",
            "/missing/linux-6.18.tar.xz",
            "/big/ubuntu-26.04-desktop-arm64.iso?mb=6200",
            "/big/Xcode_27.1.xip?mb=3100",
            "/big/Blender-5.2-macos.dmg?mb=420",
            "/big/Archive-Photos-2025.zip?mb=900",
            "/big/SF-Symbols-8.dmg?mb=210",
        ].map { "\"\(server)\($0)\"" }
        app.launchArguments = ["-ferryReset", "YES", "-ferryAdd", "(\(links.joined(separator: ",")))", "-removeChoice", "ask", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
    }

    private func launch(_ extra: [String] = []) {
        app.launchArguments += extra
        app.launch()
        XCTAssertTrue(app.staticTexts["linux-6.18.tar.xz"].waitForExistence(timeout: 20), "the 404 never reached Needs attention")
        XCTAssertTrue(reveal(app.staticTexts["ubuntu-26.04-desktop-arm64.iso"]), "the running download never appeared")
    }

    /// Copies text as another app would: the test server runs `simctl pbcopy` on the Mac. A
    /// copy the runner made itself never reached Ferry on iOS 27 simulators, and on a phone iOS
    /// keeps it from the runner ("not available at this time"). False where it cannot.
    private func copyOutsideFerry(_ text: String) -> Bool {
        var parts = URLComponents(string: "\(server)/pbcopy")!
        parts.queryItems = [URLQueryItem(name: "text", value: text)]
        // A semaphore, not an expectation: setUp is async, where wait(for:) is refused.
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var copied = false
        URLSession.shared.dataTask(with: parts.url!) { _, response, _ in
            copied = (response as? HTTPURLResponse)?.statusCode == 200
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 35)
        return copied
    }

    /// Opens one of Finished's Earlier folds: Yesterday, Previous 7 days or Older.
    private func fold(_ title: String) {
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "Finished has no \(title) fold")
        row.tap()
    }

    /// Lists build rows lazily, so at large text a row below the fold exists only once scrolled to.
    private func reveal(_ element: XCUIElement) -> Bool {
        for _ in 0..<6 {
            if element.waitForExistence(timeout: 3), element.isHittable, !underTabBar(element), !atBottomEdge(element) { return true }
            app.swipeUp()
        }
        return element.exists
    }

    /// The floating tab bar covers the list's last rows, which XCUITest still calls hittable; a
    /// tap there chose a tab (iPhone Duo simulator, iOS 27.2).
    private func underTabBar(_ element: XCUIElement) -> Bool {
        let bar = app.buttons["Queue"].firstMatch
        guard bar.exists, bar.isHittable else { return false }
        return element.frame.maxY > bar.frame.minY - 8 && element.frame.minY < bar.frame.maxY
    }

    /// A row mostly below the screen still counts as hittable, and the tap then lands on the home
    /// indicator's strip, 34 points high, and opens nothing (iPhone Duo simulator, iOS 27.2).
    private func atBottomEdge(_ element: XCUIElement) -> Bool {
        element.frame.midY > app.frame.maxY - 34
    }

    /// Show all sits at the end of a section, often under the tab bar until scrolled to.
    private func openShowAll(_ count: Int) {
        let link = app.buttons["Show all \(count)"]
        XCTAssertTrue(link.waitForExistence(timeout: 10), "no Show all \(count)")
        XCTAssertTrue(reveal(link), "Show all \(count) stayed under the tab bar")
        link.tap()
    }

    private func shot(_ name: String, of other: XCUIApplication? = nil) {
        let attachment = XCTAttachment(screenshot: (other ?? app).screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// While typing, the keyboard covers the tab bar; the ✕ beside the field puts it back.
    private func closeSearch() {
        let field = app.searchFields.firstMatch
        if field.exists, let close = app.buttons.allElementsBoundByIndex.first(where: {
            $0.isHittable && $0.frame.minX >= field.frame.maxX - 1 && abs($0.frame.midY - field.frame.midY) < 22
        }) {
            close.tap()
        }
        XCTAssertTrue(app.buttons["Queue"].firstMatch.waitForExistence(timeout: 5), "the tab bar did not come back after search")
    }

    private func tab(_ name: String) {
        app.buttons[name].firstMatch.tap()
    }

    /// Puts Ferry in the background. A Home press does nothing on the iPhone Duo simulator (iOS
    /// 27.1 and 27.2, 2026-12-17), and the tests then passed or failed with Ferry still on screen;
    /// opening another app leaves it on every device.
    private func leaveFerry() {
        XCUIDevice.shared.press(.home)
        if app.wait(for: .runningBackground, timeout: 3) { return }
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.activate()
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10), "Ferry never left the screen")
    }

    func testQueueShowsEveryState() {
        launch()
        XCTAssertTrue(app.staticTexts["Needs attention"].exists)
        XCTAssertTrue(app.staticTexts["No longer on the server"].exists)
        XCTAssertTrue(app.staticTexts["Downloading"].exists)
        XCTAssertTrue(app.staticTexts["Up next"].exists)
        shot("queue")
        openShowAll(4)
        XCTAssertTrue(app.staticTexts["SF-Symbols-8.dmg"].waitForExistence(timeout: 5))
        shot("queue-show-all")
        // A row in a pushed list opens its detail; on a phone it once did nothing (2026-11-19).
        app.staticTexts["SF-Symbols-8.dmg"].tap()
        XCTAssertTrue(app.staticTexts["Details"].waitForExistence(timeout: 5), "a row in Show all did not open its detail")
    }

    /// Widening the screen (unfolding, or a Max phone turned) keeps a detail opened from Show all:
    /// iOS moves the pushed screens into the detail column. Kept because a fix for a gap a review
    /// inferred here, setting the selection on widening, broke exactly this (2026-11-30).
    func testADetailOpenedFromShowAllStaysOpenWhenTheScreenWidens() throws {
        launch()
        openShowAll(4)
        let row = app.staticTexts["SF-Symbols-8.dmg"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.staticTexts["Details"].waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        sleep(2)
        // Only a screen that gains a detail column when turned can show the gap.
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 900, "this device stays one column when turned")
        shot("show-all-detail-widened")
        XCTAssertFalse(app.staticTexts["No download selected"].exists, "the detail column lost the open download")
        XCTAssertTrue(app.staticTexts["Details"].exists)
    }

    func testFailedDetailSaysWhatHappenedAndOffersRetry() {
        launch()
        app.staticTexts["linux-6.18.tar.xz"].tap()
        XCTAssertTrue(app.staticTexts["This file is no longer on the server"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Retry"].exists)
        XCTAssertTrue(app.buttons["Remove"].exists)
        shot("detail-failed")
    }

    func testPauseThenResumeTheRunningDownload() {
        launch()
        app.staticTexts["ubuntu-26.04-desktop-arm64.iso"].tap()
        let pause = app.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        shot("detail-downloading")
        pause.tap()
        let resume = app.buttons["Resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 10), "Pause did not stop the download")
        shot("detail-paused")
        resume.tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 10), "Resume did not restart the download")
    }

    func testFinishedFileLeadsWithOpenAndShare() {
        launch()
        tab("Finished")
        let row = app.staticTexts["Field-Notes-2026.pdf"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Today"].exists)
        shot("finished")
        row.tap()
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Share"].exists)
        shot("detail-finished")
    }

    /// As Instagram's bar: a finger pressed on one place and slid along the bar carries the
    /// selection with it, and lifting chooses the place it rests on.
    func testSlidingAlongTheTabBarChoosesWhereTheFingerLifts() {
        launch()
        let queue = app.buttons["Queue"].firstMatch
        let finished = app.buttons["Finished"].firstMatch
        let search = app.buttons["Search"].firstMatch
        queue.press(forDuration: 0.2, thenDragTo: search)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5), "lifting on Search did not open it")
        XCTAssertTrue(search.isSelected)
        search.press(forDuration: 0.2, thenDragTo: finished)
        XCTAssertTrue(app.staticTexts["Earlier"].waitForExistence(timeout: 5) || app.staticTexts["Today"].waitForExistence(timeout: 5), "lifting on Finished did not open it")
        XCTAssertTrue(finished.isSelected)
        XCTAssertFalse(search.isSelected)
        queue.tap()
        XCTAssertTrue(queue.isSelected, "a plain tap no longer chooses")
    }

    /// With nothing in Ferry, Search shows its empty state and no heading over an empty list.
    /// Downloads at once: three run together by default and the fourth waits; raising it to
    /// four in Settings starts the fourth at once (PLAN.md, Settings table).
    func testDownloadsAtOnceStartsMoreTogether() {
        if let flag = app.launchArguments.firstIndex(of: "-downloadsAtOnce") {
            app.launchArguments.removeSubrange(flag...flag + 1)
        }
        launch()
        let moving = { [app] (size: String) in app!.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "of \(size)")).firstMatch }
        XCTAssertTrue(moving("3.1 GB").waitForExistence(timeout: 20), "Xcode is not downloading beside Ubuntu")
        XCTAssertTrue(moving("420 MB").waitForExistence(timeout: 20), "Blender is not downloading beside them")
        XCTAssertFalse(moving("900 MB").exists, "a fourth started past the limit")
        shot("three-at-once")
        openSettings()
        let stepper = app.steppers.firstMatch
        XCTAssertTrue(stepper.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Downloads at once"].exists)
        stepper.buttons["Increment"].tap()
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(reveal(moving("900 MB")), "raising the limit did not start the fourth")
        XCTAssertGreaterThan(moved(moving("900 MB"), over: 3), 1, "the fourth shows a size but receives nothing")
        // Lowered to two, nothing is cut off: the four running carry on to their end.
        openSettings()
        XCTAssertTrue(stepper.waitForExistence(timeout: 5))
        stepper.buttons["Decrement"].tap()
        stepper.buttons["Decrement"].tap()
        app.buttons["Done"].firstMatch.tap()
        sleep(3)
        // The large ones: the 420 MB file can finish and leave the Queue during the test.
        for size in ["6.2 GB", "3.1 GB", "900 MB"] {
            XCTAssertTrue(reveal(moving(size)), "lowering the limit stopped the \(size) download")
            XCTAssertGreaterThan(moved(moving(size), over: 2), 0.5, "the \(size) download stopped receiving")
        }
    }

    /// "When you remove a download" in Settings: Keep the file and Delete the file both skip the
    /// question, and only Delete frees the space, as Settings' own storage line shows.
    func testTheRemoveChoiceKeepsOrDeletesTheFileWithoutAsking() {
        let files = ["Keep-Me.pdf", "Delete-Me.pdf"].map { "\"\(server)/small/\($0)?mb=8\"" }
        app.launchArguments = ["-ferryReset", "YES", "-ferryAdd", "(\(files.joined(separator: ",")))", "-saveFolderAsked", "YES"]
        // No -removeChoice here: a launch argument outranks what Settings saves, so the choice
        // made below would never take.
        app.launch()
        tab("Finished")
        XCTAssertTrue(app.staticTexts["Delete-Me.pdf"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Keep-Me.pdf"].waitForExistence(timeout: 30))
        let full = ferryUses(choosing: "Keep the file")
        XCTAssertGreaterThanOrEqual(full, 16, "the two files are not in Ferry's folder")
        // Settings rounds sizes over 10 MB to whole megabytes.
        removeWithoutAsking("Keep-Me.pdf")
        XCTAssertEqual(ferryUses(choosing: "Delete the file"), full, accuracy: 0.5, "Keep the file freed space")
        removeWithoutAsking("Delete-Me.pdf")
        XCTAssertEqual(ferryUses(choosing: nil), full / 2, accuracy: 1, "Delete the file did not free the file's 8.4 MB")
    }

    /// Opens Settings, optionally picks a removal choice, and reads Ferry's folder size in MB.
    private func ferryUses(choosing choice: String?) -> Double {
        openSettings()
        let usage = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Ferry uses'")).firstMatch
        XCTAssertTrue(usage.waitForExistence(timeout: 5))
        sleep(1)
        let megabytes = megabytes(String(usage.label.dropFirst("Ferry uses ".count)))
        if let choice {
            let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'When you remove a download'")).firstMatch
            XCTAssertTrue(reveal(picker))
            pick(choice, from: picker, until: app.buttons["When you remove a download, \(choice)"].firstMatch)
        }
        app.buttons["Done"].firstMatch.tap()
        return megabytes
    }

    /// Swipes a Finished row away and checks no question was asked and the removal went through.
    private func removeWithoutAsking(_ name: String) {
        app.staticTexts[name].swipeLeft()
        app.buttons["Remove"].firstMatch.tap()
        XCTAssertFalse(app.buttons["Remove from list, keep file"].waitForExistence(timeout: 2), "it asked despite the setting")
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        // Removal happens when Undo's five seconds run out.
        XCTAssertTrue(undo.waitForNonExistence(timeout: 15))
        XCTAssertFalse(app.cells.staticTexts[name].exists, "\(name) is still listed")
    }

    /// Speed limit: chosen in Settings, the Queue says so and its speed settles at the limit.
    func testASpeedLimitHoldsTheQueueToIt() {
        launch()
        openSettings()
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Speed limit'")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        pick("1 MB/s", from: picker, until: app.buttons["Speed limit, 1 MB/s"].firstMatch)
        shot("settings-speed-limit")
        app.buttons["Done"].firstMatch.tap()
        let line = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'limit 1 MB/s'")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 10), "the Queue does not say a limit is on")
        // The meter smooths over several seconds; give it time to settle from the unlimited start.
        sleep(12)
        let speed = line.label.components(separatedBy: " · ").first ?? ""
        let parts = speed.split(separator: " ")
        let value = Double(parts.first ?? "") ?? .infinity
        let megabytes = parts.last == "KB/s" ? value / 1000 : value
        XCTAssertLessThanOrEqual(megabytes, 1.15, "the queue runs at \(speed) under a 1 MB/s limit")
        shot("queue-speed-limit")
        // The bytes themselves, not the meter: about 10 MB in 10 s.
        let ubuntu = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 6.2 GB'")).firstMatch
        XCTAssertTrue(reveal(ubuntu))
        XCTAssertLessThanOrEqual(moved(ubuntu, over: 10), 12.5, "the download received more than the limit allows")
        // Kept across a quit: the limit still holds after opening Ferry again.
        app.terminate()
        app.launchArguments = ["-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        XCTAssertTrue(line.waitForExistence(timeout: 15), "the limit was lost on relaunch")
        XCTAssertTrue(reveal(ubuntu))
        sleep(4)
        XCTAssertLessThanOrEqual(moved(ubuntu, over: 10), 12.5, "after relaunch the download ran past the limit")
        // Off again: the Queue drops the limit and the speed climbs past it.
        openSettings()
        pick("No limit", from: picker, until: app.buttons["Speed limit, No limit"].firstMatch)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(line.waitForNonExistence(timeout: 10), "the Queue still says a limit is on")
        let free = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'MB/s ·'")).firstMatch
        let climbed = Date().addingTimeInterval(15)
        var now = 0.0
        while now <= 2, Date() < climbed {
            now = Double(free.label.split(separator: " ").first ?? "") ?? 0
            usleep(500_000)
        }
        XCTAssertGreaterThan(now, 2, "with no limit the queue stays at \(free.label)")
    }

    /// The bytes a row reports over `seconds`, in MB: the setting's effect, not its control.
    private func moved(_ row: XCUIElement, over seconds: UInt32) -> Double {
        let before = megabytes(row.label)
        sleep(seconds)
        return megabytes(row.label) - before
    }

    /// Megabytes in a row's "123 MB of 3.1 GB" line.
    private func megabytes(_ label: String) -> Double {
        let words = label.split(separator: " ")
        guard words.count >= 2, let value = Double(words[0].replacingOccurrences(of: ",", with: "")) else { return 0 }
        return words[1] == "GB" ? value * 1000 : words[1] == "KB" ? value / 1000 : value
    }

    /// Quit mid-download and open again: the running one carries on from what it had, not from
    /// zero, and one the owner paused stays paused. Quitting is not a way to stop; Pause is.
    func testAfterAQuitTheRunningOneCarriesOnAndAPausedOneStaysPaused() {
        launch()
        // Paused from its detail, where the key is large; the row's button sits inside the row.
        app.staticTexts["ubuntu-26.04-desktop-arm64.iso"].tap()
        app.buttons["Pause"].firstMatch.tap()
        app.buttons["BackButton"].firstMatch.tap()
        let xcode = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 3.1 GB'")).firstMatch
        // A new download reads "Connecting" before its first bytes.
        XCTAssertTrue(xcode.waitForExistence(timeout: 20) && reveal(xcode), "Xcode did not take the freed slot")
        let deadline = Date().addingTimeInterval(30)
        while megabytes(xcode.label) < 100, Date() < deadline { usleep(250_000) }
        let before = megabytes(xcode.label)
        XCTAssertGreaterThanOrEqual(before, 100)
        sleep(2)
        app.terminate()

        app.launchArguments = ["-removeChoice", "ask", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        let ubuntu = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paused'")).firstMatch
        XCTAssertTrue(ubuntu.waitForExistence(timeout: 15), "the paused download did not stay paused")
        XCTAssertTrue(xcode.waitForExistence(timeout: 20) && reveal(xcode), "the quit download did not carry on")
        XCTAssertGreaterThanOrEqual(megabytes(xcode.label), before, "it started again from \(xcode.label), not from \(before) MB")
        shot("after-relaunch")
    }

    /// The owner's case (2026-11-19): the connection drops mid-download and the app is closed.
    /// Opened with no connection, the download waits and keeps what it had; opened with one, it
    /// carries on from there by itself.
    func testOfflineAndClosedItWaitsThenCarriesOnByItself() {
        launch()
        let ubuntu = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 6.2 GB'")).firstMatch
        XCTAssertTrue(ubuntu.waitForExistence(timeout: 20))
        let deadline = Date().addingTimeInterval(30)
        while megabytes(ubuntu.label) < 100, Date() < deadline { usleep(250_000) }
        let before = megabytes(ubuntu.label)
        sleep(2)
        app.terminate()

        let again = ["-removeChoice", "ask", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launchArguments = again + ["-ferryPretendOffline", "YES"]
        app.launch()
        let waiting = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Waiting for a connection'")).firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 15), "with no connection the download did not say it waits")
        XCTAssertGreaterThanOrEqual(megabytes(waiting.label), before, "offline it shows \(waiting.label), less than the \(before) MB it had")
        shot("offline-after-relaunch")
        app.terminate()

        app.launchArguments = again
        app.launch()
        XCTAssertTrue(ubuntu.waitForExistence(timeout: 20), "online again the download did not carry on")
        let resumed = Date().addingTimeInterval(20)
        while megabytes(ubuntu.label) <= before + 20, Date() < resumed { usleep(250_000) }
        XCTAssertGreaterThan(megabytes(ubuntu.label), before + 20, "it did not move on past \(before) MB by itself")
    }

    /// Ferry in the background: a running download keeps moving while the owner is on the Home
    /// Screen, under iOS's progress banner, rather than waiting for Ferry to be opened again.
    func testADownloadKeepsGoingWhileFerryIsInTheBackground() {
        launch()
        let ubuntu = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 6.2 GB'")).firstMatch
        XCTAssertTrue(ubuntu.waitForExistence(timeout: 20))
        let started = Date().addingTimeInterval(30)
        while megabytes(ubuntu.label) < 50, Date() < started { usleep(250_000) }
        let before = megabytes(ubuntu.label)
        leaveFerry()
        sleep(15)
        app.activate()
        XCTAssertTrue(ubuntu.waitForExistence(timeout: 10))
        // Read at once, before the foreground's own seconds add much: 15 s away at the test
        // server's speed is hundreds of MB; a suspended download adds none.
        let after = megabytes(ubuntu.label)
        XCTAssertGreaterThan(after - before, 100, "away for 15 s it moved \(after - before) MB, from \(before) to \(after)")
    }

    /// iOS's progress banner covers the top corners for several seconds after a run starts and
    /// takes the tap; XCUITest cannot see it, so tap until the sheet is up (iPhone 13, 2026-11-19).
    private func openSettings() {
        let button = app.buttons["Settings"].firstMatch
        let done = app.buttons["Done"].firstMatch
        for _ in 0..<8 {
            button.tap()
            if done.waitForExistence(timeout: 2) { return }
        }
        XCTFail("Settings did not open")
    }

    /// Flips one Settings switch and returns to the Queue.
    private func flip(_ name: String) {
        openSettings()
        let toggle = app.switches[name].firstMatch
        // Lower switches sit below the fold, where the form has not built them yet.
        XCTAssertTrue(reveal(toggle), "no \(name) switch")
        // The switch itself, not the row's middle, which only reads the label.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        app.buttons["Done"].firstMatch.tap()
    }

    /// Use cellular data: off on cellular, the queue waits for Wi-Fi and says so; on, it carries on.
    /// iOS fails a continued task that reports no progress for about 30 s and posts a Task Failed
    /// entry the owner cannot clear; Ferry took that expiry for Stop and paused the queue. Now it
    /// ends the task itself first, and the download waits unpaused. Run on a phone: the
    /// simulator runs no continued task.
    func testNothingMovingInTheBackgroundEndsQuietlyWithoutPausing() throws {
        app.launchArguments = ["-ferryReset", "YES", "-ferryAdd", "(\"\(server)/hang/Stuck.zip\")", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Stuck.zip"].waitForExistence(timeout: 20))
        leaveFerry()
        sleep(45)
        app.activate()
        XCTAssertTrue(app.staticTexts["Stuck.zip"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paused'")).firstMatch.exists,
                       "iOS failed the task and Ferry paused the queue")
    }

    /// iOS sometimes ends Ferry's continued task while Ferry is on screen; that is not the
    /// owner's Stop, which needs the Lock Screen or Notification Center, so nothing pauses.
    func testAnExpiryWhileFerryIsInUseDoesNotPauseTheQueue() {
        launch(["-ferryExpireAfter", "4"])
        sleep(8)
        XCTAssertTrue(app.staticTexts["Downloading"].exists, "the expiry stopped the running download")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paused'")).firstMatch.exists,
                       "an expiry while in use paused the queue")
    }

    /// The owner's Stop pauses a download set to start later too: it was lent to iOS's session on
    /// the way out, and without withdrawing it iOS fetched it at its time with the row saying
    /// Paused. The running download keeps Ferry alive in the background for the expiry to land.
    func testStopWithdrawsADownloadLentToStartLater() {
        launch(["-ferryAddLater", "\(server)/small/Later.bin?mb=8", "-ferryLaterAfter", "45", "-ferryExpireAfter", "25"])
        // Before the expiry, which Ferry takes for iOS's own, not a Stop, while it is on screen.
        leaveFerry()
        sleep(55)
        app.activate()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'downloads paused'")).firstMatch.waitForExistence(timeout: 10),
                      "Stop did not pause the queue")
        openShowAll(6)
        // Its start time passed well before this; untouched it reads "Paused · 8 MB".
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Later.bin'")).firstMatch
        XCTAssertTrue(reveal(row))
        shot("stop-withdrew-lent")
        XCTAssertEqual(row.label, "Later.bin, Paused · 8 MB", "iOS fetched the lent download after Stop")
    }

    /// Refused Local Network access is named in Settings with the way to allow it; with access
    /// not refused, Settings says nothing about it.
    func testRefusedLocalNetworkAccessIsNamedInSettings() {
        launch()
        openSettings()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Off, allow in Settings'")).firstMatch
        XCTAssertFalse(row.waitForExistence(timeout: 3), "Settings named a refusal that never happened")
        app.buttons["Done"].firstMatch.tap()
        app.terminate()
        launch(["-ferryPretendLocalNetworkRefused", "YES"])
        openSettings()
        XCTAssertTrue(reveal(row), "a refused Local Network is not named in Settings")
        shot("settings-local-network-off")
    }

    func testCellularOffWaitsForWiFiAndOnCarriesOn() {
        launch(["-ferryPretendCellular", "YES"])
        flip("Use cellular data")
        let waiting = app.staticTexts["Waiting for Wi-Fi"].firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 10), "the download did not wait for Wi-Fi")
        shot("waiting-for-wifi")
        let held = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 6.2 GB'")).firstMatch
        XCTAssertTrue(held.waitForExistence(timeout: 5))
        XCTAssertEqual(moved(held, over: 4), 0, accuracy: 0.05, "bytes kept arriving while it waits for Wi-Fi")
        flip("Use cellular data")
        XCTAssertTrue(waiting.waitForNonExistence(timeout: 10), "the download still waits with cellular allowed")
        let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 6.2 GB'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(moved(row, over: 3), 1, "with cellular allowed it shows a size but receives nothing")
    }

    /// Pause in Low Power Mode: on while the phone is in it, the queue pauses and says why; off, it resumes.
    func testLowPowerModePausesOnlyWhenAsked() {
        launch(["-ferryPretendLowPower", "YES"])
        XCTAssertFalse(app.staticTexts["Waiting for Low Power Mode to end"].exists, "paused without being asked")
        flip("Wait in Low Power Mode")
        let paused = app.staticTexts["Waiting for Low Power Mode to end"].firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 10), "Low Power Mode did not pause the queue")
        shot("paused-low-power")
        let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 6.2 GB'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(moved(row, over: 4), 0, accuracy: 0.05, "bytes kept arriving in Low Power Mode")
        flip("Wait in Low Power Mode")
        XCTAssertTrue(paused.waitForNonExistence(timeout: 10), "the queue stayed paused with the setting off")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(moved(row, over: 3), 1, "with the setting off it shows a size but receives nothing")
    }

    func testSearchWithNothingInFerryShowsNoFilterHeading() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        app.buttons["Search"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Nothing to search yet"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Filters"].exists, "a Filters heading over no filters")
        shot("search-empty")
    }

    func testSearchListsFiltersThenFindsByName() {
        launch()
        tab("Search")
        XCTAssertTrue(app.buttons["Needs attention"].waitForExistence(timeout: 5) || app.staticTexts["Needs attention"].exists)
        shot("search-filters")
        XCTAssertTrue(app.staticTexts["Filters"].exists, "the filters have no plain heading")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("blender")
        XCTAssertTrue(app.staticTexts["Blender-5.2-macos.dmg"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Xcode_27.1.xip"].exists)
        shot("search-results")
        // The bar sits under the keyboard rather than riding above it.
        XCTAssertFalse(app.buttons["Queue"].firstMatch.isHittable, "the tab bar rode above the keyboard")
        closeSearch()
        XCTAssertTrue(app.buttons["Queue"].firstMatch.isHittable)
    }

    /// The owner's report (2026-11-19): Remove from the press-and-hold menu, Undo shows, then
    /// "Something went wrong" once Undo's five seconds end. Every choice, every state.
    func testRemoveFromTheMenuEndsWithoutAnError() {
        launch()
        let cases: [(tab: String, row: String, choice: String)] = [
            ("Queue", "Xcode_27.1.xip", "Remove download"),
            ("Queue", "ubuntu-26.04-desktop-arm64.iso", "Remove download"),
            ("Queue", "linux-6.18.tar.xz", "Remove download"),
            ("Finished", "IMG_4410.HEIC", "Remove and delete file"),
            ("Finished", "Field-Notes-2026.pdf", "Remove from list, keep file"),
        ]
        for item in cases {
            tab(item.tab)
            let row = app.staticTexts[item.row]
            XCTAssertTrue(reveal(row), "\(item.row) not shown")
            row.press(forDuration: 1.0)
            let remove = app.buttons["Remove…"].firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 5), "no Remove in the menu for \(item.row)")
            remove.tap()
            let choice = app.buttons[item.choice]
            XCTAssertTrue(choice.waitForExistence(timeout: 5), "no '\(item.choice)' for \(item.row)")
            choice.tap()
            XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["Undo"].waitForNonExistence(timeout: 10))
            sleep(1)
            XCTAssertFalse(app.alerts.firstMatch.exists, "after removing \(item.row): \(app.alerts.firstMatch.staticTexts.allElementsBoundByIndex.map(\.label))")
            if app.alerts.firstMatch.exists { app.alerts.buttons["OK"].tap() }
        }
    }

    /// The remove sheet has a visible way back: Cancel closes it and the download stays.
    func testCancelOnTheRemoveSheetKeepsTheDownload() {
        launch()
        let row = app.staticTexts["Xcode_27.1.xip"]
        XCTAssertTrue(reveal(row))
        row.press(forDuration: 1.0)
        app.buttons["Remove…"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Remove download"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Remove download"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Undo"].exists, "Cancel removed the download")
        XCTAssertTrue(row.exists)
    }

    /// A finished file already gone from its folder, deleted in Files say, is removed without
    /// complaint: what the owner asked for is already true.
    func testRemovingAFileAlreadyGoneRaisesNoError() {
        // Seeded rows have no file on disk, as on the owner's phone (2026-11-19).
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "5", "-removeChoice", "ask", "-saveFolderAsked", "YES"]
        app.launch()
        tab("Finished")
        fold("Yesterday")
        let row = app.staticTexts["Archive-00000.zip"]
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.press(forDuration: 1.0)
        app.buttons["Remove…"].firstMatch.tap()
        let both = app.buttons["Remove and delete file"]
        XCTAssertTrue(both.waitForExistence(timeout: 5))
        both.tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Undo"].waitForNonExistence(timeout: 10))
        sleep(1)
        XCTAssertFalse(app.alerts.firstMatch.exists, "\(app.alerts.firstMatch.staticTexts.allElementsBoundByIndex.map(\.label))")
        XCTAssertFalse(app.staticTexts["Archive-00000.zip"].exists)
    }

    func testRemoveFinishedFileThenUndo() {
        launch()
        tab("Finished")
        let row = app.staticTexts["IMG_4410.HEIC"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.swipeLeft()
        app.buttons["Remove"].firstMatch.tap()
        let keep = app.buttons["Remove from list, keep file"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        shot("remove-confirmation")
        keep.tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertFalse(app.cells.staticTexts["IMG_4410.HEIC"].exists, "the row stayed after Remove")
        shot("undo")
        undo.tap()
        XCTAssertTrue(app.staticTexts["IMG_4410.HEIC"].waitForExistence(timeout: 5), "Undo did not bring the row back")
    }

    /// Share → Ferry from a browser: press and hold a download link in Safari, Share, Ferry. The
    /// extension checks the link and Download queues it (Harbour frame 53). Ferry leaves its own
    /// extension out of its own share sheet, so Safari it is.
    func testSharingALinkFromSafariChecksItAndQueuesIt() {
        launch()
        let safari = shareFromSafari(link: "Shared-Report.pdf")
        let download = safari.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Add to queue'")).firstMatch
        XCTAssertTrue(download.waitForExistence(timeout: 15), "the shared link was not checked")
        XCTAssertTrue(safari.staticTexts["Shared-Report.pdf"].exists, "the file's name is not shown")
        XCTAssertTrue(download.label.contains("1 MB"), "Download does not say the size")
        shot("share-ready", of: safari)
        download.tap()
        XCTAssertTrue(safari.staticTexts["In Ferry's queue"].waitForExistence(timeout: 5), "Download did not queue the link")
        shot("share-added", of: safari)
        safari.buttons["Done"].firstMatch.tap()

        app.activate()
        XCTAssertTrue(app.buttons["Show all 5"].waitForExistence(timeout: 10), "Ferry did not find the shared link in its queue")
    }

    /// Press and hold the link named `name` on the test server's /page in Safari, Share, Ferry;
    /// returns Safari, showing Ferry's share sheet.
    private func shareFromSafari(link name: String) -> XCUIApplication {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.open(URL(string: "\(server)/page")!)
        let link = safari.links[name]
        XCTAssertTrue(link.waitForExistence(timeout: 20), "Safari did not show the page")
        link.press(forDuration: 1.5)
        // "Share…" on the simulator; the phone's menu names it without the ellipsis.
        safari.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Share'")).firstMatch.tap()
        // A newly installed share target sits under More until the share sheet learns it.
        let ferry = safari.cells["Ferry"].firstMatch
        if !ferry.waitForExistence(timeout: 5) {
            safari.cells["More"].firstMatch.tap()
        }
        let listed = safari.descendants(matching: .any).matching(NSPredicate(format: "label == 'Ferry' AND (elementType == %d OR elementType == %d)", XCUIElement.ElementType.cell.rawValue, XCUIElement.ElementType.button.rawValue)).firstMatch
        XCTAssertTrue(listed.waitForExistence(timeout: 10), "Ferry is not in Safari's share sheet")
        listed.tap()
        return safari
    }

    /// A page shared from Safari queues as a video (PLAN.md Phase 4b): the share sheet cannot
    /// run Ferry's Python, so Ferry finds the video when it starts and names it for the title.
    func testSharingAVideoPageQueuesItsVideo() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        let safari = shareFromSafari(link: "Harbour Talk")
        let add = safari.buttons["Add as a video"]
        XCTAssertTrue(add.waitForExistence(timeout: 15), "a shared page was not offered as a video")
        shot("share-video-page", of: safari)
        add.tap()
        XCTAssertTrue(safari.staticTexts["In Ferry's queue"].waitForExistence(timeout: 5))
        safari.buttons["Done"].firstMatch.tap()

        app.activate()
        // A tap while Safari is still handing over is lost; Ferry must be in front first.
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(app.staticTexts["1 download finished"].waitForExistence(timeout: 120), "the shared page's video did not arrive")
        tab("Finished")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Harbour Talk'")).firstMatch.waitForExistence(timeout: 10),
                      "the shared page's video is not named for its title")
    }

    /// On first launch Ferry asks once where downloads go, and the answer outlives a relaunch.
    func testTheFolderQuestionIsAskedOnceOnFirstLaunch() {
        app.launchArguments = ["-ferryReset", "YES", "-removeChoice", "ask"]
        app.launch()
        let ferrys = app.buttons["Use Ferry's folder"]
        XCTAssertTrue(app.staticTexts["Where should downloads go?"].waitForExistence(timeout: 10), "the first launch did not ask")
        XCTAssertTrue(app.buttons["Choose a folder…"].exists)
        shot("first-run-folder")
        ferrys.tap()
        XCTAssertTrue(ferrys.waitForNonExistence(timeout: 5), "the question stayed after an answer")

        app.terminate()
        app.launchArguments = ["-removeChoice", "ask"]
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Where should downloads go?"].waitForExistence(timeout: 3), "the question came back after a relaunch")
        openSettings()
        XCTAssertTrue(app.staticTexts["Save to"].waitForExistence(timeout: 5), "Settings has no Save to row")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ferry'")).firstMatch.exists, "Save to does not name Ferry's folder")
        shot("settings-save-to")
    }

    /// A link from another app lands in the Add sheet, checked and waiting for Download, and is
    /// not queued until the owner says so.
    func testALinkFromAnotherAppOpensInAdd() {
        launch()
        var parts = URLComponents(string: "ferry://add")!
        parts.queryItems = [URLQueryItem(name: "url", value: "\(server)/small/From-Elsewhere.pdf?mb=1")]
        app.open(parts.url!)
        XCTAssertTrue(app.buttons["Download 1 MB"].waitForExistence(timeout: 10), "a ferry:// link did not open in Add")
        XCTAssertTrue(app.buttons["Show all 4"].exists, "the link was queued before the owner chose")
        app.buttons["Download 1 MB"].tap()
        XCTAssertTrue(app.buttons["Show all 5"].waitForExistence(timeout: 5), "the link was not queued")

        app.open(URL(string: "magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c&dn=Field-Guide")!)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 10),
                      "a magnet link did not open in Add")
    }

    /// A copied link fills Add once; closed without downloading, it does not come back each time
    /// Add opens, and a link Ferry copied itself is never offered as a new download.
    func testACopiedLinkIsOfferedOnce() throws {
        launch()
        let copied = "\(server)/small/Once.pdf?mb=1"
        try XCTSkipUnless(copyOutsideFerry(copied), "only a simulator can be given a copy from outside the app")
        app.buttons["Add"].firstMatch.tap()
        // scripts/uitest.sh allows Ferry to paste: a simulator under test refuses the read
        // ("Operation not authorized") and never shows the Allow Paste prompt.
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, copied, "a fresh copy was not offered")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        app.buttons["Add"].firstMatch.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertNotEqual(field.value as? String, copied, "the same copy was offered twice")
        XCTAssertTrue(app.buttons["Paste"].exists, "Paste is not one tap away")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        // Ferry's own Copy, from the press-and-hold menu.
        let row = app.staticTexts["Xcode_27.1.xip"]
        XCTAssertTrue(reveal(row))
        row.press(forDuration: 1.0)
        app.buttons["Copy link"].firstMatch.tap()
        app.buttons["Add"].firstMatch.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse((field.value as? String ?? "").contains("Xcode"), "Ferry offered back its own copy")
    }

    func testAddChecksTheLinkThenDownloads() {
        launch()
        app.buttons["Add"].firstMatch.tap()
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("\(server)/small/Report-Q3.pdf?mb=1")
        let download = app.buttons["Download 1 MB"]
        XCTAssertTrue(download.waitForExistence(timeout: 10), "the link check never finished")
        XCTAssertEqual(app.textFields["Name"].value as? String, "Report-Q3.pdf", "the file's name is not shown")
        shot("add-ready")
        download.tap()
        // Downloads run one at a time in order, so the new link waits at the end of Up next.
        XCTAssertTrue(app.buttons["Show all 5"].waitForExistence(timeout: 5), "the link was not queued")
        openShowAll(5)
        XCTAssertTrue(app.staticTexts["Report-Q3.pdf"].waitForExistence(timeout: 5))
    }

    /// Opens Add and types a link, then waits for the check to finish.
    private func addSheet(_ link: String) {
        typeLink(link)
        XCTAssertTrue(app.textFields["Name"].waitForExistence(timeout: 10), "the link check never finished")
    }

    private func typeLink(_ link: String) {
        app.buttons["Add"].firstMatch.tap()
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // Typing while the keyboard still comes up can be lost: the field stayed empty and a
        // later step failed far from the cause (simulator, 2026-11-30). Checked, and typed again.
        for _ in 0..<3 {
            field.tap()
            let typed = field.value as? String ?? ""
            if !typed.isEmpty, typed != field.placeholderValue {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count))
            }
            field.typeText(link)
            if (field.value as? String)?.hasPrefix(String(link.prefix(12))) == true { return }
        }
        XCTFail("the link did not reach the field")
    }

    /// Scrolls the Add sheet until `row` clears the key floating over its end. XCUITest calls a row
    /// under the key hittable, and the tap then pressed Download; its own swipe starts on the
    /// keyboard on the iPhone Duo and scrolls nothing.
    private func liftAboveKey(_ row: XCUIElement) {
        let key = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Download' OR label BEGINSWITH 'Add to queue'")).firstMatch
        for _ in 0..<4 {
            guard !row.exists || row.frame.maxY > key.frame.minY else { return }
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: key.frame.midX, dy: key.frame.minY - 20))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -200)))
        }
        XCTAssertLessThanOrEqual(row.frame.maxY, key.frame.minY, "the row stays under the sheet's key")
    }

    /// Picks from a menu in the Add sheet, where the sheet's key can cover the row.
    private func choose(_ item: String, from menu: XCUIElement, until: XCUIElement) {
        liftAboveKey(menu)
        pick(item, from: menu, until: until)
    }

    /// Picks from a menu; a tap made while the menu is still opening is lost, so try again until
    /// `until` shows the choice took. `until` must not match the open menu's own item.
    private func pick(_ item: String, from menu: XCUIElement, until: XCUIElement) {
        // By its start: "Tonight, after 1:00 AM" follows the phone's clock setting.
        let choice = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        for _ in 0..<4 {
            // Opened only when shut: a tap on an open menu chooses whatever lies under it.
            if !choice.exists { menu.tap() }
            if choice.waitForExistence(timeout: 3) { choice.tap() }
            if until.waitForExistence(timeout: 2) { return }
        }
        XCTFail("\(item) was never chosen")
    }

    /// A link added while one downloads starts in a free slot at once, not when the other ends.
    func testALinkAddedBesideARunningOneStartsAtOnce() {
        app.launchArguments = ["-ferryReset", "YES", "-ferryAdd", "(\"\(server)/big/ubuntu-26.04-desktop-arm64.iso?mb=6200\")",
                               "-saveFolderAsked", "YES", "-downloadsAtOnce", "3"]
        app.launch()
        let ubuntu = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 6.2 GB'")).firstMatch
        XCTAssertTrue(ubuntu.waitForExistence(timeout: 20))
        addSheet("\(server)/big/Xcode_27.1.xip?mb=3100")
        app.buttons["Download 3.1 GB"].tap()
        let xcode = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 3.1 GB'")).firstMatch
        XCTAssertTrue(xcode.waitForExistence(timeout: 15) && reveal(xcode), "the added link did not start beside the running one")
        XCTAssertGreaterThan(moved(xcode, over: 3), 1, "the added link shows a size but receives nothing")
    }

    /// Start, Tonight after 01:00: the key says Add to queue, the row says when, and it waits
    /// while the queue runs the next one.
    func testStartTonightWaitsAndTheQueueMovesOnWithoutIt() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        addSheet("\(server)/big/Xcode_27.1.xip?mb=3100")
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Start'")).firstMatch
        XCTAssertTrue(reveal(start))
        let key = app.buttons["Add to queue 3.1 GB"]
        choose("Tonight", from: start, until: key)
        XCTAssertTrue(key.exists, "the key does not say Add to queue")
        XCTAssertTrue(start.label.contains("Tonight"), "Start reads \(start.label), not Tonight")
        shot("add-start-tonight")
        key.tap()
        let row = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Starts after'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the row does not say when it starts")
        // The queue moves on past it: one added now starts, the scheduled one does not.
        addSheet("\(server)/big/Blender-5.2-macos.dmg?mb=420")
        app.buttons["Download 420 MB"].tap()
        let blender = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 420 MB'")).firstMatch
        XCTAssertTrue(blender.waitForExistence(timeout: 15), "the queue waited behind the scheduled one")
        XCTAssertTrue(row.exists, "the scheduled one no longer waits for its time")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 3.1 GB'")).firstMatch.exists, "it started before its time")
        shot("queue-start-tonight")
        // Start now, from its detail: it takes the slot at once and forgets its time.
        app.staticTexts["Xcode_27.1.xip"].tap()
        let now = app.buttons["Start now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 5), "a scheduled download offers no Start now")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'starts after'")).firstMatch.exists, "the detail does not say when it starts")
        shot("detail-start-tonight")
        now.tap()
        XCTAssertTrue(app.buttons["Pause"].firstMatch.waitForExistence(timeout: 10), "Start now did not start it")
        let detail = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 3.1 GB at'")).firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 15), "it shows no bytes arriving after Start now")
    }

    /// Frame 49: a file that does not fit is offered When there is room; it waits instead of
    /// failing, and starts by itself once there is room.
    func testAFileThatDoesNotFitWaitsForRoomThenStartsByItself() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1", "-ferryFreeSpace", "100000000"]
        app.launch()
        addSheet("\(server)/big/Blender-5.2-macos.dmg?mb=420")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Not enough space'")).firstMatch.exists, "no space warning")
        // The one valid start is fixed text, not a menu that offers starts that would fail.
        // Read as one fixed row, its title and value together.
        XCTAssertTrue(app.staticTexts["Start, When there is room"].exists, "Start was not set to wait for room")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'When there is room'")).firstMatch.exists, "Start still offers a choice")
        shot("add-not-enough-space")
        app.buttons["Add to queue 420 MB"].tap()
        let waiting = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Waiting for room'")).firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 15), "the row does not say it waits for room")
        XCTAssertFalse(app.staticTexts["Needs attention"].exists, "it failed instead of waiting")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '1 waiting for room'")).firstMatch.exists,
                      "the summary does not say what the queue waits for")
        shot("queue-waiting-for-room")
        // Start now on a wait for room failed it at once for want of space; it is offered only
        // for a time.
        app.staticTexts["Blender-5.2-macos.dmg"].press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Copy link"].waitForExistence(timeout: 5), "no press-and-hold menu")
        XCTAssertFalse(app.buttons["Start now"].exists, "Start now offered on a wait for room")
        app.buttons["Copy link"].tap()
        // Room made: opened again with the disk's real free space, it starts by itself.
        app.terminate()
        app.launchArguments = ["-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        let moving = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 420 MB'")).firstMatch
        XCTAssertTrue(moving.waitForExistence(timeout: 20), "with room it did not start")
        XCTAssertGreaterThan(moved(moving, over: 3), 1)
    }

    /// A magnet link from the Add sheet downloads from a seeder on the Mac (scripts/uitest.sh)
    /// and lands in Finished: the sheet checks the link and names it, the row counts peers.
    /// With sharing on, a finished torrent says it is shared in Finished, and Stop sharing in
    /// its detail ends it.
    func testAFinishedTorrentIsSharedUntilStopped() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-seedGoal", "always"]
        app.launch()
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Download"].firstMatch.tap()
        tab("Finished")
        let sharing = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sharing'")).firstMatch
        XCTAssertTrue(sharing.waitForExistence(timeout: 90), "the finished torrent does not say it is shared")
        shot("finished-sharing")
        app.staticTexts["Seeded-Sample.bin"].tap()
        let stop = app.buttons["Stop sharing"]
        XCTAssertTrue(reveal(stop), "the detail offers no Stop sharing")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'until you stop it'")).firstMatch.exists,
                      "the detail does not say until when it is shared")
        shot("detail-sharing")
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 5), "Stop sharing did not stop it")
    }

    /// Sharing chosen for one torrent in Add, with Settings' sharing off: that torrent is shared.
    func testSharingChosenInAddSharesThatTorrent() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5))
        let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Share after downloading'")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Add offers no sharing choice for a torrent")
        let chosen = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Share after downloading' AND label CONTAINS 'Until you stop it'")).firstMatch
        choose("Until you stop it", from: menu, until: chosen)
        XCTAssertTrue(chosen.exists, "the choice did not take")
        shot("add-torrent-share-choice")
        app.buttons["Download"].firstMatch.tap()
        tab("Finished")
        let sharing = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sharing'")).firstMatch
        XCTAssertTrue(sharing.waitForExistence(timeout: 90), "the torrent shared from Add is not shared")
    }

    /// A torrent can be set to start later only with Keep going on, since a suspended Ferry starts
    /// nothing; without it, Add says what to turn on.
    func testATorrentStartsLaterOnlyWithKeepGoingOn() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5))
        let hint = app.staticTexts["To start a torrent later, turn on Keep going when iOS would stop in Settings."]
        XCTAssertTrue(reveal(hint), "Add does not say how to start a torrent later")
        app.buttons["Cancel"].firstMatch.tap()

        flip("Keep going when iOS would stop")
        typeLink(magnet)
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Start'")).firstMatch
        XCTAssertTrue(reveal(start), "Add offers no Start for a torrent with Keep going on")
        let key = app.buttons["Add to queue"].firstMatch
        choose("Tonight", from: start, until: key)
        shot("add-torrent-start-tonight")
        key.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Starts after'")).firstMatch.waitForExistence(timeout: 10),
                      "the torrent's row does not say when it starts")
    }

    /// A magnet's file list is fetched from peers while Add is open, so its files are chosen
    /// before it starts, as a .torrent's are.
    func testAMagnetsFilesAreChosenInAddOnceItsListArrives() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_PACK_MAGNET"], "uitest.sh started no pack seeder")
        // An empty queue: launch()'s web downloads take the slots first and the torrent would wait.
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink(magnet)
        let files = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Files' AND label CONTAINS '3 of 3'")).firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 30), "the magnet's file list never arrived in Add")
        shot("add-magnet-files-arrived")
        files.tap()
        let part = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Part-2.bin'")).firstMatch
        XCTAssertTrue(part.waitForExistence(timeout: 5))
        part.tap()
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Files' AND label CONTAINS '2 of 3'")).firstMatch.waitForExistence(timeout: 5),
                      "Add did not keep the choice")
        app.buttons["Download"].firstMatch.tap()
        tab("Finished")
        XCTAssertTrue(app.staticTexts["Seeded-Pack"].waitForExistence(timeout: 60), "the torrent did not finish")
    }

    /// iOS's question after the first download starts, answered Allow on the springboard.
    private func allowNotifications() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow"]
        // Asked once per install: a simulator that answered before shows nothing.
        if allow.waitForExistence(timeout: 4) { allow.tap() }
    }

    /// A notification naming `name` in Notification Center, pulled down from the top. A finished
    /// download posts passively (PLAN.md Phase 5), which iOS delivers there without a banner.
    private func notification(naming name: String) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.005))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.7)))
        let found = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            .waitForExistence(timeout: 10)
        XCUIDevice.shared.press(.home)
        return found
    }

    /// A torrent that finishes with Ferry away posts a notification naming it. Keep going holds
    /// Ferry running here: the simulator gives a web download no continued task, so its row could
    /// not be written in the background. The switches' rules are NotificationRuleTests'.
    func testATorrentThatFinishesWithFerryAwayNotifies() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        // 25.2 MB at 1 MB/s: it finishes about 25 s after it starts, with Ferry away.
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-speedLimit", "1000000"]
        app.launch()
        flip("Keep going when iOS would stop")
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Download"].firstMatch.tap()
        allowNotifications()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 25.2 MB'")).firstMatch.waitForExistence(timeout: 30),
                      "the torrent never started")
        leaveFerry()
        // Away well past the 25 s it takes, so it finishes with Ferry off screen.
        sleep(50)
        XCTAssertTrue(notification(naming: "Seeded-Sample.bin"), "no notification said the torrent finished")
        app.activate()
    }

    /// Notifications refused in iOS: Settings greys both switches and says where to allow them.
    func testRefusedNotificationsAreNamedInSettings() {
        launch(["-ferryPretendNotificationsDenied", "YES"])
        openSettings()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Notifications' AND label CONTAINS 'Off, allow in Settings'")).firstMatch
        XCTAssertTrue(reveal(row), "refused notifications are not named in Settings")
        XCTAssertFalse(app.switches["When a download finishes"].firstMatch.isEnabled, "the switch works with notifications refused")
        shot("settings-notifications-off")
    }

    /// On cellular with Use cellular data off, a torrent waits for Wi-Fi as a web download does.
    func testATorrentWaitsForWiFiWithCellularOff() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-ferryPretendCellular", "YES"]
        app.launch()
        // Turned off in Settings: a launch argument reaches the setting as text, not a switch.
        flip("Use cellular data")
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Download"].firstMatch.tap()
        let waiting = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Waiting for Wi-Fi'")).firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 10), "the torrent did not wait for Wi-Fi")
        sleep(5)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS ' peer'")).firstMatch.exists,
                       "the torrent reached peers over cellular")
        shot("queue-torrent-waiting-wifi")
    }

    /// Keep going when iOS would stop: a torrent carries on while Ferry is in the background,
    /// where iOS would otherwise suspend Ferry and close its peers' sockets (decision 0002). The
    /// speed limit keeps the 24 MiB torrent running through the 30 s away. The simulator never
    /// suspends Ferry, but the store is suspended in the background without the keep-alive and
    /// refuses the torrent's writes, so the row stands still: 0.5 MB in 30 s with the switch off
    /// (2026-11-30). On a phone iOS suspends the process as well.
    func testATorrentKeepsGoingInTheBackgroundWithKeepGoingOn() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-speedLimit", "512000"]
        app.launch()
        flip("Keep going when iOS would stop")
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Download"].firstMatch.tap()
        let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 25.2 MB'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the torrent never started")
        let before = megabytes(row.label)
        leaveFerry()
        sleep(30)
        app.activate()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let after = megabytes(row.label)
        shot("queue-torrent-kept-going")
        // 30 s at 0.5 MB/s is 15 MB; suspended, it moves only in the seconds before iOS stops it.
        XCTAssertGreaterThan(after - before, 9, "the torrent did not keep going in the background (\(before) MB to \(after) MB)")
    }

    /// About credits every open-source part Ferry ships, and each opens its licence's full text.
    func testEveryOpenSourcePartOpensItsLicence() {
        launch()
        openSettings()
        let about = app.buttons["About Ferry"]
        XCTAssertTrue(reveal(about), "Settings has no About")
        about.tap()
        app.buttons["Open-source licences"].firstMatch.tap()
        for name in ["GRDB.swift", "libtorrent", "Boost", "OpenSSL", "CPython", "yt-dlp 2026", "yt-dlp-ejs", "certifi",
                     "libffi", "bzip2", "XZ Utils", "mpdecimal", "Zstandard"] {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            XCTAssertTrue(reveal(row), "\(name) is not credited")
            row.tap()
            XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@", name)).firstMatch.waitForExistence(timeout: 5),
                          "\(name)'s licence did not open")
            XCTAssertFalse(app.staticTexts["The licence text is missing from this build."].exists, "\(name)'s licence text is missing")
            // By its identifier: the iPhone Duo draws it beside the navigation bar, not in it.
            app.buttons["BackButton"].firstMatch.tap()
        }
        shot("about-licences")
    }

    /// A page with a video shows what yt-dlp found there, read in Ferry's own Python
    /// (PLAN.md Phase 4b): its title and a Format to pick; Download fetches it into Finished.
    /// TEST_RUNNER_FERRY_VIDEO_PAGE=<page> TEST_RUNNER_FERRY_VIDEO_TITLE=<start of its title>
    /// runs it against a real site instead of the local page.
    func testAVideoPageShowsItsFormatsAndDownloadsIntoFinished() {
        let environment = ProcessInfo.processInfo.environment
        let page = environment["FERRY_VIDEO_PAGE"] ?? "\(server)/video-page"
        let title = environment["FERRY_VIDEO_TITLE"] ?? "Harbour Talk"
        // An empty list, so nothing else holds the slot.
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink(page)
        // The first read starts CPython and imports yt-dlp, seconds on a simulator.
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Video page'")).firstMatch.waitForExistence(timeout: 90),
                      "the page's video was not found")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Format'")).firstMatch.exists, "no Format to pick")
        shot("add-video-page")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Download'")).firstMatch.tap()
        tab("Finished")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch.waitForExistence(timeout: 300),
                      "the video did not arrive")
        shot("finished-video")
    }

    /// A page with no video still says it is a page, with the way to the browser.
    func testAPageWithoutAVideoSaysItIsNotAFile() {
        launch()
        typeLink("\(server)/page")
        XCTAssertTrue(app.staticTexts["This link opens a web page, not a file."].waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["Open in browser"].exists)
    }

    /// A magnet link from another app and a .torrent opened from Files both arrive in Add, as
    /// iOS hands them to Ferry: the magnet with its name, the file with its size and file count.
    func testAMagnetAndATorrentFileOpenedFromOutsideArriveInAdd() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        let file = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_SEED_PACK_TORRENT"], "uitest.sh made no .torrent")
        launch()
        app.open(try XCTUnwrap(URL(string: magnet)))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 10),
                      "a magnet link from outside did not open Add")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Seeded-Sample.bin'")).firstMatch.exists)
        shot("add-magnet-from-outside")
        app.buttons["Cancel"].firstMatch.tap()
        app.open(URL(fileURLWithPath: file))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Seeded-Pack'")).firstMatch.waitForExistence(timeout: 10),
                      "a .torrent opened from Files did not open Add")
        shot("add-torrent-file-from-outside")
    }

    /// With Keep going off, a torrent steps back into the queue when Ferry leaves the screen and
    /// carries on from what it had on return.
    func testATorrentCarriesOnAfterFerryWasAway() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-speedLimit", "512000"]
        app.launch()
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Download"].firstMatch.tap()
        let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'of 25.2 MB'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the torrent never started")
        leaveFerry()
        sleep(15)
        app.activate()
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the torrent's row was gone on return")
        XCTAssertGreaterThan(moved(row, over: 6), 1, "the torrent did not carry on after Ferry was away")
        shot("queue-torrent-after-away")
    }

    func testAMagnetLinkDownloadsFromPeersAndFinishes() throws {
        let magnet = try XCTUnwrap(ProcessInfo.processInfo.environment["FERRY_MAGNET"], "uitest.sh started no seeder")
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink(magnet)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Magnet link'")).firstMatch.waitForExistence(timeout: 5),
                      "the sheet did not take the magnet link")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Seeded-Sample.bin'")).firstMatch.exists,
                      "the sheet does not show the magnet's name")
        shot("add-magnet")
        app.buttons["Download"].firstMatch.tap()
        let peers = app.staticTexts.matching(NSPredicate(format: "label CONTAINS ' peer'")).firstMatch
        XCTAssertTrue(peers.waitForExistence(timeout: 30), "the row never counted a peer")
        shot("queue-magnet-running")
        tab("Finished")
        XCTAssertTrue(app.staticTexts["Seeded-Sample.bin"].waitForExistence(timeout: 60), "the torrent did not finish")
    }

    /// A web link to a .torrent, known by its type rather than its name, opens in the sheet as
    /// the torrent it holds, and its row knows the size before any peer answers, which only the
    /// file can give.
    /// A torrent of several files opens the chooser from Add; a skipped file is left out of what
    /// the queue counts.
    func testATorrentsFilesAreChosenBeforeItDownloads() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink("\(server)/pack/Seeded-Pack")
        let files = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Files'")).firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 10), "a torrent of several files offered no choice")
        XCTAssertTrue(files.label.contains("3 of 3"), "not every file was chosen to begin with: \(files.label)")
        files.tap()
        let part = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Part-2.bin'")).firstMatch
        XCTAssertTrue(part.waitForExistence(timeout: 5), "the chooser did not list the files")
        part.tap()
        XCTAssertEqual(part.value as? String, "not chosen")
        shot("add-torrent-files")
        app.buttons["Done"].tap()
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        XCTAssertTrue(files.label.contains("2 of 3"), "the choice did not come back to Add: \(files.label)")
        app.buttons["Download"].firstMatch.tap()
        // 2 of 3 files of 2 MiB each: 4 MiB, which Ferry writes as 4.19 MB; all 3 would be 6.29 MB.
        let row = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Finding peers · 4.19 MB'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the queue counted a skipped file")
    }

    /// With Extra trackers on, a torrent's detail counts its trackers and the list names one that
    /// never answers as not answering.
    func testATrackerThatNeverAnswersShowsAsNotAnswering() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-extraTrackers", "YES",
                               "-ferryTrackerSource", "\(server)/trackers.txt"]
        app.launch()
        typeLink("\(server)/pack/Seeded-Pack")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Files'")).firstMatch.waitForExistence(timeout: 10))
        app.buttons["Download"].firstMatch.tap()
        let row = app.staticTexts["Seeded-Pack"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let trackers = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Trackers'")).firstMatch
        XCTAssertTrue(reveal(trackers), "the detail does not count the torrent's trackers")
        trackers.tap()
        let dead = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Not answering'")).firstMatch
        XCTAssertTrue(dead.waitForExistence(timeout: 30), "the dead tracker is not named as not answering")
        shot("trackers")
    }

    func testALinkToATorrentFileOpensAsTheTorrent() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink("\(server)/torrent/Seeded-Sample")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Torrent file'")).firstMatch.waitForExistence(timeout: 10),
                      "the sheet did not open the .torrent")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Seeded-Sample.bin'")).firstMatch.exists)
        shot("add-torrent-file")
        app.buttons["Download"].firstMatch.tap()
        // Whatever the peers: the size is the .torrent's, known before any byte.
        let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS ' · 25.2 MB'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the row does not know the torrent's size")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'File list from'")).firstMatch.exists,
                       "the row waits for a file list the .torrent brought")
        shot("queue-torrent-file")
        // The same torrent again is named as already in the queue.
        typeLink("\(server)/torrent/Seeded-Sample")
        XCTAssertTrue(app.staticTexts["This link is already in your queue"].waitForExistence(timeout: 10))
    }

    /// A bad magnet is refused in words before it reaches the queue.
    func testABadMagnetLinkIsRefusedInWords() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES"]
        app.launch()
        typeLink("magnet:?xt=urn:btih:nothex&dn=Broken.iso")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'This magnet link is not valid'")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Download"].firstMatch.isEnabled, "a bad magnet can be added")
    }

    /// Retry all leaves a checksum mismatch out: retrying re-checks the same bytes, and its way
    /// out is Download again or Keep anyway.
    func testRetryAllLeavesAChecksumMismatchAlone() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1",
                               "-ferryAdd", "(\"\(server)/missing/One.zip\", \"\(server)/missing/Two.zip\", \"\(server)/missing/Three.zip\")",
                               "-ferryAddMismatch", "\(server)/small/Disk-Image.dmg?mb=3"]
        app.launch()
        // Retry all is the folded section's key, shown past three rows.
        XCTAssertTrue(app.buttons["Show all 4"].waitForExistence(timeout: 20), "the four did not all need attention")
        openShowAll(4)
        XCTAssertTrue(app.staticTexts["Does not match its checksum"].waitForExistence(timeout: 5))
        let retryAll = app.buttons["Retry all 3"]
        XCTAssertTrue(retryAll.waitForExistence(timeout: 5), "Retry all does not leave the mismatch out")
        XCTAssertFalse(app.buttons["Retry all 4"].exists)
        shot("retry-all-leaves-mismatch")
    }

    func testAddSavesUnderTheNameTheOwnerTypes() {
        launch()
        app.buttons["Add"].firstMatch.tap()
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("\(server)/small/Report-Q3.pdf?mb=1")
        XCTAssertTrue(app.buttons["Download 1 MB"].waitForExistence(timeout: 10), "the link check never finished")
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "Report-Q3.pdf", "Save as did not start with the server's name")
        name.tap()
        name.press(forDuration: 1.0)
        if app.menuItems["Select All"].waitForExistence(timeout: 2) { app.menuItems["Select All"].tap() }
        name.typeText("Quarter-3.pdf")
        app.buttons["Download 1 MB"].tap()
        XCTAssertTrue(app.buttons["Show all 5"].waitForExistence(timeout: 5), "the link was not queued")
        openShowAll(5)
        XCTAssertTrue(app.staticTexts["Quarter-3.pdf"].waitForExistence(timeout: 5), "the chosen name was not kept")
    }

    func testPastingSeveralLinksAddsEachOne() {
        launch()
        app.buttons["Add"].firstMatch.tap()
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("\(server)/small/One.zip?mb=1 \(server)/small/Two.zip?mb=1")
        XCTAssertTrue(app.staticTexts["2 links"].waitForExistence(timeout: 5), "two links were not recognised")
        shot("add-several")
        app.buttons["Download 2"].tap()
        XCTAssertTrue(app.buttons["Show all 6"].waitForExistence(timeout: 5), "both links were not queued")
        openShowAll(6)
        XCTAssertTrue(app.staticTexts["One.zip"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Two.zip"].exists)
    }

    func testAddRefusesAWebPage404() {
        launch()
        app.buttons["Add"].firstMatch.tap()
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("\(server)/missing/gone.zip")
        XCTAssertTrue(app.staticTexts["This file is no longer on the server"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Download"].isEnabled)
        shot("add-refused")
    }

    func testAboutShowsTheBuiltVersion() {
        launch()
        openSettings()
        // Below the fold on a short screen (the iPhone Duo's outer one is 678 points).
        XCTAssertTrue(reveal(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'When you remove a download'")).firstMatch))
        shot("settings")
        // The list builds rows as they scroll in; About is the last.
        XCTAssertTrue(reveal(app.buttons["About Ferry"]))
        app.buttons["About Ferry"].tap()
        XCTAssertTrue(app.staticTexts["Version 0.1 (1)"].waitForExistence(timeout: 5))
        shot("about")
    }

    func testLargestTextKeepsEveryNameReadable() {
        launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        shot("queue-largest-text")
        app.staticTexts["ubuntu-26.04-desktop-arm64.iso"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        shot("detail-largest-text")
    }

    func testAChecksumMismatchOffersDownloadAgainAndKeepAnywayBehindAConfirmation() {
        app.launchArguments = ["-ferryReset", "YES", "-ferryAddMismatch", "\(server)/small/Disk-Image.dmg?mb=3", "-removeChoice", "ask", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        let row = app.staticTexts["Disk-Image.dmg"]
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Does not match its checksum"].waitForExistence(timeout: 10))
        tab("Finished")
        XCTAssertFalse(app.staticTexts["Disk-Image.dmg"].waitForExistence(timeout: 2), "an unverified file reached Finished")
        tab("Queue")
        row.tap()
        XCTAssertTrue(app.staticTexts["This file does not match its checksum"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Download again"].exists)
        XCTAssertFalse(app.buttons["Retry"].exists)
        shot("detail-mismatch")
        app.buttons["More"].tap()
        app.buttons["Keep anyway…"].tap()
        let keep = app.buttons["Keep anyway"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        shot("keep-anyway-confirmation")
        keep.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'does not match its checksum'")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Open"].exists)
        shot("detail-kept-unverified")
    }

    func testAServerThatIsDownWaitsInUpNextInsteadOfFailing() {
        // Nothing listens on this port, so every connection is refused, as with a server that is down.
        let down = "http://127.0.0.1:8799"
        app.launchArguments = ["-ferryReset", "YES", "-ferryAdd", "(\"\(down)/a/Backup-1.zip\",\"\(down)/a/Backup-2.zip\")", "-removeChoice", "ask", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Backup-1.zip"].waitForExistence(timeout: 20))
        let waiting = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Server not answering'")).firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 15), "a refused connection did not wait for a retry")
        XCTAssertTrue(app.staticTexts["Up next"].exists)
        XCTAssertFalse(app.staticTexts["Needs attention"].exists, "a server that is down was treated as a permanent failure")
        shot("queue-server-down")
    }

    func testAFileTooBigForTheDiskStopsAndSaysHowMuchRoomItNeeds() {
        // The disk reports 1 MB free, so the 420 MB file stops before any of it is fetched.
        app.launchArguments = ["-ferryReset", "YES", "-ferryFreeSpace", "1000000", "-ferryAdd", "(\"\(server)/big/Blender-5.2-macos.dmg?mb=420\")", "-removeChoice", "ask", "-saveFolderAsked", "YES", "-downloadsAtOnce", "1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Needs attention"].waitForExistence(timeout: 20), "a file too big for the disk did not stop")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Needs ' AND label ENDSWITH ' more space'")).firstMatch.exists)
        shot("queue-not-enough-space")
        app.staticTexts["Blender-5.2-macos.dmg"].tap()
        XCTAssertTrue(app.staticTexts["Not enough space"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Free up ' AND label CONTAINS 'Nothing was downloaded'")).firstMatch.exists)
        XCTAssertTrue(app.buttons["Retry"].exists)
        shot("detail-not-enough-space")
    }

    func testTheMonthHeaderJumpsToAnOlderMonth() {
        // 400 downloads, one every 5 hours, reach back about 83 days, across three or four months.
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "400", "-removeChoice", "ask", "-saveFolderAsked", "YES"]
        app.launch()
        tab("Finished")
        // Today in full, older days folded (Harbour frame 06).
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Yesterday'")).firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Archive-00000.zip"].exists, "older days are not folded")
        shot("finished-folds")
        fold("Older")
        XCTAssertTrue(app.staticTexts["Archive-00033.zip"].waitForExistence(timeout: 20))
        let header = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Month, '")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 5), "no month header over a list spanning months")
        shot("finished-months")
        header.tap()
        // Menu items read "August 2026 · 23"; rows also contain " · ", so match the whole form.
        let items = app.buttons.matching(NSPredicate(format: "label MATCHES %@", "^[A-Z][a-z]+ [0-9]{4} · [0-9]+$"))
        XCTAssertTrue(items.firstMatch.waitForExistence(timeout: 5))
        let oldest = items.allElementsBoundByIndex.last
        XCTAssertNotNil(oldest)
        let oldestMonth = oldest?.label.components(separatedBy: " · ").first ?? ""
        shot("finished-month-menu")
        oldest?.tap()
        // A day header of the oldest month, not a fixed file: which files that month holds moves
        // with today's date (on 30 November it began at Archive-00288).
        let day = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "^[0-9]{1,2} \(oldestMonth)$")).firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 10), "the jump did not reach the oldest month")
        XCTAssertFalse(app.staticTexts["Archive-00033.zip"].isHittable)
        // The bar names the month jumped to; rows scrolled under the bar once made it name the newer one.
        let moved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Month, ' AND label CONTAINS %@", oldestMonth)).firstMatch
        shot("finished-after-jump")
        XCTAssertTrue(moved.waitForExistence(timeout: 5), "the header does not name \(oldestMonth) after jumping to it")
    }

    /// Offline, one link could not be added though several could, and the queue waits for a
    /// connection either way.
    func testOneLinkCanBeAddedWhileOffline() {
        app.launchArguments = ["-ferryReset", "YES", "-saveFolderAsked", "YES", "-ferryPretendOffline", "YES"]
        app.launch()
        app.buttons["Add"].firstMatch.tap()
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("\(server)/small/Offline-Notes.pdf?mb=1")
        let add = app.buttons["Add to queue"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), "no way to queue the link offline")
        XCTAssertTrue(add.isEnabled)
        add.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Waiting for a connection'")).firstMatch.waitForExistence(timeout: 10),
                      "the queued link does not say it waits for a connection")
    }

    /// Only loaded Finished pages were checked, so a link already in Up next was queued twice.
    func testALinkAlreadyInTheQueueIsNamedInAdd() {
        launch()
        addSheet("\(server)/big/Xcode_27.1.xip?mb=3100")
        XCTAssertTrue(app.staticTexts["This link is already in your queue"].waitForExistence(timeout: 5))
    }

    /// Removed from search results, a row stayed there for its five seconds, openable and resumable.
    func testARemovalLeavesSearchResultsAtOnce() {
        launch()
        tab("Search")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("blender")
        let row = app.staticTexts["Blender-5.2-macos.dmg"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.0)
        let remove = app.buttons["Remove…"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        app.buttons["Remove download"].tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(row.waitForNonExistence(timeout: 3), "the removed download stayed in the results")
    }

    /// The whole queue in one tap, and back: Select took three for what is most often all of it.
    func testPauseAllThenResumeAll() {
        launch()
        let pauseAll = app.buttons["Pause all"]
        XCTAssertTrue(pauseAll.waitForExistence(timeout: 5))
        pauseAll.tap()
        XCTAssertTrue(app.staticTexts["Downloading"].waitForNonExistence(timeout: 10), "Pause all left a download running")
        let resumeAll = app.buttons["Resume all"]
        XCTAssertTrue(resumeAll.waitForExistence(timeout: 5), "nothing offers the way back")
        XCTAssertTrue(app.staticTexts["5 downloads paused"].exists, "the queue line does not say what is paused")
        XCTAssertTrue(app.staticTexts["Needs attention"].exists, "Pause all touched a failed download")
        shot("queue-all-paused")
        resumeAll.tap()
        XCTAssertTrue(app.staticTexts["Downloading"].waitForExistence(timeout: 10), "Resume all did not start the queue")
        XCTAssertTrue(app.buttons["Pause all"].waitForExistence(timeout: 5))
    }

    func testQueueSelectPausesResumesAndRemovesSeveral() {
        launch()
        // Select joins the toolbar once the queue has rows; on the phone a tap made while it
        // slides in is lost, so tap until picking starts.
        for _ in 0..<3 where !app.buttons["Select all"].exists {
            app.buttons["Select"].tap()
            _ = app.buttons["Select all"].waitForExistence(timeout: 2)
        }
        XCTAssertTrue(app.buttons["Select all"].exists, "Select did not start picking")
        XCTAssertTrue(app.buttons["Queue"].firstMatch.waitForNonExistence(timeout: 3), "the tab bar stayed under the selection bar")
        let pause = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Pause '")).firstMatch
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Resume '")).firstMatch
        let remove = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        XCTAssertFalse(pause.isEnabled, "Pause works with nothing picked")
        XCTAssertFalse(remove.isEnabled, "Remove works with nothing picked")
        app.buttons["Select all"].tap()
        XCTAssertTrue(app.buttons["Deselect all"].waitForExistence(timeout: 5))
        // Up next has four, which outside Select shortens to two and Show all.
        XCTAssertTrue(reveal(app.staticTexts["SF-Symbols-8.dmg"]), "a picked row was hidden behind Show all")
        shot("queue-select")
        pause.tap()
        let downloading = app.staticTexts["Downloading"]
        let stopped = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: downloading)
        wait(for: [stopped], timeout: 10)
        XCTAssertTrue(resume.isEnabled, "nothing to resume after pausing every download")
        XCTAssertFalse(pause.isEnabled, "Pause still offered with everything paused")
        resume.tap()
        XCTAssertTrue(downloading.waitForExistence(timeout: 10), "Resume did not start the queue again")
        remove.tap()
        let confirm = app.buttons["Remove downloads"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Queue"].firstMatch.exists, "the tab bar did not come back after Remove")
        app.buttons["Undo"].tap()
        XCTAssertTrue(reveal(app.staticTexts["ubuntu-26.04-desktop-arm64.iso"]), "Undo did not bring the downloads back")
        XCTAssertTrue(downloading.waitForExistence(timeout: 10), "Undo did not start the running download again")
    }

    /// The queue line's key pauses every download and resumes them, in words and in one place:
    /// it named itself only with an icon, and without the ferry line it moved in beside the text.
    func testTheQueueKeyPausesAllAndResumesAllFromOnePlace() {
        launch()
        let pauseAll = app.buttons["queue Pause all"], resumeAll = app.buttons["queue Resume all"]
        XCTAssertTrue(pauseAll.waitForExistence(timeout: 10), "no Pause all while downloads run")
        XCTAssertEqual(pauseAll.label, "Pause all")
        XCTAssertTrue(app.staticTexts["Pause all"].exists, "Pause all is not written on the key")
        let place = pauseAll.frame.maxX
        pauseAll.tap()
        XCTAssertTrue(resumeAll.waitForExistence(timeout: 10), "Pause all did not offer Resume all")
        XCTAssertTrue(app.staticTexts["Resume all"].exists, "Resume all is not written on the key")
        XCTAssertTrue(app.staticTexts["Downloading"].waitForNonExistence(timeout: 10), "a download kept running after Pause all")
        XCTAssertEqual(resumeAll.frame.maxX, place, accuracy: 1, "the key moved when the queue paused")
        shot("queue-key-paused")
        resumeAll.tap()
        XCTAssertTrue(app.staticTexts["Downloading"].waitForExistence(timeout: 10), "Resume all did not start the queue")
        XCTAssertTrue(pauseAll.waitForExistence(timeout: 5), "Resume all did not offer Pause all")
        sleep(3)
        XCTAssertTrue(pauseAll.exists && !resumeAll.exists, "the queue went back to paused after Resume all")
        XCTAssertEqual(pauseAll.frame.maxX, place, accuracy: 1, "the key moved when the queue resumed")
        shot("queue-key-running")
    }

    /// Finished's own list had no Select; today's files took a swipe each.
    func testFinishedSelectAllRemovesTodaysFilesAndUndoBringsThemBack() {
        launch()
        tab("Finished")
        XCTAssertTrue(app.staticTexts["IMG_4410.HEIC"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Field-Notes-2026.pdf"].waitForExistence(timeout: 30))
        for _ in 0..<3 where !app.buttons["Select all"].exists {
            app.buttons["Select"].tap()
            _ = app.buttons["Select all"].waitForExistence(timeout: 2)
        }
        XCTAssertTrue(app.buttons["Finished"].firstMatch.waitForNonExistence(timeout: 3), "the tab bar stayed under the selection bar")
        XCTAssertFalse(app.buttons["Settings"].exists, "Settings sits where Select all belongs")
        app.buttons["Select all"].tap()
        let remove = app.buttons["Remove 2"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5), "Select all did not pick today's two files")
        XCTAssertTrue(app.buttons["Share 2"].isEnabled)
        shot("finished-root-select")
        remove.tap()
        app.buttons["Remove from list, keep files"].tap()
        XCTAssertTrue(app.staticTexts["Removed 2 downloads"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Finished"].firstMatch.exists, "the tab bar did not come back")
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.staticTexts["IMG_4410.HEIC"].waitForExistence(timeout: 5), "Undo did not bring them back")
    }

    func testSelectRemovesSeveralAndOneUndoBringsThemBack() {
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "5", "-removeChoice", "ask", "-saveFolderAsked", "YES"]
        app.launch()
        tab("Finished")
        fold("Yesterday")
        XCTAssertTrue(app.staticTexts["Archive-00000.zip"].waitForExistence(timeout: 20))
        app.buttons["Select"].tap()
        let remove = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertFalse(remove.isEnabled, "Remove works with nothing picked")
        XCTAssertFalse(app.searchFields.firstMatch.exists, "a search field appeared on Finished while picking")
        // A picked row ticks in place and says it is selected; it does not open its detail.
        app.staticTexts["Archive-00001.zip"].tap()
        app.staticTexts["Archive-00002.zip"].tap()
        XCTAssertTrue(app.buttons["Remove 2"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Select all"].exists, "picking a row left Finished")
        let picked = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Archive-00001.zip'")).firstMatch
        XCTAssertTrue(picked.isSelected, "a picked row does not say it is selected")
        shot("finished-select")
        app.buttons["Remove 2"].tap()
        let keep = app.buttons["Remove from list, keep files"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        keep.tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Removed 2 downloads"].exists)
        XCTAssertFalse(app.staticTexts["Archive-00001.zip"].exists)
        XCTAssertFalse(app.staticTexts["Archive-00002.zip"].exists)
        XCTAssertTrue(app.staticTexts["Archive-00003.zip"].exists)
        undo.tap()
        XCTAssertTrue(app.staticTexts["Archive-00001.zip"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Archive-00002.zip"].exists)
    }

    /// PLAN.md Phase 3a item 14: a row's control type matches its glyph. A screen inside Ferry is a
    /// button (›), a choice made in place is a menu button (⌃⌄), leaving Ferry is a link (↗), and a
    /// fixed value or a field is not a control at all.
    func testEachRowIsTheControlItsGlyphPromises() {
        launch()
        openSettings()
        // Top to bottom: the list drops rows scrolled far off, so a short screen loses the top ones.
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ferry uses'")).firstMatch.waitForExistence(timeout: 5), "Ferry's size does not open its folder")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'free on this'")).firstMatch.exists, "a fixed value is a control")
        // A menu picker's label carries its value: "When you remove a download, Ask".
        XCTAssertTrue(reveal(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'When you remove a download'")).firstMatch), "the Remove choice is not a menu button")
        XCTAssertTrue(reveal(app.buttons["About Ferry"]), "About is not a button")
        app.buttons["Done"].firstMatch.tap()

        tab("Finished")
        let row = app.staticTexts["Field-Notes-2026.pdf"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        // Saved in shows Ferry's folder inside Ferry: a link out went to whichever app claimed
        // it, which was VLC on the owner's iPhone (2026-11-19).
        let savedIn = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Saved in'")).firstMatch
        XCTAssertTrue(savedIn.waitForExistence(timeout: 5), "Saved in is not a button")
        savedIn.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 10), "Ferry's folder did not open")
        XCTAssertEqual(app.state, .runningForeground, "showing the folder left Ferry")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["Download time"].exists, "a finished file does not say how long it took")
        XCTAssertFalse(app.buttons["Download time"].exists, "a fixed value is a control")
        app.buttons["BackButton"].firstMatch.tap()

        tab("Queue")
        app.buttons["Add"].firstMatch.tap()
        let field = app.textFields["Link"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("\(server)/small/Report-Q3.pdf?mb=1")
        XCTAssertTrue(app.buttons["Download 1 MB"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Save as'")).firstMatch.exists, "Save as is a control")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Size'")).firstMatch.exists, "Size is a control")
    }

    /// Voice Control acts on spoken names ("Tap Settings"), so every control on every screen needs
    /// one of Ferry's choosing: not empty, not a symbol name, not the symbol's own description.
    func testEveryControlHasANameVoiceControlCanSay() {
        launch()
        func sweep(_ screen: String) {
            var unnamed: [String] = []
            // Search keeps the keyboard up, as Harbour draws it; its keys and the dictation and emoji
            // buttons under it are the system's, and so is the 44-point suggestion bar above it (three
            // unlabelled buttons spanning the width), so everything from that bar down is skipped.
            let keyboard = app.keyboards.firstMatch
            let keyboardTop = keyboard.exists ? keyboard.frame.minY - 44 : .greatestFiniteMagnitude
            // The system back button reports no label on iOS 26 on every pushed screen, Ferry's
            // own and a plain push in a sheet alike (measured 2026-11-18); it is the system's.
            for button in app.buttons.allElementsBoundByIndex where button.exists && button.isHittable && button.identifier != "BackButton" && button.frame.minY < keyboardTop - 1 {
                let label = button.label
                let symbol = #"^[a-z0-9]+(\.[a-z0-9]+)+$|^[a-z]+$"#
                // An icon-only button gets its symbol's name as identifier and the symbol's own
                // description as label ("Rectangular Selection"), which says nothing about the action.
                let iconOnly = button.identifier.range(of: symbol, options: .regularExpression) != nil
                    && !["Queue", "Finished", "Search"].contains(label)
                if label.trimmingCharacters(in: .whitespaces).isEmpty || label.range(of: symbol, options: .regularExpression) != nil || iconOnly {
                    unnamed.append("'\(label)' (\(button.identifier)) at \(Int(button.frame.minX)),\(Int(button.frame.minY)) \(Int(button.frame.width))x\(Int(button.frame.height))")
                }
            }
            XCTAssertEqual(unnamed, [], "controls on \(screen) that Voice Control cannot name")
        }
        sweep("Queue")
        openSettings()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        sweep("Settings")
        // The list builds rows as they scroll in; About is the last.
        XCTAssertTrue(reveal(app.buttons["About Ferry"]))
        app.buttons["About Ferry"].tap()
        XCTAssertTrue(app.navigationBars["About"].waitForExistence(timeout: 5))
        sweep("About")
        app.buttons["BackButton"].firstMatch.tap()
        app.buttons["Done"].firstMatch.tap()
        tab("Search")
        sweep("Search")
        closeSearch()
        tab("Queue")
        app.staticTexts["linux-6.18.tar.xz"].tap()
        XCTAssertTrue(app.buttons["Retry"].waitForExistence(timeout: 5))
        sweep("Detail")
        // A pushed screen hides the tab bar, as Harbour draws it; the way out is Back.
        app.buttons["BackButton"].firstMatch.tap()
        tab("Finished")
        XCTAssertTrue(app.staticTexts["IMG_4410.HEIC"].waitForExistence(timeout: 20))
        sweep("Finished")
    }

    /// PLAN.md Phase 3a item 2: rows scrolled under the tab bar stay behind the system scroll-edge
    /// effect, so the tab names stay readable; the screenshot is the check.
    func testRowsScrolledUnderTheTabBarLeaveItsNamesReadable() {
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "60", "-removeChoice", "ask", "-saveFolderAsked", "YES", "-ferryAdd", "(\"\(server)/small/Today-1.pdf?mb=1\",\"\(server)/small/Today-2.pdf?mb=1\",\"\(server)/small/Today-3.pdf?mb=1\",\"\(server)/small/Today-4.pdf?mb=1\",\"\(server)/small/Today-5.pdf?mb=1\",\"\(server)/small/Today-6.pdf?mb=1\",\"\(server)/small/Today-7.pdf?mb=1\",\"\(server)/small/Today-8.pdf?mb=1\")"]
        app.launch()
        tab("Finished")
        XCTAssertTrue(app.staticTexts["Today-8.pdf"].waitForExistence(timeout: 30))
        app.swipeUp()
        XCTAssertTrue(app.buttons["Queue"].firstMatch.isHittable, "the tab bar went under the rows")
        shot("scroll-edge-tab-bar")
    }

    /// A finished file's "Arrived" check is decoration: its symbol describes itself as "Selected",
    /// which VoiceOver would read as a selection state.
    func testTheArrivedCheckIsNotReadAsSelected() {
        app.launchArguments = ["-ferryReset", "YES", "-ferrySeedFinished", "3", "-removeChoice", "ask", "-saveFolderAsked", "YES"]
        app.launch()
        tab("Finished")
        fold("Yesterday")
        XCTAssertTrue(app.staticTexts["Archive-00001.zip"].waitForExistence(timeout: 20))
        app.staticTexts["Archive-00001.zip"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Arrived'")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["Selected"].exists, "the Arrived check reads as Selected")
        // On a phone the pushed detail hides the list, and none of the list stays in the tree.
        if app.windows.firstMatch.frame.width < 600 {
            XCTAssertFalse(app.staticTexts["Archive-00000.zip"].exists, "the hidden list is still in the tree")
        }
    }
}

