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

    /// Years · Months · All, side by side with Photos (the operator, 2026-12-17: "animation differences on months and
    /// years with the original apple photos app like the zoom out and zoom in"). The screen is recorded outside the test;
    /// `SCALE-STEP` lines give each step's wall-clock time. Ours on the signed-in library, so a card's photo has a tile
    /// to land on (the recordings stay on the Mac and are deleted after reading).
    func testPhotosScales() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        scaleWalk(XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow"))
    }

    func testOurScales() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        scaleWalk(app)
    }

    /// The operator, 2026-12-18: "moving through screens from months to years or all while scrolling has bug". Switches
    /// right after a fling, on each page; recorded outside the test.
    func testOurScrollSwitches() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        func step(_ name: String) { print(String(format: "SCALE-STEP %.3f %@", Date().timeIntervalSince1970, name)) }
        var spots: [String: CGPoint] = [:]   // the switcher's buttons, tapped where they were (mid-fling they slide)
        func tap(_ level: String) {
            guard let p = spots[level] else { return step("no \(level)") }
            step("tap \(level)")
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y)).tap()
        }
        app.launch()
        sleep(4)
        if app.buttons["Back"].exists { app.buttons["Back"].tap(); sleep(2) }
        for _ in 0..<4 {   // to about 5 columns (the app keeps its zoom; at 33 there is nothing to scroll away from)
            let tile = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,'")).firstMatch
            guard tile.exists, tile.frame.width > 0, Int((app.frame.width / tile.frame.width).rounded()) > 5 else { break }
            app.buttons["View Options"].tap(); sleep(1)
            app.buttons["Zoom In"].firstMatch.tap(); sleep(2)
        }
        if !app.buttons["Collections"].exists { app.buttons["Library"].tap(); sleep(1) }
        app.buttons["Library"].tap(); sleep(2)
        app.swipeDown(velocity: .fast); sleep(1); app.swipeDown(velocity: .fast); sleep(2)   // the bar folds
        for level in ["Years", "Months", "All"] where app.buttons[level].exists {
            let f = app.buttons[level].frame
            spots[level] = CGPoint(x: f.midX, y: f.midY)
        }
        tap("Months"); sleep(2)
        for (fling, level) in [("down", "Years"), ("down", "Months"), ("up", "All"), ("down", "Months"), ("up", "Years"),
                               ("down", "All"), ("down", "Years"), ("down", "All")] {
            step("fling \(fling)")
            if fling == "up" { app.swipeUp(velocity: .fast) } else { app.swipeDown(velocity: .fast) }
            tap(level)
            sleep(2)
        }
        step("end")
    }

    private func scaleWalk(_ app: XCUIApplication) {
        func step(_ name: String) { print(String(format: "SCALE-STEP %.3f %@", Date().timeIntervalSince1970, name)) }
        app.launch()
        sleep(4)
        if app.buttons["Back"].exists { app.buttons["Back"].tap(); sleep(2) }
        if !app.buttons["Collections"].exists { app.buttons["Library"].tap(); sleep(1) }
        app.buttons["Library"].tap(); sleep(2)
        app.buttons["Library"].tap(); sleep(3)     // the newest end
        app.swipeDown(velocity: .slow); sleep(3)   // the bar folds into Years · Months · All
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        for level in ["Months", "Years", "Months", "All", "Years"] {
            if !app.buttons[level].isHittable { app.swipeDown(velocity: .slow); sleep(2) }   // the bar folded again
            guard app.buttons[level].exists else { print("SCALE-STEP no \(level) button"); continue }
            step("to \(level)"); app.buttons[level].tap(); sleep(3)
        }
        step("year card"); middle.tap(); sleep(3)
        step("month card"); middle.tap(); sleep(3)
        step("end")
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

    /// Live Photos, side by side with Photos (the operator, 2026-12-17: "what would the real Apple app do … for all the
    /// cases of interacting with the live photos"). Needs the synthetic Live Photo (magenta-framed still, green-framed
    /// clip) as the newest photo; the screen is recorded outside the test and read frame by frame. `LIVE-STEP` lines
    /// give each step's wall-clock time.
    func testPhotosLive() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        liveWalk(XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow"), prefix: "apple")
    }

    func testOurLive() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        liveWalk(app, prefix: "ours")
    }

    /// Photos with its buttons showing: does a hold hide them, and what the LIVE PHOTO button offers.
    func testPhotosLiveMenu() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DC_TEST_K8"] != nil, "only for the K8 check")
        let app = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        func step(_ name: String) { print(String(format: "LIVE-STEP %.3f %@", Date().timeIntervalSince1970, name)) }
        app.launch()
        sleep(4)
        if app.buttons["Library"].exists { app.buttons["Library"].tap(); sleep(2) }
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,'"))
        XCTAssert(tiles.firstMatch.waitForExistence(timeout: 20))
        let bottom = app.frame.height * 0.84
        guard let newest = tiles.allElementsBoundByIndex.map({ $0.frame }).filter({ !$0.isEmpty && $0.minY < bottom })
            .max(by: { ($0.minY, $0.minX) < ($1.minY, $1.minX) }) else { return XCTFail("no tile") }
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: newest.midX, dy: (newest.minY + min(newest.maxY, bottom)) / 2)).tap()
        sleep(2)
        for _ in 0..<3 { app.swipeLeft(); sleep(1) }
        let live = app.buttons["LIVE PHOTO"]
        if !live.isHittable { middle.tap(); sleep(2) }   // the buttons back (a run before may have hidden them)
        step("buttons \(live.isHittable ? "showing" : "hidden")")
        frames(app, "apple live buttons")
        step("hold 2.5 s"); middle.press(forDuration: 2.5)
        step("released"); sleep(2)
        if live.isHittable {
            step("live button"); live.tap(); sleep(2)
            frames(app, "apple live menu")
            shot(app, "apple-live-menu")
            for e in app.descendants(matching: .any).allElementsBoundByIndex.prefix(200) where !e.label.isEmpty && e.frame.minY > 100 && e.frame.minY < 500 {
                print("MENU \(e.elementType.rawValue) '\(e.label)' \(Int(e.frame.minX)),\(Int(e.frame.minY))")
            }
        }
        step("end")
    }

    private func liveWalk(_ app: XCUIApplication, prefix: String) {
        func step(_ name: String) { print(String(format: "LIVE-STEP %.3f %@", Date().timeIntervalSince1970, name)) }
        app.launch()
        sleep(5)
        for name in ["Continue", "Not Now", "OK"] where app.buttons[name].exists { app.buttons[name].tap(); sleep(1) }
        if app.buttons["Library"].exists { app.buttons["Library"].tap(); sleep(2) }
        let tiles = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo,'"))
        XCTAssert(tiles.firstMatch.waitForExistence(timeout: 20))
        let bottom = app.frame.height * 0.84
        guard let newest = tiles.allElementsBoundByIndex.map { $0.frame }.filter({ !$0.isEmpty && $0.minY < bottom })
            .max(by: { ($0.minY, $0.minX) < ($1.minY, $1.minX) }) else { return XCTFail("no tile") }
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        step("open")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: newest.midX, dy: (newest.minY + min(newest.maxY, bottom)) / 2)).tap()
        sleep(2)
        for _ in 0..<3 { app.swipeLeft(); sleep(1) }   // on to the newest (its row may be under the tab bar)
        step("on the newest")
        sleep(3)
        frames(app, "\(prefix) live viewer")
        shot(app, "\(prefix)-live-1-viewer")
        step("swipe away"); app.swipeRight(); sleep(2)
        step("swipe back"); app.swipeLeft(); sleep(3)
        step("hold 2.5 s"); middle.press(forDuration: 2.5)
        step("released"); sleep(2)
        step("hold 0.6 s"); middle.press(forDuration: 0.6)
        step("released"); sleep(3)
        step("pinch in"); app.pinch(withScale: 3, velocity: 3); sleep(2)
        step("hold zoomed 2 s"); middle.press(forDuration: 2)
        step("released"); sleep(2)
        step("pinch out"); app.pinch(withScale: 0.3, velocity: -3); sleep(2)
        step("swipe away"); app.swipeRight(); sleep(2)
        step("swipe back + pinch in"); app.swipeLeft(); app.pinch(withScale: 2.5, velocity: 3); sleep(3)
        step("pinch out"); app.pinch(withScale: 0.3, velocity: -3); sleep(2)
        let live = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'live'")).firstMatch
        if live.exists, live.isHittable {
            step("live button"); live.tap(); sleep(2)
            frames(app, "\(prefix) live menu")
            shot(app, "\(prefix)-live-2-menu")
        } else {
            print("LIVE-STEP no hittable live button")
        }
        step("end")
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
