import XCTest

/// K8 Gate 2 on the Simulator: the FluidTimeline library opens a photo out of its tile, pages, closes it by dragging
/// down and by the back button, and zooms the grid. Screenshots are attached at every step (`xcresulttool export
/// attachments`). Needs a signed-in app and TEST_RUNNER_DC_TEST_K8=1; it never signs in or out.
final class LibraryK8Tests: XCTestCase {
    func testOpenPageCloseZoom() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        // FluidTimeline's tiles are accessibility elements labelled "Photo, <date>" / "Video, <date>"
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,' OR label BEGINSWITH 'Video,'"))
        XCTAssert(tiles.firstMatch.waitForExistence(timeout: 30), app.debugDescription)
        if app.buttons["Not Now"].waitForExistence(timeout: 3) { app.buttons["Not Now"].tap() }
        sleep(2)
        shot("1-grid")

        // tiles lie under the grid's transparent scroll view, so XCUITest never sees them as hittable: tap a place
        // in the middle of the grid (scrolled to the newest, there is always a photo there)
        let gridPoint = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        gridPoint.tap()
        usleep(120_000); shot("2-opening")
        sleep(1); shot("3-open")

        app.swipeLeft(); sleep(1); shot("4-paged")

        let mid = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        // a short drag springs back; a long one closes into the tile
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.3)
        shot("5-half-drag")
        sleep(1)
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 30, dy: 320)), withVelocity: 1400, thenHoldForDuration: 0)
        usleep(150_000); shot("6-closing")
        sleep(2); shot("7-closed")
        XCTAssert(app.staticTexts["Library"].exists, app.debugDescription)

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.62)).tap(); sleep(1)
        app.buttons["Back"].tap(); sleep(2); shot("8-back")

        app.windows.firstMatch.pinch(withScale: 2.2, velocity: 1.5); sleep(2); shot("9-zoomed-in")
        app.windows.firstMatch.pinch(withScale: 0.3, velocity: -2); sleep(2); shot("10-zoomed-out")

        app.buttons["Search"].tap(); sleep(1); shot("11-search")
    }

    /// A video opens in the native player inside the viewer, plays, and closes by dragging down.
    func testVideoPlaysInline() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        // the newest row (bottom left) holds a video on the test Simulator
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.81)).tap()
        sleep(1); shot("v1-opened")
        sleep(3); shot("v2-playing")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        sleep(1); shot("v3-controls")
        let mid = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 0, dy: 320)), withVelocity: 1400, thenHoldForDuration: 0)
        sleep(2); shot("v4-closed")
        XCTAssert(app.staticTexts["Library"].exists)
    }

    /// Select: taps toggle photos, a sideways drag selects a run, Cancel ends it.
    func testSelect() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.buttons["Select"].waitForExistence(timeout: 30))
        sleep(3)
        app.buttons["Select"].tap(); sleep(1)
        // cloud photos fill the upper rows (phone-only ones, lower down, are not selectable)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.25)).tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        sleep(1); shot("s1-two")
        let row = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.4))
        row.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.4)), withVelocity: 600, thenHoldForDuration: 0.2)
        sleep(1); shot("s2-dragged")
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'Selected'")).firstMatch.exists, app.debugDescription)
        app.buttons["Cancel"].tap(); sleep(1); shot("s3-cancelled")
        XCTAssert(app.buttons["Select"].exists)
    }

    /// Collections: the screen, a pinned card and an album open in the library's grid.
    func testCollections() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.buttons["Collections"].waitForExistence(timeout: 30))
        app.buttons["Collections"].tap(); sleep(3); shot("c1-collections")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Videos'")).firstMatch.tap(); sleep(3); shot("c2-videos")
        app.navigationBars.buttons.firstMatch.tap(); sleep(1)
        app.swipeUp(); sleep(1); shot("c3-scrolled")
    }

    /// Settings from the library's menu: backup, the daily limit's bar (D46), appearance.
    func testSettings() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-backup.dailyCap", "10000"]
        app.launch()
        XCTAssert(app.buttons["View Options"].waitForExistence(timeout: 30))
        app.buttons["View Options"].tap(); sleep(1)
        app.buttons["Settings"].tap(); sleep(2); shot("st1-settings")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Backup'")).firstMatch.tap(); sleep(2); shot("st3-backup")
    }

    /// The viewer's actions: the "…" menu and the delete question. Always cancelled: the test account holds the
    /// operator's photos (D42), nothing is deleted or hidden here.
    func testViewerActions() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        // D44's original after a moment on the photo: the Simulator reports no Wi-Fi, so allow mobile data (this launch only)
        app.launchArguments = ["-AppleLanguages", "(en)", "-viewer.originalsOnMobileData", "YES"]
        app.launchEnvironment = ["FOTOS_TEST_SLOW_ORIGINAL": "1"]   // the original's loading indicator stays ~3 s
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.25)).tap()   // a cloud photo, upper rows
        sleep(3); shot("a1-viewer")   // ~1 s on the photo, the original asked for, its indicator up
        app.buttons["More"].tap(); sleep(1); shot("a2-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); sleep(1)   // dismiss the menu
        app.buttons["Delete"].tap(); sleep(1); shot("a3-delete-question")
        // iOS 26 shows the question as a popover on the trash button: tapping outside cancels it
        XCTAssert(app.buttons["Delete Photo"].waitForExistence(timeout: 3) || app.buttons["Delete Video"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap(); sleep(1)
        XCTAssertFalse(app.buttons["Delete Photo"].exists)
        app.buttons["Back"].tap(); sleep(1)
        XCTAssert(app.staticTexts["Library"].exists)
    }

    /// A long press lifts the tile into a preview with the action menu; it is dismissed, nothing is done.
    func testLongPressMenu() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 1.2)
        sleep(1); shot("l1-menu")
        XCTAssert(app.buttons["Share"].exists || app.buttons["Favorite"].exists, app.debugDescription)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap(); sleep(1)
        app.buttons["Library"].tap(); sleep(1); shot("l2-newest")
    }

    /// The tab switch: a slow drag from Library to Collections, held (screenshots are taken from outside meanwhile).
    func testTabLens() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.buttons["Collections"].waitForExistence(timeout: 30))
        sleep(4)
        let from = app.buttons["Library"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let to = app.buttons["Collections"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 1.5, thenDragTo: to, withVelocity: 60, thenHoldForDuration: 2)
        sleep(1)
        XCTAssert(app.buttons["Collections"].isSelected, app.debugDescription)
    }

    /// A Live Photo from the Live Photos collection: it moves on arriving, and plays in full while held.
    func testLivePhoto() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.buttons["Collections"].waitForExistence(timeout: 30))
        sleep(4)
        app.buttons["Collections"].tap(); sleep(2)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Live Photos'")).firstMatch.tap(); sleep(1)
        shot("lp0-collection-1s"); sleep(7); shot("lp0-collection-8s")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.2)).tap()
        usleep(900_000); shot("lp1-hint")
        sleep(3); shot("lp2-still")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).press(forDuration: 2.5)
        shot("lp3-after-hold")
    }

    /// Paging between photos: a slow half swipe, held (frames are taken from outside meanwhile).
    func testHalfSwipe() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        sleep(3)
        for _ in 0..<2 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)),
                        withVelocity: 80, thenHoldForDuration: 2.5)
            sleep(2)
        }
    }

    /// C1 (W5, R3): after every swipe the viewer comes to rest on one page. Fast flicks, slow drags, quick pairs.
    func testSwipesSettleOnAPage() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        sleep(3)
        let width = app.windows.firstMatch.frame.width
        let mid = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func swipe(_ style: Int, _ i: Int) {
            switch style {
            case 0: app.swipeLeft()
            case 1: mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: -width * 0.6, dy: 0)), withVelocity: 300, thenHoldForDuration: 0)
            case 2: app.swipeLeft(); usleep(150_000); app.swipeLeft()
            default: mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: width * 0.3, dy: 8)), withVelocity: 600, thenHoldForDuration: 0)
            }
        }
        for i in 0..<16 {
            swipe(i % 4, i)
            sleep(1)
            // a page at rest fits the screen; a pager stuck between pages shows two, each cut by an edge
            let pages = app.images.matching(NSPredicate(format: "label == 'Photo' OR label == 'Video'")).allElementsBoundByIndex
                .map { $0.frame }.filter { $0.maxX > 1 && $0.minX < width - 1 }
            let cut = pages.filter { $0.minX < -1 || $0.maxX > width + 1 }
            if !cut.isEmpty { shot("stuck-\(i)-style-\(i % 4)") }
            XCTAssert(cut.isEmpty, "swipe \(i) (style \(i % 4)): pages \(pages)")
        }
    }

    /// C3: the viewer turns to landscape and stays open there (the operator was "kicked out to portrait after a moment").
    func testRotationKeepsViewerOpen() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        sleep(2)
        XCTAssert(app.buttons["Back"].exists, "the viewer opened")
        XCUIDevice.shared.orientation = .landscapeLeft
        for t in [1, 3, 6] {
            sleep(t == 1 ? 1 : (t == 3 ? 2 : 3))
            shot("rot-landscape-\(t)s")
            XCTAssert(app.buttons["Back"].exists, "still open in landscape after \(t) s")
        }
        app.swipeLeft(); sleep(2); shot("rot-landscape-next")
        XCTAssert(app.buttons["Back"].exists, "still open after a swipe in landscape")
        XCUIDevice.shared.orientation = .portrait
        sleep(2); shot("rot-portrait-again")
        XCTAssert(app.buttons["Back"].exists, "still open back in portrait")
        app.buttons["Back"].tap(); sleep(2)

        // a video, turned while it plays (the operator's case: a video page in landscape, then the grid)
        app.buttons["Collections"].tap(); sleep(2)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Videos'")).firstMatch.tap(); sleep(3)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.25)).tap()
        sleep(3)
        XCTAssert(app.buttons["Back"].exists, "the video opened")
        XCUIDevice.shared.orientation = .landscapeRight
        for t in 1...8 {
            sleep(1)
            if t % 2 == 0 { shot("rot-video-\(t)s") }
            XCTAssert(app.buttons["Back"].exists, "the video still open in landscape after \(t) s")
        }
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
    }

    /// R17: a screenshot is a card between the bars; a tap fills the screen with it, another brings the card back.
    /// Needs a screenshot as the newest photo (the check adds one with `simctl addmedia`).
    func testScreenShapedCard() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        app.buttons["Library"].tap(); sleep(2)   // the newest end
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,'"))
        XCTAssert(tiles.firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        // the newest tile: the last one, lowest and rightmost (the grid keeps it above the tab bar)
        let f = try XCTUnwrap(tiles.allElementsBoundByIndex.map { $0.frame }.filter { !$0.isEmpty }
            .max { ($0.minY, $0.minX) < ($1.minY, $1.minX) })
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.midX, dy: f.midY)).tap()
        sleep(2); shot("card-with-bars")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        usleep(150_000); shot("card-growing")
        sleep(1); shot("card-full-screen")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        sleep(1); shot("card-back")
    }

    /// R11: a relaunch opens where the app was left: the same level, the same photos, the same tab.
    func testRelaunchKeepsThePlace() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        for _ in 0..<2 {
            app.buttons["View Options"].tap(); sleep(1)
            app.buttons["Zoom Out"].firstMatch.tap(); sleep(2)
        }
        app.swipeDown(); sleep(2)
        shot("place-before")
        XCUIDevice.shared.press(.home); sleep(2)
        app.terminate()
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(5); shot("place-after")

        app.buttons["Collections"].tap(); sleep(2)
        XCUIDevice.shared.press(.home); sleep(2)
        app.terminate()
        app.launch()
        sleep(5); shot("tab-after")
        XCTAssert(app.buttons["Collections"].isSelected, "Collections comes back as the tab")
        app.buttons["Library"].tap(); sleep(1)   // leave it on the library for the other checks
        XCUIDevice.shared.press(.home); sleep(1)
    }

    /// The overview levels at the newest end: the last row rests above the tab bar (no empty band).
    func testOverviewEnd() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        for i in 0..<3 {
            app.buttons["View Options"].tap(); sleep(1)
            app.buttons["Zoom Out"].firstMatch.tap(); sleep(2)
            app.buttons["Library"].tap(); sleep(2)   // the newest end
            shot("end-zoom-out-\(i + 1)")
        }
        for _ in 0..<3 { app.buttons["View Options"].tap(); sleep(1); app.buttons["Zoom In"].firstMatch.tap(); sleep(1) }
    }

    /// Grid engine step 2: the overview levels drawn as mosaics; zooming between them and to the tiles below; flings.
    func testMosaicLevels() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        go(to: 33, app); XCTAssertEqual(columns(app), 33)
        shot("mosaic-years")
        app.swipeDown(velocity: .fast); usleep(300_000); shot("mosaic-years-fling")
        sleep(2)
        go(to: 15, app); XCTAssertEqual(columns(app), 15)
        shot("mosaic-months")
        app.swipeUp(velocity: .fast); usleep(300_000); shot("mosaic-months-fling")
        sleep(2)
        go(to: 5, app); shot("tiles-5")
        go(to: 3, app); shot("tiles-3")
        app.buttons["Library"].tap(); sleep(1)
    }

    /// D50 on a phone-only photo: the newest, an image the check adds with `simctl addmedia` (the Simulator's backup
    /// is off). The hold menu, Favourite through PhotoKit and back, Select. Nothing is deleted.
    func testPhonePhotoActions() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        go(to: 5, app)   // the menu is off at the overview levels (a hold there ends as a tap: one level in)
        toNewest(app)
        let bar = min(app.buttons["Library"].frame.minY, app.buttons["Collections"].frame.minY) - 8   // the floating tab bar
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,'"))
        XCTAssert(tiles.firstMatch.waitForExistence(timeout: 10))
        let f = try XCTUnwrap(tiles.allElementsBoundByIndex.map { $0.frame }.filter { !$0.isEmpty && $0.minY < bar }
            .max { ($0.minY, $0.minX) < ($1.minY, $1.minX) })
        let newest = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.midX, dy: (f.minY + min(f.maxY, bar)) / 2))
        func favourite(_ step: String) {
            newest.press(forDuration: 1.2); sleep(1); shot("phone-menu-\(step)")
            XCTAssert(app.buttons["Share"].exists && app.buttons["Delete"].exists && app.buttons["Hide"].exists, "no phone menu")
            // a cloud photo's menu has Copy: never favourite the live account's photo by mistake
            guard !app.buttons["Copy"].exists else { return XCTFail("not the phone-only test image") }
            (app.buttons["Favorite"].exists ? app.buttons["Favorite"] : app.buttons["Unfavorite"]).tap(); sleep(3)
            XCTAssertEqual(app.state, .runningForeground, "PhotoKit's change block took the app down")
        }
        favourite("1")
        favourite("2")   // and back
        app.buttons["Select"].tap(); sleep(1)
        newest.tap(); sleep(1); shot("phone-selected")
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'Selected'")).firstMatch.exists, "not selected")
        app.buttons["Cancel"].tap(); sleep(1)
    }

    /// D6 and D51 on a phone-only photo (the newest: a plain JPEG the check adds, located at the Eiffel Tower): the
    /// info panel reads PhotoKit and the file's header, and names the place with Apple's geocoder. Nothing is changed.
    func testPhonePhotoInfo() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        go(to: 5, app)
        toNewest(app)
        let bar = min(app.buttons["Library"].frame.minY, app.buttons["Collections"].frame.minY) - 8
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,'"))
        let f = try XCTUnwrap(tiles.allElementsBoundByIndex.map { $0.frame }.filter { !$0.isEmpty && $0.minY < bar }
            .max { ($0.minY, $0.minX) < ($1.minY, $1.minX) })
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.midX, dy: (f.minY + min(f.maxY, bar)) / 2)).tap()
        sleep(2)
        app.swipeUp(velocity: .slow); sleep(3)
        shot("phone-info")
        XCTAssertEqual(app.state, .runningForeground, "the panel took the app down")
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'JPEG'")).firstMatch.exists, "not the place test image's panel")
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Paris'")).firstMatch.waitForExistence(timeout: 10), "no place name")
        app.swipeUp(velocity: .slow); sleep(1); shot("phone-info-scrolled")   // the place clear of the bottom bar
        app.swipeDown(velocity: .slow); sleep(1)
        app.swipeDown(velocity: .fast); sleep(2)
    }

    /// The operator, 2026-12-13: "flashing white or dark between sharp zoom". Zooms through the levels with pinches
    /// and the menu, for a screen recording of the frames in between.
    func testZoomFlash() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(4)
        go(to: 33, app); sleep(3)
        app.pinch(withScale: 3, velocity: 4); sleep(3)    // 33 -> 15, first visit
        go(to: 33, app); sleep(3)                          // back out
        app.pinch(withScale: 3, velocity: 4); sleep(3)    // 33 -> 15 again: its blocks come from the cache
        app.pinch(withScale: 3, velocity: 4); sleep(3)    // 15 -> 5
        go(to: 15, app); sleep(15)                         // back to 15 through the menu; its last pictures come after the screen's
    }

    /// The stutter check (2026-12-13, the operator: "run 40k+ photos without any sloppy feel"): a made-up library of
    /// 40,000 photos, the same scrolls and pinches every run; the app's log has each one's late frames ("Ruckler").
    func testStutter40k() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-DCSampleLibrary", "40000"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        func flicks() { app.swipeUp(velocity: .fast); app.swipeUp(velocity: .fast); app.swipeDown(velocity: .fast) }
        flicks()
        // out through the menu (a test's closing pinch went the wrong way), in by pinching
        for want in [5, 15, 33] { go(to: want, app); shot("sample-\(want)-first"); sleep(1); flicks(); shot("sample-\(want)-flicked") }
        for _ in 0..<3 { app.pinch(withScale: 3, velocity: 4); sleep(1); flicks() }        // 33 -> 15 -> 5 -> 3
        for _ in 0..<3 {                                                                   // the operator's 15 -> 5 -> 3
            go(to: 15, app); app.pinch(withScale: 3, velocity: 4); app.pinch(withScale: 3, velocity: 4)
        }
        sleep(2)
    }

    /// The operator, 2026-12-17: a 16:9 Live Photo played its motion 4:3, the photo showing above and below. A driver for
    /// a look, not a check: back through the newest photos to the first four Live Photos, shots while each plays its
    /// motion on arrival (read the shots: the motion must fill the photo's frame).
    func testLivePhotoFill() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        go(to: 5, app)
        toNewest(app)
        let bar = min(app.buttons["Library"].frame.minY, app.buttons["Collections"].frame.minY) - 8
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,'"))
        XCTAssert(tiles.firstMatch.waitForExistence(timeout: 10))
        let f = try XCTUnwrap(tiles.allElementsBoundByIndex.map { $0.frame }.filter { !$0.isEmpty && $0.minY < bar }
            .max { ($0.minY, $0.minX) < ($1.minY, $1.minX) })
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.midX, dy: (f.minY + min(f.maxY, bar)) / 2)).tap()
        // back through the newest photos to the first Live Photos; each plays its motion briefly on arrival
        var found = 0
        for _ in 0..<30 where found < 4 {
            app.swipeRight()
            usleep(300_000)
            guard app.buttons["Live Photo"].exists else { continue }
            for i in 0..<3 { usleep(250_000); shot("live-\(found)-\(i)") }
            found += 1
        }
        XCTAssertGreaterThan(found, 0, "no Live Photo among the newest 30")
    }

    /// The operator, 2026-12-17: "the all level lags, around 30 fps, on the local photos; 120 fps on our cloud pics".
    /// A driver for the phone's log (`Scrollen … Ruckler`), not a check: 5 and 3 columns at the newest end, where the
    /// phone's own photos are, dragged at a finger's pace and flung.
    func testScrollAllNewest() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        // a finger's pace (dragged, then held still: no fling) and flings, at 5 and at 3 columns
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        for columns in [5, 3] {
            go(to: columns, app)
            toNewest(app)
            sleep(2)
            for _ in 0..<8 { top.press(forDuration: 0.05, thenDragTo: bottom, withVelocity: 500, thenHoldForDuration: 0.3) }
            for _ in 0..<4 { app.swipeDown(velocity: .fast); sleep(1) }
            for _ in 0..<4 { app.swipeUp(velocity: .fast); sleep(1) }
        }
    }

    /// The operator, 2026-12-17: "the month grid to the all grid switch animation lags a lot". The bar's Years · Months
    /// · All, switched back and forth; the app's log measures each switch ("Wechsel …").
    func testBarSwitches() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        XCTAssert(app.staticTexts["Library"].waitForExistence(timeout: 30))
        sleep(3)
        app.swipeDown(velocity: .fast); sleep(1); app.swipeDown(velocity: .fast); sleep(2)   // away from the end: the bar folds
        XCTAssert(app.buttons["Months"].waitForExistence(timeout: 5), "no Years · Months · All bar")
        for level in ["Months", "All", "Months", "All", "Years", "Months", "All"] {
            // All opens at the month that was in the middle (Photos): at the newest end the bar is the tabs again
            if !app.buttons[level].isHittable { app.swipeDown(velocity: .fast); sleep(2) }
            app.buttons[level].tap(); sleep(2)
            shot("bar-\(level)")
        }
    }

    /// To the newest photos: with the bar folded (D8) the first tap only unfolds it.
    private func toNewest(_ app: XCUIApplication) {
        if !app.buttons["Collections"].exists { app.buttons["Library"].tap(); sleep(1) }
        app.buttons["Library"].tap(); sleep(2)
    }

    /// The grid's columns now, from a tile's width: the tiles are the grid's only accessibility elements (the pills
    /// are not), and the run before may have left any level (the app restores it).
    private func columns(_ app: XCUIApplication) -> Int {
        let tile = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,' OR label BEGINSWITH 'Video,'")).firstMatch
        guard tile.waitForExistence(timeout: 5), tile.frame.width > 0 else { return 0 }
        let ratio = app.frame.width / tile.frame.width
        return [33, 15, 5, 3, 1].min { abs(CGFloat($0) - ratio) < abs(CGFloat($1) - ratio) } ?? 0
    }

    /// To a level through the "…" menu, steered by the columns on screen (never a blind tap: on the grid it zooms).
    private func go(to want: Int, _ app: XCUIApplication) {
        // a run before may have left Years or Months (the app keeps the level): the grid's buttons are All's
        if !app.buttons["View Options"].exists, app.buttons["All"].exists { app.buttons["All"].tap(); sleep(2) }
        for _ in 0..<5 {
            let now = columns(app)
            guard now != want, now != 0 else { break }
            app.buttons["View Options"].tap(); sleep(1)
            app.buttons[now > want ? "Zoom In" : "Zoom Out"].firstMatch.tap(); sleep(2)
        }
        XCTAssertEqual(columns(app), want, "not at \(want) columns")
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
