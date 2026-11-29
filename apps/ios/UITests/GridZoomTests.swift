import XCTest

/// Load for measuring the grid's pinch on the phone: out through every level to the densest, back in to one column.
/// The app's own stutter log (Application Support/leistung.log) records each zoom; Time Profiler can attach meanwhile.
/// Needs a signed-in app and TEST_RUNNER_DC_TEST_ZOOM=1.
final class GridZoomTests: XCTestCase {
    func testPinchThroughLevels() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_ZOOM"] != nil, "only for measuring")
        let app = XCUIApplication()
        app.launchEnvironment = ["FOTOS_BACKUP_OFF": "1"]
        app.launchArguments = ["-AppleLanguages", "(en)", "-lib.columns", "<integer>3</integer>"]
        app.launch()
        let grid = app.collectionViews.firstMatch
        XCTAssert(grid.waitForExistence(timeout: 30), app.debugDescription)
        if app.buttons["Not Now"].waitForExistence(timeout: 5) { app.buttons["Not Now"].tap() }
        sleep(5)
        for _ in 0..<2 {
            for _ in 0..<4 { grid.pinch(withScale: 0.5, velocity: -1.2); sleep(2) }
            for _ in 0..<5 { grid.pinch(withScale: 2.0, velocity: 1.2); sleep(2) }
        }
    }
}
