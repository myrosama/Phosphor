import XCTest

/// Load for profiling the densest zoom level: opens the library at 23 columns and flicks up and down. Run while
/// `xctrace record --template 'Time Profiler' --attach DCPhotos` records. Needs a signed-in app and
/// TEST_RUNNER_DC_TEST_DENSE=1.
final class DenseScrollTests: XCTestCase {
    func testFlickDense() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_DENSE"] != nil, "only for profiling")
        let app = XCUIApplication()
        app.launchEnvironment = ["FOTOS_BACKUP_OFF": "1"]
        app.launchArguments = ["-AppleLanguages", "(en)", "-lib.columns", "<integer>23</integer>"]  // a plain "23" arrives as a string
        app.launch()
        let grid = app.collectionViews.firstMatch
        XCTAssert(grid.waitForExistence(timeout: 30), app.debugDescription)
        if app.buttons["Not Now"].waitForExistence(timeout: 5) { app.buttons["Not Now"].tap() }
        sleep(4)
        for _ in 0..<6 { grid.swipeDown(velocity: .fast) }
        for _ in 0..<6 { grid.swipeUp(velocity: .fast) }
        sleep(2)
    }
}
