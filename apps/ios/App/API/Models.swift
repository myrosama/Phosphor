import Foundation

// MARK: - Server-Antworten (Immich v3.3.5, siehe API-NOTIZEN.md)

struct TimeBucket: Decodable, Hashable, Identifiable, Sendable {
    let timeBucket: String          // "2024-12-01" (Monatsanfang)
    let count: Int
    var id: String { timeBucket }

    /// Monatsanfang als Datum (Kalender in UTC = „Wanduhrzeit“, siehe Asset.date).
    var monthDate: Date { DateParsing.day(timeBucket) ?? .distantPast }
}

/// Spaltenformat von GET /timeline/bucket: jedes Feld ist ein Array, Index i = Asset i.
/// A video's length in ms. The worker sends a number, but older rows still carry Immich's "H:MM:SS.mmm" text: a
/// strict `[Int?]` let one such row blank its whole month (2026-11-26: 14 rows hid 880 photos on the test account).
/// Parses "0:00:05.500" and "5000"; other text is nil.
struct Millis: Decodable {
    let value: Int?
    init(_ value: Int?) { self.value = value }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = nil }
        else if let i = try? c.decode(Int.self) { value = i }
        else if let x = try? c.decode(Double.self) { value = Self.whole(x) }
        else if let s = try? c.decode(String.self) { value = Self.parse(s) }
        else { value = nil }
    }
    static func parse(_ s: String) -> Int? {
        guard !s.contains("-") else { return nil }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 { return Int(s) }
        let nums = parts.compactMap { Double($0) }
        guard nums.count == parts.count else { return nil }
        return whole(nums.reduce(0) { $0 * 60 + $1 } * 1000)
    }
    private static func whole(_ x: Double) -> Int? { x.isFinite && abs(x) < 1e15 ? Int(x) : nil }
}

struct BucketColumns: Decodable {
    let id: [String]
    let isImage: [Bool]
    let isFavorite: [Bool]
    let fileCreatedAt: [String]          // UTC, ohne "Z"
    let localOffsetHours: [Double?]?     // + Offset = Ortszeit der Aufnahme
    let ratio: [Double?]
    let duration: [Millis]?              // Millisekunden, nur Videos
    let livePhotoVideoId: [String?]
    let city: [String?]?
    let country: [String?]?
    let thumbhash: [String?]?
    let createdAt: [String]?             // Upload-Zeitpunkt (für „Nach zuletzt hinzugefügt“)
    let ownerId: [String]?
    let visibility: [String?]?           // "timeline" | "archive" (Ausgeblendet) | …

    /// nil when a column's length differs from `id`'s (a worker bug must not crash the app on every launch).
    func assets() -> [Asset]? {
        let n = id.count
        let required: [Int] = [isImage.count, isFavorite.count, fileCreatedAt.count, ratio.count, livePhotoVideoId.count]
        let optional: [Int?] = [localOffsetHours?.count, duration?.count, city?.count, country?.count,
                                thumbhash?.count, createdAt?.count, ownerId?.count, visibility?.count]
        guard required.allSatisfy({ $0 == n }), optional.allSatisfy({ $0 == nil || $0 == n }) else { return nil }
        return id.indices.map { i in
            Asset.timeline(id: id[i], isImage: isImage[i], isFavorite: isFavorite[i], fileCreatedAt: fileCreatedAt[i],
                           localOffsetHours: localOffsetHours?[i] ?? nil, ratio: ratio[i], durationMs: duration?[i].value,
                           livePhotoVideoId: livePhotoVideoId[i], city: city?[i] ?? nil, country: country?[i] ?? nil,
                           thumbhash: thumbhash?[i] ?? nil, createdAt: createdAt?[i], ownerId: ownerId?[i],
                           visibility: visibility?[i] ?? nil)
        }
    }
}

