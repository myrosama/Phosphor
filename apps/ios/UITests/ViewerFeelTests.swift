import XCTest

/// Gate 2 for the viewer's motion: opens a photo, swipes, half-drags (cancels), drags down to close, opens another
/// and closes it with the back button, then pinches the grid through its zoom levels. Meant to run while `simctl io <sim> recordVideo` records, so the frames can be
/// set beside Apple Photos'. Needs a signed-in app (`testSignInAndStay`) and TEST_RUNNER_DC_TEST_FEEL=1.
final class ViewerFeelTests: XCTestCase {
    func testOpenSwipeClose() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_FEEL"] != nil, "only for the motion check")
        let app = XCUIApplication()
        app.launchEnvironment = ["FOTOS_BACKUP_OFF": "1"]
        // the grid's zoom level is remembered: start from 3 columns every run
        app.launchArguments = ["-AppleLanguages", "(en)", "-lib.columns", "<integer>3</integer>"]
        app.launch()
        // the grid's tiles are images to accessibility ("Photo, 5 August 2026"), not cells
        let photos = app.collectionViews.images
        XCTAssert(photos.firstMatch.waitForExistence(timeout: 30), app.debugDescription)
        if app.buttons["Not Now"].waitForExistence(timeout: 5) { app.buttons["Not Now"].tap() }
        sleep(6)

        let tiles = { photos.allElementsBoundByIndex.filter { $0.isHittable && $0.frame.minY > 250 } }
        try XCTUnwrap(tiles().first).tap(); sleep(2)
        app.swipeLeft(); sleep(2)

        let mid = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        // a short drag springs back; a long one closes into the tile
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .slow, thenHoldForDuration: 0.3)
        sleep(1)
        mid.press(forDuration: 0.05, thenDragTo: mid.withOffset(CGVector(dx: 30, dy: 320)), withVelocity: 1400, thenHoldForDuration: 0)
        sleep(2)
        XCTAssert(app.staticTexts["Library"].exists, app.debugDescription)

        try XCTUnwrap(tiles().dropFirst(4).first).tap(); sleep(2)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.09, dy: 0.075)).tap()   // the back button
        sleep(2)
        XCTAssert(app.staticTexts["Library"].exists, app.debugDescription)

        // grid zoom in a level — the screen must stay full of tiles. (A synthesized zoom-OUT pinch never reaches the
        // grid's recognizer on the Simulator — it scrolls instead; check zooming out on the phone.)
        app.collectionViews.firstMatch.pinch(withScale: 2.2, velocity: 1.5); sleep(2)
        XCTAssert(app.staticTexts["Library"].exists, app.debugDescription)
    }
}
