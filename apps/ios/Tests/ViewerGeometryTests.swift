import XCTest
@testable import DCPhotos

/// The viewer's photo lands where the pages draw it: fitted into the screen, centred.
final class ViewerGeometryTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 402, height: 874)

    func testLandscapePhotoFillsTheWidth() {
        let r = screen.fitting(ratio: 2)
        XCTAssertEqual(r.width, 402); XCTAssertEqual(r.height, 201)
        XCTAssertEqual(r.midY, screen.midY)
    }

    func testTallPhotoFillsTheHeight() {
        let r = screen.fitting(ratio: 0.25)
        XCTAssertEqual(r.height, 874); XCTAssertEqual(r.width, 218.5)
        XCTAssertEqual(r.midX, screen.midX)
    }

    func testBrokenRatioStaysOnScreen() {
        XCTAssertTrue(screen.contains(screen.fitting(ratio: 0).insetBy(dx: 0.5, dy: 0.5)))
    }
}
