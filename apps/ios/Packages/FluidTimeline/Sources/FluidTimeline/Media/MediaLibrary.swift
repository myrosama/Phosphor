#if canImport(UIKit)
import AVFoundation
import UIKit

/// A photo or video as the timeline sees it.
public struct MediaItem: Identifiable, Hashable, Sendable {
    public var id: String
    public var creationDate: Date?
    public var pixelSize: CGSize
    /// Nil for photos.
    public var duration: TimeInterval?
    public var isFavorite: Bool
    public var filename: String?
    /// An SF Symbol shown in the tile's top corner (outside the overview), e.g. a backup state.
    public var badgeSymbol: String?
    /// A Live Photo: it moves briefly on arriving in the viewer and plays fully while held (`livePhotoMotion`).
    public var isLivePhoto: Bool
    /// Changes when the picture does (an edit, here or elsewhere): the grid's square of the old one is never drawn.
    public var pictureVersion: String?

    public init(id: String, creationDate: Date?, pixelSize: CGSize, duration: TimeInterval? = nil,
                isFavorite: Bool = false, filename: String? = nil, badgeSymbol: String? = nil, isLivePhoto: Bool = false,
                pictureVersion: String? = nil) {
        self.id = id
        self.creationDate = creationDate
        self.pixelSize = pixelSize
        self.duration = duration
        self.isFavorite = isFavorite
        self.filename = filename
        self.badgeSymbol = badgeSymbol
        self.isLivePhoto = isLivePhoto
        self.pictureVersion = pictureVersion
    }

    public var aspectRatio: CGFloat {
        pixelSize.width > 0 && pixelSize.height > 0 ? pixelSize.width / pixelSize.height : 1
    }

    public var isVideo: Bool { duration != nil }
}

/// The first item of a calendar month.
public struct MonthSection: Hashable, Sendable {
    public var date: Date
    public var firstIndex: Int

    public init(date: Date, firstIndex: Int) {
        self.date = date
        self.firstIndex = firstIndex
    }
}

/// Work that can be abandoned when a tile scrolls away.
public protocol MediaRequest: Sendable {
    func cancel()
    /// False when the library declined the request (nothing will arrive): no loading indicator for it.
    var isPending: Bool { get }
}

public extension MediaRequest {
    var isPending: Bool { true }
}

public enum MediaImageKind: Hashable, Sendable {
    /// A picture covering a square with sides of this many pixels.
    case thumbnail(pixels: Int)
    /// The whole picture, no larger than this many pixels on its long edge.
    case full(maxPixels: Int)
    /// The original at full resolution. `zoomed`: the photo was zoomed into, so it is wanted now; otherwise it is an
    /// upgrade after a moment on the photo, which a library may skip (e.g. on mobile data).
    case original(zoomed: Bool)
}

/// Where the timeline gets its photos. Items are ordered oldest to newest.
@MainActor
public protocol MediaLibrary: AnyObject {
    var count: Int { get }
    /// Called after the contents change.
    var onChange: (() -> Void)? { get set }

    func item(at index: Int) -> MediaItem

    /// Where an item is now, so a reload keeps the photo being looked at in place even when items
    /// were inserted before it. Nil when it is gone (or the library cannot tell).
    func index(of id: String) -> Int?

    /// Loads an image. The handler may run several times as better versions arrive, always on
    /// the main actor and never before this method returns.
    func requestImage(at index: Int, kind: MediaImageKind,
                      handler: @escaping @MainActor (_ image: CGImage, _ isFinal: Bool) -> Void) -> any MediaRequest

    /// The first item of every month, in order.
    func monthSections() async -> [MonthSection]

    func setFavorite(_ favorite: Bool, at index: Int) async throws

    /// Hints at what is about to be shown.
    func prepareThumbnails(for indices: Range<Int>, pixels: Int)

    /// Presents playback for a video. Ignored by libraries without video.
    func play(at index: Int, from presenter: UIViewController)

    /// A video for the viewer's own native player, inside its page. Nil: the page's play button calls `play(at:from:)`.
    func playerItem(at index: Int) async -> AVPlayerItem?

    /// The viewer started (true) or stopped (false) playing a video, e.g. to set the audio session.
    func videoPlaybackChanged(_ playing: Bool)

    /// A Live Photo's motion clip. Nil: it stays a still.
    func livePhotoMotion(at index: Int) async -> AVPlayerItem?

    /// The photo the viewer shows now, told before its page and its neighbours ask for pictures: a library may serve
    /// the neighbours after it.
    func viewerFocusChanged(to index: Int)

    /// What the info panel shows beyond the item (D6): file, camera, exposure, place. Asked when the panel opens.
    func details(at index: Int) async -> MediaDetails?
}

/// The info panel's facts about a photo, as Photos shows them. Nil fields are shown as missing.
public struct MediaDetails: Sendable {
    public var fileName: String?
    /// "JPEG", "HEIC", "MOV"…
    public var format: String?
    public var camera: String?
    public var lens: String?
    public var fileSize: Int64?
    /// The original's pixels (the item's `pixelSize` may only carry the proportions).
    public var pixelSize: CGSize?
    public var iso: Double?
    public var focalLength: Double?
    public var exposureBias: Double?
    public var aperture: Double?
    /// "1/120"
    public var shutter: String?
    public var latitude: Double?
    public var longitude: Double?
    public var place: String?

    public init(fileName: String? = nil, format: String? = nil, camera: String? = nil, lens: String? = nil,
                fileSize: Int64? = nil, pixelSize: CGSize? = nil, iso: Double? = nil, focalLength: Double? = nil, exposureBias: Double? = nil,
                aperture: Double? = nil, shutter: String? = nil, latitude: Double? = nil, longitude: Double? = nil,
                place: String? = nil) {
        self.fileName = fileName; self.format = format; self.camera = camera; self.lens = lens; self.fileSize = fileSize; self.pixelSize = pixelSize
        self.iso = iso; self.focalLength = focalLength; self.exposureBias = exposureBias; self.aperture = aperture
        self.shutter = shutter; self.latitude = latitude; self.longitude = longitude; self.place = place
    }
}

public extension MediaLibrary {
    func index(of id: String) -> Int? { nil }
    func prepareThumbnails(for indices: Range<Int>, pixels: Int) {}
    func play(at index: Int, from presenter: UIViewController) {}
    func playerItem(at index: Int) async -> AVPlayerItem? { nil }
    func videoPlaybackChanged(_ playing: Bool) {}
    func livePhotoMotion(at index: Int) async -> AVPlayerItem? { nil }
    func viewerFocusChanged(to index: Int) {}
    func details(at index: Int) async -> MediaDetails? { nil }
}

/// Groups dates into months. Expects dates in ascending order.
public func monthSections(of dates: some Sequence<Date?>, calendar: Calendar = .current) -> [MonthSection] {
    var sections: [MonthSection] = []
    // Walking month intervals is far cheaper than computing components for every photo.
    var current: DateInterval?
    for (index, date) in dates.enumerated() {
        guard let date else { continue }
        if let current, date >= current.start, date < current.end { continue }
        guard let month = calendar.dateInterval(of: .month, for: date) else { continue }
        if let current, month.start <= current.start { continue }
        current = month
        sections.append(MonthSection(date: month.start, firstIndex: index))
    }
    return sections
}
#endif