extension Asset {
    /// One timeline row as the grid shows it — from the worker's month columns or the core's library index (I6),
    /// read the same way either way.
    nonisolated static func timeline(id: String, isImage: Bool, isFavorite: Bool, fileCreatedAt: String,
                                     localOffsetHours: Double?, ratio: Double?, durationMs: Int?, livePhotoVideoId: String?,
                                     city: String?, country: String?, thumbhash: String?, createdAt: String?, ownerId: String?,
                                     visibility: String?) -> Asset {
        ImageCache.shared.setHash(id, thumbhash, video: !isImage)
        let utc = DateParsing.wallClock(fileCreatedAt) ?? .distantPast
        return Asset(id: id,
                     isImage: isImage,
                     isFavorite: isFavorite,
                     date: utc.addingTimeInterval((localOffsetHours ?? 0) * 3600),
                     ratio: ratio ?? 1,
                     durationMs: durationMs,
                     livePhotoVideoId: livePhotoVideoId,
                     city: city,
                     country: country,
                     addedAt: createdAt.flatMap { DateParsing.wallClock($0) },
                     ownerId: ownerId,
                     isHidden: visibility.map { $0 != "timeline" } ?? false)
    }
}

extension LibraryAsset {
    var asset: Asset {
        .timeline(id: id, isImage: isImage, isFavorite: isFavorite, fileCreatedAt: fileCreatedAt,
                  localOffsetHours: localOffsetHours, ratio: ratio, durationMs: durationMs.map { Int($0) },
                  livePhotoVideoId: livePhotoVideoId, city: city, country: country, thumbhash: thumbhash,
                  createdAt: createdAt, ownerId: ownerId, visibility: visibility)
    }
}

/// Ein Foto/Video. `date` ist die lokale Aufnahme-Uhrzeit („Wanduhr“), als UTC gespeichert
/// und immer mit `Calendar.wall` / UTC-Formattern angezeigt → Tage kippen nie um Mitternacht.
struct Asset: Identifiable, Hashable, Sendable, Codable {
    let id: String
    let isImage: Bool
    var isFavorite: Bool
    let date: Date
    let ratio: Double
    let durationMs: Int?
    let livePhotoVideoId: String?
    let city: String?
    let country: String?
    var addedAt: Date? = nil
    var ownerId: String? = nil
    var isHidden = false             // liegt in „Ausgeblendet“ (Immich „archive“; „hidden“ sind Live-Videoteile)
    var trashedAt: Date? = nil       // liegt in „Zuletzt gelöscht“ (seit ungefähr)

    var isVideo: Bool { !isImage }
    var isLivePhoto: Bool { livePhotoVideoId != nil }
}

extension AssetDTO {
    /// Aufnahmezeit mit der Zeitzone des Originals, z. B. 2026-07-15T15:30:00+02:00 – für PUT dateTimeOriginal.
    /// Versatz = `localDateTime` (Ortszeit mit falschem „Z“) − `fileCreatedAt` (echte UTC-Zeit); beide liefert Immich immer.
    var captureTimeWithZone: String? {
        func parse(_ s: String) -> Date? {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]; return f.date(from: s)
        }
        guard let ls = localDateTime, let local = parse(ls), let utc = parse(fileCreatedAt) else { return nil }
        let offset = Int((local.timeIntervalSince(utc) / 60).rounded()) * 60
        guard abs(offset) <= 14 * 3600, let tz = TimeZone(secondsFromGMT: offset) else { return nil }
        let f = ISO8601DateFormatter(); f.timeZone = tz; f.formatOptions = [.withInternetDateTime]
        return f.string(from: utc)
    }
}

