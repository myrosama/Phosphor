import XCTest
@testable import DCPhotos
import FluidTimeline

/// D48 fails closed (K8 Gate 3, security finding 1): a phone photo is "backed up" only right after its upload here,
/// and the phone copies of hidden cloud photos stay out of the library.
final class LocalMarksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testBackedUpOnlyRightAfterTheUploadHere() {
        var m = MarkState()
        XCTAssertEqual(m.settle(["a": .uploading(0.5)], at: t0)["a"], .uploading(0.5))
        XCTAssertEqual(m.settle(["a": .processing], at: t0 + 1)["a"], .processing)        // just finished
        XCTAssertEqual(m.settle(["a": .processing], at: t0 + 60)["a"], .processing)       // within the window
        XCTAssertEqual(m.settle(["a": .processing], at: t0 + MarkState.window + 2)["a"], .waiting)   // no cloud copy came
    }

    /// The engine sent it in an earlier session and its cloud copy is gone: never "backed up", on any refresh (the
    /// first fix compared with its own downgraded mark and saw a fresh upload on the second refresh — Simulator).
    func testSentEarlierWithNoCloudCopyStaysNotBackedUp() {
        var m = MarkState()
        for k in 0..<4 {
            XCTAssertEqual(m.settle(["a": .processing, "b": .waiting], at: t0 + Double(k))["a"], .waiting, "refresh \(k)")
        }
        XCTAssertTrue(m.finished.isEmpty)
    }

    func testAMonthKeepsItsHiddenPhotosApart() {
        func a(_ id: String, hidden: Bool) -> Asset {
            var x = Asset(id: id, isImage: true, isFavorite: false, date: t0, ratio: 1, durationMs: nil, livePhotoVideoId: nil, city: nil, country: nil)
            x.isHidden = hidden
            return x
        }
        let m = BucketData.split([a("1", hidden: false), a("2", hidden: true), a("3", hidden: false)])
        XCTAssertEqual(m.shown.map(\.id), ["1", "3"])
        XCTAssertEqual(m.hidden, ["2"])
    }

    /// The core's index returns a month newest first (index.rs `ORDER BY pos, file_created_at DESC`); the library
    /// reads every month oldest first, and the phone photos merge into that order (K8 Gate 3, spec finding 2).
    func testAMonthFromTheCoreReadsOldestFirst() {
        func a(_ id: String, _ t: TimeInterval) -> Asset {
            Asset(id: id, isImage: true, isFavorite: false, date: t0 + t, ratio: 1, durationMs: nil, livePhotoVideoId: nil, city: nil, country: nil)
        }
        let newestFirst = [a("c", 30), a("b", 20), a("a", 10)]
        let m = BucketData.split(newestFirst)
        XCTAssertEqual(m.shown.map(\.id), ["a", "b", "c"])
        let merged = TimelineStore.merge(m.shown.map { .asset($0, bucket: "") }, [a("phone", 25)])
        XCTAssertEqual(merged.map(\.id), ["a", "b", "phone", "c"])
    }

    /// Sign-out takes the account's list of photos hidden here with it (the key is the account's, read before clearing).
    @MainActor func testSignOutForgetsThePhotosHiddenHere() {
        // the tests run inside the app: put back the signed-in account's own setting afterwards
        let saved = UserDefaults.standard.string(forKey: "timeline.user")
        UserDefaults.standard.set("tester", forKey: "timeline.user")
        defer { UserDefaults.standard.set(saved, forKey: "timeline.user"); UserDefaults.standard.removeObject(forKey: "hiddenNow.tester") }
        let store = TimelineStore()
        store.markHidden(["x"], true)
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "hiddenNow.tester"), ["x"])
        store.clearCache()
        XCTAssertNil(UserDefaults.standard.stringArray(forKey: "hiddenNow.tester"))
    }

    @MainActor func testHidingHereCountsAtOnce() {
        let store = TimelineStore()
        store.markHidden(["x"], true)
        XCTAssertTrue(store.hiddenIDs.contains("x"))
        store.markHidden(["x"], false)
        XCTAssertFalse(store.hiddenIDs.contains("x"))
    }
}

/// The viewer and the month labels format dates in the phone's zone: a wall-clock time must keep its clock reading
/// (K8 Gate 3, spec finding 5: 21:00 in Tashkent showed as 02:00 the next day).
final class WallClockTests: XCTestCase {
    func testAWallClockTimeKeepsItsReadingInThePhonesZone() {
        let wall = DateParsing.day("2026-12-07")!.addingTimeInterval(21 * 3600)   // 21:00 on the camera's clock
        var here = Calendar(identifier: .gregorian); here.timeZone = .current
        let c = here.dateComponents([.day, .hour], from: wall.wallClockHere)
        XCTAssertEqual(c.day, 7)
        XCTAssertEqual(c.hour, 21)
    }

