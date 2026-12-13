import XCTest
@testable import DCPhotos

/// The info panel's camera name and shutter speed, as Photos writes them (D6).
final class DetailsTests: XCTestCase {
    @MainActor func testCameraAndShutter() {
        XCTAssertEqual(CoreMediaLibrary.camera("Apple", "iPhone 15 Pro Max"), "iPhone 15 Pro Max")
        XCTAssertEqual(CoreMediaLibrary.camera("Canon", "Canon EOS R6"), "Canon EOS R6")
        XCTAssertEqual(CoreMediaLibrary.camera("FUJIFILM", "X-T4"), "FUJIFILM X-T4")
        XCTAssertEqual(CoreMediaLibrary.camera("Sony", nil), "Sony")
        XCTAssertNil(CoreMediaLibrary.camera(nil, nil))
        XCTAssertEqual(CoreMediaLibrary.shutter(1.0 / 120), "1/120")
        XCTAssertEqual(CoreMediaLibrary.shutter(2), "2")
    }
}
