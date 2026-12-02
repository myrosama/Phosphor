import XCTest
@testable import DCPhotos

/// The timeline's columns from the worker: one odd value must not blank a whole month.
final class BucketDecodeTests: XCTestCase {
    func testDurationAsTextOrNumber() throws {
        let json = #"""
        {"id":["a","b","c","d"],"isImage":[false,false,false,true],"isFavorite":[false,false,false,false],
         "fileCreatedAt":["2026-08-01T10:00:00","2026-08-01T10:00:00","2026-08-01T10:00:00","2026-08-01T10:00:00"],
         "ratio":[1,1,1,1],"duration":[5000,"0:00:05.500","nonsense",null],"livePhotoVideoId":[null,null,null,null]}
        """#
        let cols = try JSONDecoder().decode(BucketColumns.self, from: Data(json.utf8))
        XCTAssertEqual(cols.assets()?.map(\.durationMs), [5000, 5500, nil, nil])
    }

    func testHiddenFlagFromVisibility() throws {
        let json = #"""
        {"id":["a","b"],"isImage":[true,true],"isFavorite":[false,false],
         "fileCreatedAt":["2026-08-01T10:00:00","2026-08-01T10:00:00"],"ratio":[1,1],"livePhotoVideoId":[null,null],
         "visibility":["timeline","archive"]}
        """#
        let cols = try JSONDecoder().decode(BucketColumns.self, from: Data(json.utf8))
        XCTAssertEqual(cols.assets()?.map(\.isHidden), [false, true])
    }

    func testAMonthWithAShortColumnIsRefusedNotIndexedPastItsEnd() {
        let json = #"""
        {"id":["a","b"],"isImage":[true],"isFavorite":[false,false],
         "fileCreatedAt":["2026-08-01T10:00:00","2026-08-01T10:00:00"],"ratio":[1,1],"livePhotoVideoId":[null,null]}
        """#
        XCTAssertNil(ImmichClient.decodeBucket(Data(json.utf8)))
    }

    /// I6: a row from the core's library index becomes the same `Asset` as the worker's columns give.
    func testARowFromTheIndexReadsLikeTheWorkersColumns() throws {
        let json = #"""
        {"id":["a"],"isImage":[false],"isFavorite":[true],"fileCreatedAt":["2026-08-02T10:00:00.000"],
         "localOffsetHours":[5],"ratio":[0.75],"duration":[12345],"livePhotoVideoId":["v"],"city":["Tashkent"],
         "country":["Uzbekistan"],"thumbhash":["1QcSHQRnh493V4dIh4eXh1h4kJUI"],"createdAt":["2026-08-03T00:00:00.000Z"],
         "ownerId":["u1"],"visibility":["archive"]}
        """#
        let fromWorker = try XCTUnwrap(JSONDecoder().decode(BucketColumns.self, from: Data(json.utf8)).assets()?.first)
        let row = LibraryAsset(id: "a", isImage: false, isFavorite: true, fileCreatedAt: "2026-08-02T10:00:00.000",
                               localOffsetHours: 5, ratio: 0.75, durationMs: 12345, livePhotoVideoId: "v", city: "Tashkent",
                               country: "Uzbekistan", thumbhash: "1QcSHQRnh493V4dIh4eXh1h4kJUI",
                               createdAt: "2026-08-03T00:00:00.000Z", ownerId: "u1", visibility: "archive")
        XCTAssertEqual(row.asset, fromWorker)
        let bare = LibraryAsset(id: "b", isImage: true, isFavorite: false, fileCreatedAt: "2026-08-02T10:00:00.000",
                                localOffsetHours: nil, ratio: nil, durationMs: nil, livePhotoVideoId: nil, city: nil,
                                country: nil, thumbhash: nil, createdAt: nil, ownerId: nil, visibility: nil)
        XCTAssertEqual(bare.asset.ratio, 1)
        XCTAssertFalse(bare.asset.isHidden)
    }

    func testMillisParse() {
        XCTAssertEqual(Millis.parse("1:02:03.250"), 3_723_250)
        XCTAssertEqual(Millis.parse("5000"), 5000)
        XCTAssertNil(Millis.parse("-0:00:01"))
        XCTAssertNil(Millis.parse("::"))
    }

    /// The hand parser reads every capture time exactly as the formatter did, and leaves the odd ones to it.
    func testWallClockMatchesTheFormatter() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateParsing.utc
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        var rng = SystemRandomNumberGenerator()
        var samples = ["2024-02-29T23:59:59", "2023-02-29T10:00:00", "2100-02-29T00:00:00", "2000-02-29T00:00:00",
                       "1970-01-01T00:00:00", "1969-12-31T23:59:59", "1600-03-01T12:00:00", "1582-10-04T00:00:00",
                       "2024-13-01T00:00:00", "2024-04-31T00:00:00", "2024-01-01T24:00:00", "2024-01-01T10:60:00",
                       "2024-1-01T10:00:00", "20240101T10:00:00", "abcd-01-01T00:00:00", "9999-12-31T23:59:59",
                       "2016-12-31T23:59:60", "2024-01-01T10:00:00-05:00", "2024-01-01t10:00:00",
                       "2024-01-01 10:00:00", "1599-12-31T23:59:59", "２０２４-01-01T10:00:00", "٢٠٢٤-01-01T10:00:00"]
        for _ in 0..<5000 {
            samples.append(String(format: "%04d-%02d-%02dT%02d:%02d:%02d", Int.random(in: 1600...2200, using: &rng),
                                  Int.random(in: 1...12, using: &rng), Int.random(in: 1...31, using: &rng),
                                  Int.random(in: 0...23, using: &rng), Int.random(in: 0...59, using: &rng),
                                  Int.random(in: 0...59, using: &rng)))
        }
        // the speed-up stays in use: the worker's usual form never reaches the formatter
        XCTAssertNotNil(DateParsing.fastWall("2024-05-06T07:08:09"))
        for s in samples {
            XCTAssertEqual(DateParsing.wallClock(s), f.date(from: s), s)
            XCTAssertEqual(DateParsing.wallClock(s + ".123Z"), f.date(from: s), s)
        }
    }
}
