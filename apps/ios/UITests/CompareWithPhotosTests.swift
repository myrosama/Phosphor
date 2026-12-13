import XCTest

/// Apple's Photos and ours on the same Simulator, the same screens, for the operator's "compare elements and tiny
/// details" (2026-12-13). Screenshots only; nothing is changed in either app. The shots stay on the Mac.
final class CompareWithPhotosTests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    func testPhotosScreens() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        walk(XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow"), prefix: "apple")
    }

    func testOurScreens() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        walk(app, prefix: "ours", columns: 3)
    }

    /// Photos' select mode: what its "…" holds and what "Show Selected" does.
    func testPhotosSelectMenu() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        app.launch()
        sleep(4)
        if app.buttons["Library"].exists { app.buttons["Library"].tap(); sleep(2) }
        app.buttons["Select"].tap(); sleep(1)
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        middle.tap(); sleep(1)
        app.buttons["More"].firstMatch.tap(); sleep(1)
        frames(app, "apple select menu")
        shot(app, "apple-select-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap(); sleep(1)   // low, away from the menu
        app.buttons["Sort and Filter"].firstMatch.tap(); sleep(1)
        frames(app, "apple filter menu")
        shot(app, "apple-filter-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap(); sleep(1)   // low, away from the menu
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Show Selected'")).firstMatch.tap(); sleep(2)
        frames(app, "apple show selected")
        shot(app, "apple-show-selected")
        if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap() }
    }

    /// Ours in select mode: the header and its "…" (D3).
    func testOurSelectMenu() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        sleep(5)
        app.buttons["Library"].tap(); sleep(2)
        frames(app, "ours library header")
        app.buttons["Select"].tap(); sleep(1)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap(); sleep(1)
        frames(app, "ours select")
        shot(app, "ours-select")
        app.buttons["More"].firstMatch.tap(); sleep(1)
        frames(app, "ours select menu")
        shot(app, "ours-select-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap(); sleep(1)   // away from the menu
        app.buttons["Cancel"].tap(); sleep(1)
        shot(app, "ours-select-done")
    }

    /// Photos' bar while scrolling (D8): when it folds into the Years · Months · All picker and when it comes back.
    func testPhotosScrollBar() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        barWalk(XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow"), prefix: "apple")
    }

    func testOurScrollBar() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        barWalk(app, prefix: "ours")
    }

    /// The fold and unfold alone, for a screen recording of the animation (D8): Photos' and ours.
    func testPhotosFold() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        foldWalk(XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow"))
    }

    func testOurFold() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        foldWalk(app)
    }

    private func foldWalk(_ app: XCUIApplication) {
        app.launch()
        sleep(4)
        if app.buttons["Back"].exists { app.buttons["Back"].tap(); sleep(2) }   // a photo left open by the run before
        if !app.buttons["Collections"].exists { app.buttons["Library"].tap(); sleep(1) }
        app.buttons["Library"].tap(); sleep(2)
        app.buttons["Library"].tap(); sleep(3)     // again: the newest end
        app.swipeDown(velocity: .slow); sleep(3)   // folds
        app.swipeUp(velocity: .fast); sleep(3)     // back to the newest end: unfolds (the operator's case)
        app.swipeDown(velocity: .slow); sleep(3)   // folds again
        app.buttons["Library"].tap(); sleep(3)      // the circle: unfolds
    }

    private func barWalk(_ app: XCUIApplication, prefix: String) {
        app.launch()
        sleep(4)
        if app.buttons["Library"].exists { app.buttons["Library"].tap(); sleep(1); app.buttons["Library"].tap(); sleep(2) }
        frames(app, "\(prefix) bar at the end"); shot(app, "\(prefix)-bar-1-end")
        app.swipeDown(velocity: .slow); sleep(1)
        frames(app, "\(prefix) bar older"); shot(app, "\(prefix)-bar-2-older")
        app.swipeDown(velocity: .slow); sleep(2)
        frames(app, "\(prefix) bar older, still"); shot(app, "\(prefix)-bar-3-older-still")
        app.swipeUp(velocity: .slow); sleep(1)
        frames(app, "\(prefix) bar newer"); shot(app, "\(prefix)-bar-4-newer")
        app.swipeDown(velocity: .slow); sleep(1)
        for level in ["Years", "Months", "All"] where app.buttons[level].exists {
            app.buttons[level].tap(); sleep(2)
            frames(app, "\(prefix) bar \(level)"); shot(app, "\(prefix)-bar-5-\(level)")
        }
    }

    /// `columns`: our grid steered there first. At the year level it lists ~2,300 tiles to accessibility, and reading
    /// every button there timed out (2026-12-13).
    /// The info panel of a camera photo (exposure values) settles: its card grew by a pixel on every layout pass,
    /// forever, and the app never went idle (2026-12-13). With UIKit's layout-loop detector on; the screen must be
    /// readable at once.
    func testInfoPanelSettles() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-UIViewLayoutFeedbackLoopDebuggingThreshold", "100"]
        app.launch()
        sleep(5)
        app.swipeDown(velocity: .slow); sleep(1)
        app.pinch(withScale: 4, velocity: 2); sleep(2)
        app.pinch(withScale: 4, velocity: 2); sleep(2)
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        middle.press(forDuration: 1.3); sleep(1)   // the hold menu, as the walk
        middle.tap(); sleep(3)                     // opens the photo from its preview
        middle.tap(); sleep(1)
        middle.tap(); sleep(1)
        app.swipeUp(velocity: .slow); sleep(3)
        let start = Date()
        let tree = app.debugDescription
        let a = XCTAttachment(string: tree); a.name = "info-tree"; a.lifetime = .keepAlways; add(a)
        print("PROBE tree \(tree.count) chars in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "the screen did not settle")
        XCTAssertGreaterThan(tree.count, 1000, "the screen could not be read")
    }

    private func walk(_ app: XCUIApplication, prefix: String, columns: Int? = nil) {
        app.launch()
        sleep(5)
        if let columns {
            for _ in 0..<5 {
                let tile = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,' OR label BEGINSWITH 'Video,'")).firstMatch
                guard tile.waitForExistence(timeout: 5), tile.frame.width > 0 else { break }
                let now = Int((app.frame.width / tile.frame.width).rounded())
                if abs(now - columns) <= 1 { break }
                app.buttons["View Options"].tap(); sleep(1)
                app.buttons[now > columns ? "Zoom In" : "Zoom Out"].firstMatch.tap(); sleep(2)
            }
        }
        for name in ["Continue", "Not Now", "OK"] where app.buttons[name].exists { app.buttons[name].tap(); sleep(1) }
        if app.buttons["Library"].exists { app.buttons["Library"].tap(); sleep(2) }
        frames(app, "\(prefix) library")
        shot(app, "\(prefix)-1-library")
        app.swipeDown(velocity: .slow); sleep(1)
        frames(app, "\(prefix) scrolled")
        shot(app, "\(prefix)-2-scrolled")
        app.pinch(withScale: 4, velocity: 2); sleep(2)
        app.pinch(withScale: 4, velocity: 2); sleep(2)
        shot(app, "\(prefix)-3-one-column")
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        middle.press(forDuration: 1.3); sleep(1)
        frames(app, "\(prefix) hold")
        shot(app, "\(prefix)-4-hold")
        middle.tap(); sleep(2)   // on the held photo's preview: it opens the photo (no blind tap to close the menu)
        frames(app, "\(prefix) viewer")
        shot(app, "\(prefix)-5-viewer")
        middle.tap(); sleep(1)
        shot(app, "\(prefix)-6-viewer-tapped")
        middle.tap(); sleep(1)
        app.swipeUp(velocity: .slow); sleep(2)
        frames(app, "\(prefix) info")
        shot(app, "\(prefix)-7-info")
        app.swipeDown(velocity: .slow); sleep(1)
        app.swipeDown(velocity: .fast); sleep(2)
        shot(app, "\(prefix)-8-closed")
        if app.buttons["Select"].exists { app.buttons["Select"].tap(); sleep(1); middle.tap(); sleep(1) }
        frames(app, "\(prefix) select")
        shot(app, "\(prefix)-9-select")
        if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap(); sleep(1) }
        if app.buttons["Collections"].exists { app.buttons["Collections"].tap(); sleep(2) }
        shot(app, "\(prefix)-10-collections")
        if app.buttons["Search"].exists { app.buttons["Search"].tap(); sleep(2) }
        shot(app, "\(prefix)-11-search")
        if app.buttons["Library"].exists { app.buttons["Library"].tap(); sleep(1) }
    }

    /// The buttons and texts on screen with their frames, for exact comparison.
    private func frames(_ app: XCUIApplication, _ title: String) {
        var out = ["FRAMES \(title):"]
        for e in app.buttons.allElementsBoundByIndex.prefix(40) where !e.frame.isEmpty && e.frame.width < 600 && !e.label.hasPrefix("Photo,") {
            out.append("  button '\(e.label)' \(e.identifier) \(Int(e.frame.minX)),\(Int(e.frame.minY)) \(Int(e.frame.width))x\(Int(e.frame.height))")
        }
        for e in app.staticTexts.allElementsBoundByIndex.prefix(20) where !e.frame.isEmpty {
            out.append("  text '\(e.label.prefix(30))' \(Int(e.frame.minX)),\(Int(e.frame.minY)) \(Int(e.frame.width))x\(Int(e.frame.height))")
        }
        print(out.joined(separator: "\n"))
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
