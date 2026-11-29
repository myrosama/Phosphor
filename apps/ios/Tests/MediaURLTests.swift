import XCTest
@testable import DCPhotos

/// I5: every picture comes from the core's local media server — thumbnails from the grid's listener, everything
/// opened from the viewer's — never the worker, while the core serves. Video stays on the worker for now.
@MainActor
final class MediaURLTests: XCTestCase {
    private let api = ImmichClient.shared
    private let grid = URL(string: "http://127.0.0.1:50001/gridsecret")!
    private let viewer = URL(string: "http://127.0.0.1:50002/viewersecret")!
    private let id = "0d1b70eb-f83c-452c-a69b-ea9c43bdc95c"

    override func setUp() { api.activate(server: URL(string: "https://worker.example")!, token: "t") }
    override func tearDown() { api.setMedia(grid: nil, viewer: nil) }

    func testPicturesComeFromTheCore() throws {
        api.setMedia(grid: grid, viewer: viewer)
        let thumb = try XCTUnwrap(api.thumbnailURL(id, .thumbnail))
        XCTAssertTrue(thumb.absoluteString.hasPrefix("\(grid.absoluteString)/api/assets/\(id)/thumbnail"), thumb.absoluteString)
        XCTAssertEqual(URLComponents(url: thumb, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "size" }?.value, "thumbnail")
        for u in [api.thumbnailURL(id, .preview), api.thumbnailURL(id, .fullsize), api.originalURL(id)] {
            let s = try XCTUnwrap(u).absoluteString
            XCTAssertTrue(s.hasPrefix(viewer.absoluteString + "/api/assets/\(id)/"), s)
            XCTAssertFalse(s.contains("worker.example"), s)
        }
        // video stays on the worker until a part can be read before all of it has arrived (see the I5 plan)
        XCTAssertEqual(try XCTUnwrap(api.videoURL(id)).host(), "worker.example")
        XCTAssertTrue(api.isMedia(thumb))
        XCTAssertFalse(api.isMedia(URL(string: "https://worker.example/api/assets/\(id)/thumbnail")!))
    }

    func testOnlyPreloadsAskAsNext() throws {
        api.setMedia(grid: grid, viewer: viewer)
        let pre = try XCTUnwrap(api.thumbnailURL(id, .preview, next: true))
        XCTAssertTrue(pre.query?.contains("next=1") == true, pre.absoluteString)
        XCTAssertFalse(try XCTUnwrap(api.thumbnailURL(id, .preview)).query?.contains("next=1") == true)
    }

    func testWithoutTheCoreTheWorkerAsBefore() throws {
        let thumb = try XCTUnwrap(api.thumbnailURL(id, .thumbnail))
        XCTAssertEqual(thumb.host(), "worker.example")
        XCTAssertFalse(api.isMedia(thumb))
    }

    /// The worker's token never goes to a loopback address, a stale one included (another app may listen there).
    func testTheTokenOnlyGoesToTheWorker() throws {
        api.setMedia(grid: grid, viewer: viewer)
        let stale = URL(string: "http://127.0.0.1:49999/oldsecret/api/assets/\(id)/original")!
        for u in [stale, try XCTUnwrap(api.originalURL(id))] {
            XCTAssertNil(try api.authorized(u).value(forHTTPHeaderField: "Authorization"), u.absoluteString)
            XCTAssertFalse(api.isWorker(u))
        }
        let worker = try XCTUnwrap(api.videoURL(id))
        XCTAssertEqual(try api.authorized(worker).value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertFalse(api.loggable(try XCTUnwrap(api.originalURL(id))).contains("viewersecret"))
    }

    /// A listener the phone closed comes back on a new port: an old address maps onto the new one.
    func testAnOldAddressMovesToTheNewListener() throws {
        api.setMedia(grid: grid, viewer: viewer)
        let old = try XCTUnwrap(api.originalURL(id))
        let newViewer = URL(string: "http://127.0.0.1:50009/othersecret")!
        api.setMedia(grid: grid, viewer: newViewer)
        let moved = try XCTUnwrap(api.rebased(old, from: viewer))
        XCTAssertEqual(moved.absoluteString, old.absoluteString.replacingOccurrences(of: viewer.absoluteString, with: newViewer.absoluteString))
    }
}
