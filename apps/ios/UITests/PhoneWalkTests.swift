import XCTest

/// The K8 bug hunt (docs/mobile/plans/K8-bugs.md): walks every screen of the app on the operator's iPhone the way a
/// person would and keeps a screenshot per step. The screenshots show the operator's photos: they stay on the Mac,
/// never committed or shared. **Read-only:** nothing is deleted, hidden, edited, added to an album, shared out or
/// signed out. Needs a signed-in app and TEST_RUNNER_DC_TEST_WALK=1.
final class PhoneWalkTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_WALK"] != nil, "only for the bug hunt")
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
    }

    /// Library: the first seconds, fast scrolling, the zoom levels, the newest phone photos.
    func test1Library() {
        app.launch()
        usleep(300_000); shot("lib-0.3s")
        sleep(1); shot("lib-1.3s")
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3); shot("lib-4s")
        for i in 0..<4 {
            app.swipeDown(velocity: .fast)
            usleep(250_000); shot("lib-fling-\(i)")
        }
        sleep(2); shot("lib-after-flings")
        app.buttons["Library"].tap(); usleep(400_000); shot("lib-back-to-newest")
        sleep(2)
        let grid = app.windows.firstMatch
        grid.pinch(withScale: 0.5, velocity: -1.5); sleep(1); shot("lib-zoom-out-1")
        grid.pinch(withScale: 0.4, velocity: -2); sleep(1); shot("lib-zoom-out-2")
        grid.pinch(withScale: 0.4, velocity: -2); sleep(1); shot("lib-zoom-out-3")
        app.buttons["View Options"].tap(); sleep(1); app.buttons["Zoom Out"].firstMatch.tap(); sleep(1); shot("lib-menu-zoom-out")
        app.buttons["View Options"].tap(); sleep(1); app.buttons["Zoom Out"].firstMatch.tap(); sleep(1); shot("lib-menu-zoom-out-2")
        app.buttons["View Options"].tap(); sleep(1); app.buttons["Zoom In"].firstMatch.tap(); sleep(1); shot("lib-menu-zoom-in")
        app.buttons["View Options"].tap(); sleep(1); app.buttons["Zoom In"].firstMatch.tap(); sleep(1); shot("lib-menu-zoom-in-2")
        app.buttons["Library"].tap(); sleep(1); shot("lib-newest")
    }

    /// The viewer on the newest photo (a phone photo) and on a cloud one: opening, the original, paging, zoom, info.
    func test2Viewer() {
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        XCTAssert(tapTile(), "no tile on screen")
        usleep(150_000); shot("v-phone-0.15s")
        usleep(600_000); shot("v-phone-0.75s")
        sleep(2); shot("v-phone-2.75s")
        for i in 0..<4 {
            app.swipeRight(velocity: .default)   // older
            usleep(120_000); shot("v-page-\(i)-moving")
            usleep(500_000); shot("v-page-\(i)-0.6s")
            sleep(1); shot("v-page-\(i)-1.6s")
        }
        let mid = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        mid.doubleTap(); usleep(400_000); shot("v-zoomed-0.4s")
        sleep(3); shot("v-zoomed-3.4s")
        mid.doubleTap(); sleep(1); shot("v-unzoomed")
        XCUIDevice.shared.orientation = .landscapeLeft; sleep(2); shot("v-landscape")
        XCUIDevice.shared.orientation = .portrait; sleep(2); shot("v-portrait-again")
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 0, dy: -250)), withVelocity: 800, thenHoldForDuration: 0)
        sleep(1); shot("v-info")
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 0, dy: 250)), withVelocity: 800, thenHoldForDuration: 0)
        sleep(1); shot("v-info-closed")
        mid.tap(); usleep(500_000); shot("v-chrome-hidden")
        mid.tap(); usleep(500_000); shot("v-chrome-shown")
        if app.buttons["More"].exists { app.buttons["More"].tap(); sleep(1); shot("v-more-menu"); mid.tap(); sleep(1) }
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 20, dy: 330)), withVelocity: 1400, thenHoldForDuration: 0)
        usleep(200_000); shot("v-closing"); sleep(1); shot("v-closed")

        // far back in time: cloud photos
        for _ in 0..<3 { app.swipeDown(velocity: .fast); sleep(1) }
        sleep(2); shot("v-old-grid")
        XCTAssert(tapTile(fromBottom: 4), "no tile on screen")
        usleep(150_000); shot("v-cloud-0.15s")
        sleep(1); shot("v-cloud-1.15s")
        sleep(2); shot("v-cloud-3.15s")
        app.swipeLeft(); usleep(120_000); shot("v-cloud-page-moving")
        sleep(2); shot("v-cloud-page-2s")
        mid.doubleTap(); sleep(3); shot("v-cloud-zoomed-3s")
        mid.doubleTap(); sleep(1)
        leaveViewer(); shot("v-cloud-back")
    }

    /// Videos and Live Photos, from their collections.
    func test3VideoAndLive() {
        app.launch()
        XCTAssert(app.buttons["Collections"].waitForExistence(timeout: 30))
        sleep(3)
        app.buttons["Collections"].tap(); sleep(2); shot("m-collections")
        let videos = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Videos'")).firstMatch
        if videos.waitForExistence(timeout: 5) {
            videos.tap(); sleep(2); shot("m-videos")
            tapTile(fromBottom: 2)
            usleep(500_000); shot("m-video-0.5s")
            sleep(2); shot("m-video-2.5s")
            sleep(3); shot("m-video-5.5s")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap(); sleep(1); shot("m-video-tap")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap(); sleep(1)   // the chrome back
            app.swipeLeft(); usleep(300_000); shot("m-video-next-0.3s")
            sleep(2); shot("m-video-next-2.3s")
            XCUIDevice.shared.orientation = .landscapeLeft; sleep(2); shot("m-video-landscape")
            XCUIDevice.shared.orientation = .portrait; sleep(2)
            leaveViewer()
            app.navigationBars.buttons.firstMatch.tap(); sleep(1)
        }
        let live = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Live Photos'")).firstMatch
        for _ in 0..<4 where !live.exists { app.swipeUp(); sleep(1) }   // Media Types sit lower; the list makes rows on screen only
        if live.waitForExistence(timeout: 5) {
            live.tap(); sleep(2); shot("m-live-grid")
            tapTile(fromBottom: 2)
            usleep(400_000); shot("m-live-0.4s")
            usleep(800_000); shot("m-live-1.2s")
            sleep(2); shot("m-live-3.2s")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).press(forDuration: 2)
            shot("m-live-after-hold")
            app.swipeLeft(); usleep(600_000); shot("m-live-next-0.6s")
            sleep(2); shot("m-live-next-2.6s")
            leaveViewer()
            app.navigationBars.buttons.firstMatch.tap(); sleep(1)
        }
    }

    /// Collections: every section, an album, a phone album, the media types; Hidden is left alone (Face ID).
    func test4Collections() {
        app.launch()
        XCTAssert(app.buttons["Collections"].waitForExistence(timeout: 30))
        sleep(3)
        app.buttons["Collections"].tap(); sleep(2); shot("c-top")
        for i in 0..<5 { app.swipeUp(); sleep(1); shot("c-scroll-\(i)") }
        // the first album-like card on screen that is not Hidden or Recently Deleted
        let screen = app.windows.firstMatch.frame
        let cards = app.buttons.allElementsBoundByIndex.filter {
            $0.frame.minY > 150 && $0.frame.maxY < screen.height - 130 && $0.frame.minX >= 0 && $0.frame.maxX <= screen.width
                && !$0.label.isEmpty
                && !["Hidden", "Recently Deleted", "Library", "Collections", "Search", "New Album"].contains(where: $0.label.hasPrefix)
        }
        if let card = cards.first {
            card.tap(); sleep(2); shot("c-opened")
            tapTile(fromBottom: 1); sleep(2); shot("c-opened-viewer")
            leaveViewer()
            app.navigationBars.buttons.firstMatch.tap(); sleep(1)
        }
        for _ in 0..<6 { app.swipeDown() }
        sleep(1); shot("c-back-top")
    }

    /// Search, select, the long-press menu, the tab lens.
    func test5SearchSelectMenu() {
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        app.buttons["Search"].tap(); sleep(1); shot("s-search")
        app.typeText("2025"); sleep(2); shot("s-2025")
        tapTile(); sleep(2); shot("s-open")
        leaveViewer()
        for _ in 0..<4 { app.keys["delete"].exists ? app.keys["delete"].tap() : () }
        app.typeText("video"); sleep(2); shot("s-video")
        app.buttons["Library"].firstMatch.tap(); sleep(2)

        app.buttons["Select"].tap(); sleep(1)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.5)).tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        sleep(1); shot("s-selected-two")
        app.buttons["Cancel"].tap(); sleep(1)

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.2)
        sleep(1); shot("s-long-press")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.2)).tap(); sleep(1)

        let from = app.buttons["Library"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let to = app.buttons["Collections"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.5, thenDragTo: to, withVelocity: 150, thenHoldForDuration: 0.5)
        sleep(1); shot("s-lens-dragged")
    }

    /// R14: Apple's Photos on this iPhone, every zoom level of its library grid, for ours to match. Read-only (pinches
    /// only). Run on its own: `-only-testing:DCPhotosUITests/PhoneWalkTests/test8PhotosAppLevels`.
    func test8PhotosAppLevels() {
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.launch()
        sleep(3)
        if photos.buttons["Library"].exists { photos.buttons["Library"].tap(); sleep(2) }
        shot("p-start")
        // the grid's own scroll view, slow pinches: a fast one on the window did nothing on the device
        let grid = photos.collectionViews.firstMatch.exists ? photos.collectionViews.firstMatch : photos.scrollViews.firstMatch
        for i in 0..<6 { grid.pinch(withScale: 0.6, velocity: -0.4); sleep(2); shot("p-out-\(i)") }
        for i in 0..<7 { grid.pinch(withScale: 1.7, velocity: 0.4); sleep(2); shot("p-in-\(i)") }
    }

    /// W11: three videos opened one after another, for Time Profiler (opening one froze the app for up to 6 s).
    func test9OpenVideos() {
        app.launch()
        XCTAssert(app.buttons["Collections"].waitForExistence(timeout: 30))
        sleep(3)
        app.buttons["Collections"].tap(); sleep(2)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Videos'")).firstMatch.tap(); sleep(3)
        for i in 0..<3 {
            tapTile(fromBottom: i * 2)
            usleep(500_000); shot("w11-\(i)-0.5s")
            sleep(6); shot("w11-\(i)-6.5s")
            leaveViewer(); sleep(2)
        }
    }

    /// R1: three minutes of scrolling while the backup runs; the app's log times each step after a batch lands.
    func test7ScrollDuringBackup() {
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        for i in 0..<45 {
            if i % 2 == 0 { app.swipeDown(velocity: .fast) } else { app.swipeUp(velocity: .fast) }
            if i % 9 == 0 { usleep(200_000); shot("r1-fling-\(i)") }
            sleep(3)
        }
        shot("r1-end")
    }

    /// Settings and the backup screen, watched over a minute and across a trip to the home screen (R5).
    func test6SettingsBackup() {
        app.launch()
        XCTAssert(app.buttons["View Options"].waitForExistence(timeout: 30))
        sleep(3); shot("b-header-0s")
        sleep(20); shot("b-header-20s")
        app.buttons["View Options"].tap(); sleep(1); shot("b-menu")
        XCTAssert(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["Settings"].firstMatch.tap(); sleep(2); shot("b-settings")
        app.swipeUp(); sleep(1); shot("b-settings-2")
        app.swipeDown(); sleep(1)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Backup'")).firstMatch.tap()
        sleep(2); shot("b-backup-0s")
        sleep(15); shot("b-backup-15s")
        sleep(15); shot("b-backup-30s")
        app.swipeUp(); sleep(1); shot("b-backup-lower")
        app.swipeDown(); sleep(1)
        XCUIDevice.shared.press(.home); sleep(20)
        app.activate(); usleep(500_000); shot("b-backup-back-0.5s")
        sleep(5); shot("b-backup-back-5.5s")
        sleep(15); shot("b-backup-back-20s")
    }

    /// Taps a photo tile on screen: the middle one of those visible, `n` before it (older). The grid's tiles are
    /// accessibility elements under a transparent scroll view: tapped at their centre, never as buttons.
    @discardableResult
    private func tapTile(fromBottom n: Int = 0) -> Bool {
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,' OR label BEGINSWITH 'Video,'"))
        guard tiles.firstMatch.waitForExistence(timeout: 5) else { return false }
        let count = tiles.count
        guard count > 0 else { return false }
        tiles.element(boundBy: max(0, count / 2 - n)).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        return true
    }

    /// Back to the grid from the viewer, whatever state it is in.
    private func leaveViewer() {
        let back = app.buttons["Back"].firstMatch
        if back.waitForExistence(timeout: 2) { back.tap() }
        sleep(1)
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
