import XCTest
@testable import DCPhotos

final class PhotoSearchTests: XCTestCase {
    private func asset(_ id: String, _ date: String, city: String? = nil, video: Bool = false, favorite: Bool = false) -> GridItemRef {
        .asset(Asset(id: id, isImage: !video, isFavorite: favorite, date: DateParsing.day(date)!, ratio: 1,
                     durationMs: video ? 1000 : nil, livePhotoVideoId: nil, city: city, country: nil), bucket: "")
    }

    func testEveryWordMustMatchPlaceMonthYearOrKind() {
        let cells = [
            asset("a", "2025-12-03", city: "Tashkent"),
            asset("b", "2026-12-05", city: "Tashkent", video: true),
            asset("c", "2026-08-21", city: "Samarkand", favorite: true),
            .placeholder(bucket: "2026-01-01", index: 0),
        ]
        XCTAssertEqual(PhotoSearch.matches("tashkent", in: cells).map(\.id), ["a", "b"])
        XCTAssertEqual(PhotoSearch.matches("Tashkent 2026", in: cells).map(\.id), ["b"])
        XCTAssertEqual(PhotoSearch.matches("december", in: cells).map(\.id), ["a", "b"])
        XCTAssertEqual(PhotoSearch.matches("декабря", in: cells).map(\.id), ["a", "b"])
        XCTAssertEqual(PhotoSearch.matches("videos", in: cells).map(\.id), ["b"])
        XCTAssertEqual(PhotoSearch.matches("favorites august", in: cells).map(\.id), ["c"])
        XCTAssertEqual(PhotoSearch.matches("  ", in: cells).map(\.id), [])
        XCTAssertEqual(PhotoSearch.matches("bukhara", in: cells).map(\.id), [])
    }

    func testPlacesMostFirst() {
        let cells = [asset("a", "2025-12-03", city: "Tashkent"), asset("b", "2026-12-05", city: "Tashkent"),
                     asset("c", "2026-08-21", city: "Samarkand")]
        XCTAssertEqual(PhotoSearch.places(in: cells).map(\.name), ["Tashkent", "Samarkand"])
    }

    func testPhoneMergeKeepsDateOrder() {
        let cloud: [GridItemRef] = [asset("a", "2026-01-05"), .placeholder(bucket: "2026-03-01", index: 0), asset("c", "2026-05-01")]
        let local = [("l1", "2025-12-31"), ("l2", "2026-03-15"), ("l3", "2026-06-01")].map {
            Asset(id: $0.0, isImage: true, isFavorite: false, date: DateParsing.day($0.1)!, ratio: 1,
                  durationMs: nil, livePhotoVideoId: nil, city: nil, country: nil)
        }
        XCTAssertEqual(TimelineStore.merge(cloud, local).map(\.id), ["l1", "a", "2026-03-01#0", "l2", "c", "l3"])
    }
}
