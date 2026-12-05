import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import DCPhotos

/// K5b.4: the pictures a v2 backup sends — sizes never above their sides, oriented, a ThumbHash from the core —
/// and the capture time and zone in the worker's forms.
final class ImageEngineTests: XCTestCase {
    /// A 4032 × 3024 JPEG on disk, stored rotated: EXIF orientation 6 (shown 3024 wide, 4032 high).
    private func photo(orientation: Int) throws -> URL {
        let (w, h) = (4032, 3024)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        ctx.setFillColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1)
        ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation,
                                      kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:11:30 15:04:05",
                                                                       kCGImagePropertyExifOffsetTimeOriginal: "+05:00"]]
        CGImageDestinationAddImage(dst, ctx.makeImage()!, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        return url
    }

    private func size(_ jpeg: Data) -> (Int, Int) {
        let img = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(jpeg as CFData, nil)!, 0, nil)!
        return (img.width, img.height)
    }

    func testPicturesKeepTheirSidesAndTheOrientation() throws {
        let url = try photo(orientation: 6)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = try ImageEngine.pictures(photoAt: url)
        // turned upright: taller than wide, the longest side at each picture's limit
        XCTAssertEqual(size(p.preview).1, ImageEngine.previewSide)
        XCTAssertLessThan(size(p.preview).0, size(p.preview).1)
        XCTAssertEqual(max(size(p.thumbnail).0, size(p.thumbnail).1), ImageEngine.thumbnailSide)
        XCTAssertEqual(max(size(p.micro).0, size(p.micro).1), ImageEngine.microSide)
        XCTAssertNotNil(p.thumbhash)
        XCTAssertGreaterThan(p.preview.count, p.thumbnail.count)
        let capture = ImageEngine.capture(photoAt: url)
        XCTAssertEqual(capture.dateTimeOriginal, "2026-11-30T15:04:05")
        XCTAssertEqual(capture.timeZone, "UTC+5")
        XCTAssertNotNil(capture.exifJSON)
    }

    func testZonesAndWallClocksInTheWorkersForms() {
        XCTAssertEqual(ImageEngine.utcZone("+00:00"), "UTC")
        XCTAssertEqual(ImageEngine.utcZone("+05:00"), "UTC+5")
        XCTAssertEqual(ImageEngine.utcZone("-03:30"), "UTC-3:30")
        XCTAssertEqual(ImageEngine.utcZone("+05:45"), "UTC+5:45")
        XCTAssertNil(ImageEngine.utcZone("05:00"))
        XCTAssertEqual(ImageEngine.utcZone(seconds: -12_600), "UTC-3:30")
        XCTAssertEqual(ImageEngine.isoWall("2026:11:30 15:04:05"), "2026-11-30T15:04:05")
        XCTAssertNil(ImageEngine.isoWall("2026-11-30"))
    }

    func testAPictureSmallerThanASideIsNeverEnlarged() throws {
        let ctx = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let img = ctx.makeImage()!
        XCTAssertEqual(ImageEngine.resized(img, 360)?.width, 40)
        XCTAssertEqual(ImageEngine.resized(img, 20)?.width, 20)
    }
}
