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

/// A tile's instant colour (from the hash header) matches the blur image the same hash decodes to.
final class AverageColorTests: XCTestCase {
    func testAverageMatchesTheDecodedBlur() throws {
        let hash = "1QcSHQRnh493V4dIh4eXh1h4kJUI"
        let cg = try XCTUnwrap(ThumbHash.cgImage(base64: hash))
        let data = try XCTUnwrap(cg.dataProvider?.data as Data?)
        var sum = [0.0, 0.0, 0.0]
        for p in stride(from: 0, to: data.count, by: 4) { for c in 0..<3 { sum[c] += Double(data[p + c]) / 255 } }
        let n = Double(data.count / 4)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        try XCTUnwrap(ThumbHash.averageColor(base64: hash)).getRed(&r, green: &g, blue: &b, alpha: &a)
        XCTAssertEqual(Double(r), sum[0] / n, accuracy: 0.08)
        XCTAssertEqual(Double(g), sum[1] / n, accuracy: 0.08)
        XCTAssertEqual(Double(b), sum[2] / n, accuracy: 0.08)
    }

    func testGarbageGivesNoColour() {
        XCTAssertNil(ThumbHash.averageColor(base64: "!!"))
    }

    /// Gate 3, 2026-12-14: a 5-byte hash with the alpha bit set read byte 5 and crashed every client showing it.
    func testShortHashWithAlphaIsRefusedNotACrash() {
        XCTAssertNil(ThumbHash.cgImage(base64: "AACAAAA="))
        // Gate 3 round 2: long enough for the header, too short for the alpha values
        XCTAssertNil(ThumbHash.cgImage(base64: "AACAAwAAd3d3d3d3d3d3dw=="))
    }
}