    /// Years ⇄ Months (Gate 3, 2026-12-18): a card's month is its photo's own date read as the groups read it (UTC,
    /// `Calendar.wall`), in any zone the phone is in; a year card turns into its newest month with a picture.
    @MainActor func testScaleCardMonths() {
        func asset(_ id: String, _ iso: String, image: Bool = true) -> Asset {
            Asset(id: id, isImage: image, isFavorite: false, date: ISO8601DateFormatter().date(from: iso)!, ratio: 1,
                  durationMs: image ? nil : 3000, livePhotoVideoId: nil, city: nil, country: nil)
        }
        let assets = [asset("a", "2021-01-31T23:30:00Z"), asset("b", "2021-02-10T10:00:00Z"),
                      asset("c", "2021-03-05T10:00:00Z", image: false)]
        let cells: [GridItemRef] = assets.map { .asset($0, bucket: "x") }
        let months = ScalePage.groups(cells, byYear: false)
        XCTAssertEqual(months.map(\.id), ["2021-01", "2021-02", "2021-03"])
        XCTAssertEqual(ScaleCards.month(of: assets[0].date), "2021-01")   // late on the 31st stays January
        XCTAssertEqual(months.map(\.keyMonth), months.map(\.id))
        let years = ScalePage.groups(cells, byYear: true)
        XCTAssertEqual(years.map(\.id), ["2021"])
        XCTAssertEqual(years[0].key.id, "b")             // the newest picture, not the newer video
        XCTAssertEqual(years[0].keyMonth, "2021-02")
    }
}

/// What the grid and the viewer ask for (K8 plan, Gate 1): thumbnails up to 480 px, previews above, originals only
/// on request.
final class PictureSizeTests: XCTestCase {
    func testTheGridNeverAsksForPreviewsInTheOverview() {
        XCTAssertEqual(CoreMediaLibrary.size(for: .thumbnail(pixels: 96)), .thumbnail)    // the overview
        XCTAssertEqual(CoreMediaLibrary.size(for: .thumbnail(pixels: 480)), .thumbnail)   // 3 columns
        XCTAssertEqual(CoreMediaLibrary.size(for: .thumbnail(pixels: 800)), .preview)     // 1 column
        XCTAssertEqual(CoreMediaLibrary.size(for: .full(maxPixels: 2796)), .preview)
        XCTAssertEqual(CoreMediaLibrary.size(for: .original(zoomed: true)), .original)
    }
}

/// A collection's grid is a fixed list: a photo hidden, deleted or taken out of the album here leaves it at once, and
/// an unchanged list does not reload the grid (K8 Gate 3 round 2).
@MainActor final class FixedListTests: XCTestCase {
    private func a(_ id: String) -> Asset {
        Asset(id: id, isImage: true, isFavorite: false, date: Date(timeIntervalSince1970: 0), ratio: 1, durationMs: nil,
              livePhotoVideoId: nil, city: nil, country: nil)
    }

    func testRemovedPhotosLeaveAndUnchangedListsStay() {
        let lib = CoreMediaLibrary(timeline: TimelineStore(), assets: [a("1"), a("2"), a("3")])
        // a new list shows its photos (b4ab27e's equality check left every collection grid empty)
        XCTAssertEqual((0..<lib.count).map { lib.item(at: $0).id }, ["1", "2", "3"])
        var reloads = 0
        lib.onChange = { reloads += 1 }
        lib.remove(["2"])
        XCTAssertEqual((0..<lib.count).map { lib.item(at: $0).id }, ["1", "3"])
        XCTAssertEqual(lib.index(of: "3"), 1)
        XCTAssertNil(lib.index(of: "2"))
        lib.show([a("1"), a("3")])
        XCTAssertEqual(reloads, 1, "the same list again must not reload the grid")
        XCTAssertEqual(lib.item(at: 99).id, "", "out of range: an empty item, never a crash")
    }
}

/// Near a daylight-saving change the offset of the resulting instant counts, not the wall-clock reading's.
final class WallClockDSTTests: XCTestCase {
    func testTheHourAfterTheSpringChangeKeepsItsReading() {
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = berlin
        for (h, m) in [(3, 30), (1, 30), (12, 0)] {   // after the 02:00→03:00 jump, before it, and midday
            let wall = DateParsing.day("2026-03-29")!.addingTimeInterval(TimeInterval(h * 3600 + m * 60))
            let c = cal.dateComponents([.hour, .minute], from: wall.wallClock(in: berlin))
            XCTAssertEqual([c.hour, c.minute], [h, m], "\(h):\(m)")
        }
    }

    /// W1: the phone list saved after a scan comes back whole on the next launch, marks and phone copies included.
    func testPhoneListComesBackAsSaved() throws {
        let user = "test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: LocalPending.listFile(user)) }   // the app's caches stay as they were
        let a = Asset(id: "local:A", isImage: true, isFavorite: false, date: Date(timeIntervalSince1970: 1_000_000), ratio: 0.75, durationMs: nil,
                      livePhotoVideoId: "phone", city: nil, country: nil)
        let b = Asset(id: "local:B", isImage: false, isFavorite: true, date: Date(timeIntervalSince1970: 1_000_005), ratio: 1.5, durationMs: 1200,
                      livePhotoVideoId: nil, city: nil, country: nil)
        LocalPending.saveList(user, ([(a, .waiting), (b, .processing)], ["cloud-1": "C"]))
        let back = try XCTUnwrap(LocalPending.loadList(user))
        XCTAssertEqual(back.items.map(\.0), [a, b])
        XCTAssertEqual(back.items.map(\.1), [.waiting, .processing])
        XCTAssertEqual(back.copies, ["cloud-1": "C"])
        XCTAssertNil(LocalPending.loadList("someone-else"))
    }
}