/// Vollständiges Asset (GET /assets/{id}, Suche, Rückblicke, Alben).
struct AssetDTO: Decodable {
    let id: String
    let type: String                 // IMAGE | VIDEO
    let isFavorite: Bool
    let localDateTime: String?       // Ortszeit der Aufnahme (mit falschem "Z")
    let fileCreatedAt: String
    let duration: Millis?               // Millisekunden (v3), null bei Fotos
    let livePhotoVideoId: String?
    let originalFileName: String?
    let originalMimeType: String?
    let exifInfo: ExifDTO?
    let createdAt: String?
    let ownerId: String?
    let isEdited: Bool?
    let description: String?
    let thumbhash: String?           // ändert sich, sobald der Server neue Vorschauen gerechnet hat
    let width: Double?               // nach Bearbeitung (Zuschnitt/Drehung) aktuell, EXIF nicht
    let height: Double?
    let stack: StackDTO?
    let visibility: String?          // timeline | hidden | archive | locked
    let isTrashed: Bool?
    let updatedAt: String?           // bei Gelöschtem ≈ Zeitpunkt des Löschens (eigenes Feld gibt die API nicht her)
    struct StackDTO: Decodable { let id: String; let primaryAssetId: String?; let assetCount: Int? }

    struct ExifDTO: Decodable {
        let city: String?
        let country: String?
        let state: String?
        let make: String?
        let model: String?
        let exifImageWidth: Double?
        let exifImageHeight: Double?
        let fileSizeInByte: Int?
        let latitude: Double?
        let longitude: Double?
        let fNumber: Double?
        let focalLength: Double?
        let iso: Double?
        let exposureTime: String?
        let lensModel: String?
        let description: String?
        var dateTimeOriginal: String? = nil   // mit Zeitzone, z. B. 2026-07-15T15:30:00+02:00
        var timeZone: String? = nil           // z. B. „UTC-8“ oder „Europe/Berlin“; nil = keine bekannt
    }

    var asset: Asset {
        ImageCache.shared.setHash(id, thumbhash, video: type != "IMAGE")
        let w = width ?? exifInfo?.exifImageWidth ?? 0, h = height ?? exifInfo?.exifImageHeight ?? 0
        return Asset(id: id, isImage: type == "IMAGE", isFavorite: isFavorite,
                     date: DateParsing.wallClock(localDateTime ?? fileCreatedAt) ?? .distantPast,
                     ratio: (w > 0 && h > 0) ? w / h : 1,
                     durationMs: (duration?.value ?? 0) > 0 ? duration?.value : nil,
                     livePhotoVideoId: livePhotoVideoId,
                     city: exifInfo?.city, country: exifInfo?.country,
                     addedAt: createdAt.flatMap(DateParsing.wallClock), ownerId: ownerId,
                     isHidden: visibility == "archive",
                     trashedAt: isTrashed == true ? (updatedAt.flatMap(DateParsing.wallClock) ?? Date()) : nil)
    }
}

struct AlbumDTO: Decodable, Identifiable, Hashable {
    let id: String
    let albumName: String
    let albumThumbnailAssetId: String?
    let assetCount: Int
    var order: String? = nil          // asc | desc (Sortierung im Album, vom Server gespeichert)
    var createdAt: String? = nil
    var updatedAt: String? = nil
    var endDate: String? = nil        // neuestes Foto im Album
    var shared: Bool? = nil           // mit anderen geteilt (dann gibt es Kommentare/Likes)
}

struct MapMarkerDTO: Decodable, Identifiable {
    let id: String
    let lat: Double
    let lon: Double
    let city: String?
    let country: String?
}

struct UserDTO: Decodable {
    let id: String
    let name: String
    let email: String
}

// MARK: - Datum

enum DateParsing {
    static let utc = TimeZone(identifier: "UTC")!

    /// "2024-12-17T10:10:00" oder "...000Z" → Datum, als Wanduhrzeit in UTC interpretiert.
    private static let isoWall: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = utc
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    static func wallClock(_ s: String) -> Date? {
        var str = s
        if let z = str.firstIndex(where: { $0 == "Z" || $0 == "+" }) { str = String(str[..<z]) }
        if let dot = str.firstIndex(of: ".") { str = String(str[..<dot]) }
        return fastWall(str) ?? isoWall.date(from: str)
    }

    /// "yyyy-MM-ddTHH:mm:ss" read by hand: the shared formatter is slow and locks, so months read in parallel queued
    /// on it (6 s for 50,000 items, K2 Gate 2). Anything else, and years before 1600 (Julian dates), go to the formatter.
    static func fastWall(_ s: String) -> Date? {
        let b = Array(s.utf8)
        guard b.count == 19, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58 else { return nil }
        func num(_ from: Int, _ len: Int) -> Int? {
            var n = 0
            for c in b[from..<from + len] { guard c >= 48, c <= 57 else { return nil }; n = n * 10 + Int(c - 48) }
            return n
        }
        guard let y = num(0, 4), let m = num(5, 2), let d = num(8, 2), let h = num(11, 2), let mi = num(14, 2),
              let sec = num(17, 2), y >= 1600, (1...12).contains(m), h < 24, mi < 60, sec < 60 else { return nil }
        let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
        let monthDays = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1]
        guard (1...monthDays).contains(d) else { return nil }
        // days since 1970-01-01 (H. Hinnant's days_from_civil; y >= 1600, so no negative eras)
        let yy = m <= 2 ? y - 1 : y
        let era = yy / 400, yoe = yy - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        return Date(timeIntervalSince1970: TimeInterval(days * 86_400 + h * 3600 + mi * 60 + sec))
    }

    /// Called for every tile of a month not loaded yet: one formatter (parsing is thread-safe), not one per call.
    static func day(_ s: String) -> Date? { dayFormatter.date(from: String(s.prefix(10))) }
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = utc
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

}

extension Calendar {
    /// Kalender für Wanduhr-Daten (siehe Asset.date).
    static let wall: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = DateParsing.utc
        c.locale = .autoupdatingCurrent
        return c
    }()
}

enum Fmt {
    /// "0 KB", never "Zero KB" (`ByteCountFormatter`'s default; the operator, 2026-12-13).
    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter(); f.countStyle = .file; f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }

    private static func make(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = DateParsing.utc
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }
    static let dayMonthYear = make("d MMM yyyy")      // 2. Nov. 2026
    static let monthYear = make("MMMM yyyy")          // November 2026
    static let monthShortYear = make("MMM yyyy")      // Okt. 2026 (Kapsel der Monats-Zoomstufe)
    static let dayMonthYearShort = make("d MMM yyyy") // 7. Okt. 2026 (5-Spalten-Stufe)
    static let weekdayDay = make("EEEE, d. MMMM")     // Montag, 2. November
    static let time = make("HH:mm")
    static let weekday = make("EEEE")
    static let dayMonthYearUpper = make("d MMM yyyy")
    static let dayLongMonthYear = make("d MMMM yyyy")              // 26. August 2019
    static let fullDate = make("EEEE d MMMM yyyy")                 // Montag, 26. August 2019
    /// Montag, 26. August 2019 um 17:40 / Monday, 26 August 2019 at 17:40 – das Bindewort liefert das System
    static let fullDateTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = DateParsing.utc
        f.dateStyle = .full; f.timeStyle = .short
        return f
    }()

    /// Wie Fotos: „Heute“, „Gestern“, innerhalb einer Woche der Wochentag, sonst `fallback` (Wanduhr-Datum, siehe Asset.date).
    static func relativeDay(_ d: Date, fallback: DateFormatter = dayLongMonthYear) -> String {
        let today = Calendar.wall.startOfDay(for: Date().addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT())))
        let diff = Calendar.wall.dateComponents([.day], from: Calendar.wall.startOfDay(for: d), to: today).day ?? 99
        switch diff {
        case 0: return String(localized: "Heute")
        case 1: return String(localized: "Gestern")
        case 2..<7: return weekday.string(from: d)
        default: return fallback.string(from: d)
        }
    }

    static func duration(_ ms: Int?) -> String {
        guard let ms else { return "" }
        let s = ms / 1000
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
