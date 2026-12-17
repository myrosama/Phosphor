import AVKit
import FluidTimeline
import ImageIO
import Photos
import UniformTypeIdentifiers
import SwiftUI

/// Photos as FluidTimeline sees them (K8): the whole library (the store's grid, oldest first, phone photos merged in
/// by date, D48), or a fixed list (search results, an album). Pictures come through `ImageCache` (the core's media
/// server, PhotoKit for phone photos), so nothing here fetches.
@MainActor
final class CoreMediaLibrary: MediaLibrary {
    var onChange: (() -> Void)?
    /// Tiles whose backup mark changed: the screen refreshes just those (`TimelineView.reloadItems`).
    var onMarksChanged: ((Set<Int>) -> Void)?

    let timeline: TimelineStore
    private(set) var cells: [GridItemRef] = []
    private var index: [String: Int] = [:]
    private var builtVersion = -1
    /// Phone photos whose upload just finished, by their cloud id: they show "backed up" for a moment, then nothing.
    private var justBackedUp: [String: Date] = [:]
    /// The phone photo each just-backed-up cloud photo came from: its picture stands in until the cloud's arrives.
    private var twin: [String: String] = [:]
    private var lastBadges: [String: LocalPending.Badge] = [:]
    private var prefetch: Task<Void, Never>?
    /// Phone photos as Photos draws them: a quick first image, then the sharp one (R2).
    private let phone = PhotoKitImages()
    /// The phone photos PhotoKit keeps ready for the grid (identifiers), at `warmPixels`.
    private var warm: Set<String> = []
    private var warmPixels = 0

    /// nil: the whole library, following the store.
    private var fixed: [Asset]?

    /// A cloud photo's picture changed (an edit elsewhere, a first ThumbHash): the grid's square of it is made again.
    /// Once for the app, not per library.
    private static let watchPictures: Void = {
        NotificationCenter.default.addObserver(forName: .thumbChanged, object: nil, queue: .main) { note in
            guard let id = note.object as? String else { return }
            MainActor.assumeIsolated { TimelineView.pictureChanged(id) }
        }
    }()

    init(timeline: TimelineStore, assets: [Asset]? = nil) {
        self.timeline = timeline
        // a fixed list starts empty and takes its photos through `show` (which skips a list it already has)
        fixed = assets.map { _ in [] }
        if let assets { show(assets) } else { rebuild(); observe() }
        _ = Self.watchPictures
        NotificationCenter.default.addObserver(forName: .localBadgesChanged, object: nil, queue: .main) { [weak self] note in
            let id = note.userInfo?["id"] as? String
            MainActor.assumeIsolated { self?.badgesChanged(id) }
        }
    }

    var count: Int { cells.count }

    func asset(at i: Int) -> Asset? {
        guard cells.indices.contains(i), case .asset(let a, _) = cells[i] else { return nil }
        return a
    }

    func item(at i: Int) -> MediaItem {
        guard cells.indices.contains(i) else { return MediaItem(id: "", creationDate: nil, pixelSize: CGSize(width: 1, height: 1)) }
        switch cells[i] {
        case .asset(let a, _):
            // the ratio comes from the server: a hostile one must not reach UIKit's geometry
            let ratio = a.ratio.isFinite ? min(max(a.ratio, 0.05), 20) : 1
            return MediaItem(id: a.id, creationDate: a.date.wallClockHere, pixelSize: CGSize(width: 1000 * ratio, height: 1000),
                      duration: a.durationMs.map { Double($0) / 1000 }, isFavorite: a.isFavorite, badgeSymbol: mark(a.id),
                      isLivePhoto: a.isImage && a.isLivePhoto, pictureVersion: pictureVersion(a.id))
        case .placeholder(let b, let n):
            return MediaItem(id: "\(b)#\(n)", creationDate: TimeBucket(timeBucket: b, count: 0).monthDate.wallClockHere,
                             pixelSize: CGSize(width: 1, height: 1))
        }
    }

    /// A phone photo whose upload just landed is now its cloud copy: the viewer and the grid stay on it.
    func index(of id: String) -> Int? {
        if let i = index[id] { return i }
        guard id.hasPrefix(LocalPending.prefix) else { return nil }
        return Self.cloudID(ofLocal: id).flatMap { index[$0] }
    }

    // MARK: Contents

    /// Hidden, deleted or taken out of an album here: gone from a fixed list at once (the library follows the store).
    func remove(_ ids: Set<String>) {
        guard let fixed else { return }
        show(fixed.filter { !ids.contains($0.id) })
    }

    /// A fixed list, oldest first (only for a library made with one).
    func show(_ assets: [Asset]) {
        guard fixed != nil, assets != fixed else { return }
        fixed = assets
        cells = assets.map { .asset($0, bucket: "") }
        index = Dictionary(assets.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        onChange?()
    }

    private func observe() {
        withObservationTracking { _ = timeline.version } onChange: { [weak self] in
            Task { @MainActor in self?.rebuild(); self?.observe() }
        }
    }

    private func rebuild() {
        guard timeline.version != builtVersion else { return }
        builtVersion = timeline.version
        let previous = Set(index.keys)
        cells = timeline.gridCells
        index = timeline.gridIndex
        // a phone photo that left the grid because its cloud copy arrived: that copy shows "backed up" for a moment
        for lid in previous where lid.hasPrefix(LocalPending.prefix) && index[lid] == nil {
            guard let remote = Self.cloudID(ofLocal: lid), index[remote] != nil else { continue }
            justBackedUp[remote] = Date(); twin[remote] = lid
        }
        scheduleFade()
        let start = Date()
        onChange?()
        PerfLog.slow("grid reload after a library change", since: start)
    }

    /// The cloud photo a phone photo became: its edited version where there is one (the library shows that one).
    static func cloudID(ofLocal id: String) -> String? {
        let lid = String(id.dropFirst(LocalPending.prefix.count))
        return BackupEngine.shared.editedID(forLocal: lid) ?? BackupEngine.shared.remoteID(forLocal: lid)
    }

    /// D48's marks: not backed up, uploading, backed up (then gone after a few seconds). Cloud photos carry none.
    /// What the grid's square of a photo is made from: a phone photo's modification date, a cloud photo's ThumbHash
    /// and edit stamp. A new one means a new square, so an edit (here or elsewhere) never shows the old picture.
    private func pictureVersion(_ id: String) -> String? {
        if id.hasPrefix(LocalPending.prefix) {
            let lid = String(id.dropFirst(LocalPending.prefix.count))
            return LocalPending.shared.phoneAssets[lid]?.modificationDate.map { String(Int($0.timeIntervalSince1970)) }
        }
        // a cloud photo drawn from its phone copy changes with either (an edit in Apple Photos keeps the cloud's hash)
        let cloud = ImageCache.shared.version(id)
        guard let lid = LocalPending.shared.phoneCopies[id],
              let date = LocalPending.shared.phoneAssets[lid]?.modificationDate else { return cloud }
        return (cloud ?? "") + "@" + String(Int(date.timeIntervalSince1970))
    }

    private func mark(_ id: String) -> String? {
        if id.hasPrefix(LocalPending.prefix) {
            switch LocalPending.shared.badges[id] {
            case .uploading: return "arrow.up.circle"
            case .processing: return "checkmark.icloud"
            case .waiting: return "icloud.slash"
            // not in the library's list (a phone album shows every photo): no mark only with its cloud copy in the
            // library (the engine's record alone outlives a delete on the website)
            case nil:
                return Self.cloudID(ofLocal: id).flatMap { timeline.gridIndex[$0] } == nil ? "icloud.slash" : nil
            }
        }
        return justBackedUp[id] != nil ? "checkmark.icloud" : nil
    }

    /// `id`: just this tile changed (an upload started); nil: compare every mark.
    private func badgesChanged(_ id: String?) {
        let now = LocalPending.shared.badges
        if let id {
            lastBadges[id] = now[id]
            if let i = index[id] { onMarksChanged?([i]) }
            return
        }
        let changed = Set(now.keys).union(lastBadges.keys).filter { now[$0] != lastBadges[$0] }
        lastBadges = now
        onMarksChanged?(Set(changed.compactMap { index[$0] }))
    }

    private var fading: Task<Void, Never>?
    private func scheduleFade() {
        guard fading == nil, !justBackedUp.isEmpty else { return }
        fading = Task { [weak self] in
            while let self, !self.justBackedUp.isEmpty {
                try? await Task.sleep(for: .seconds(1))
                let old = self.justBackedUp.filter { Date().timeIntervalSince($0.value) > 4 }.map(\.key)
                for id in old { self.justBackedUp[id] = nil; self.twin[id] = nil }
                self.onMarksChanged?(Set(old.compactMap { self.index[$0] }))
            }
            self?.fading = nil
        }
    }

    // MARK: Pictures

    func requestImage(at i: Int, kind: MediaImageKind,
                      handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        guard let a = asset(at: i) else { return Request(task: nil) }
        let id = a.id
        let size = Self.size(for: kind)
        var handler = handler
        if case .full = kind, id == viewerFocus {
            // how long the photo opened takes to be sharp (the operator: "terrible for opening local photos")
            let start = Date(), from = id.hasPrefix(LocalPending.prefix) || LocalPending.shared.phoneCopies[id] != nil ? "phone" : "cloud"
            let inner = handler
            var logged = false
            handler = { cg, final in
                if final, !logged {
                    logged = true
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    PerfLog.mark("open: \(from) picture \(cg.width)×\(cg.height) after \(ms) ms")
                    defer { Insights.record("open", screen: "viewer", code: from, value: Double(ms)) }   // after the picture
                }
                inner(cg, final)
            }
        }
        // R12: a photo on this iPhone is drawn from it, also when it is in the cloud too. The original is capped like
        // the cloud's (D44: 4,096 px).
        // shortcut: a phone copy deleted since the last scan draws nothing until the next scan (PhotoKit's change
        // notice runs one within a second); fall back to the cloud per request if that shows up as blank tiles.
        let onPhone = id.hasPrefix(LocalPending.prefix)
        if let lid = onPhone ? String(id.dropFirst(LocalPending.prefix.count)) : LocalPending.shared.phoneCopies[id] {
            let tile = size == .thumbnail
            let want: MediaImageKind = if case .original = kind { .full(maxPixels: 4096) } else { kind }
            let drawn: @MainActor (CGImage, Bool) -> Void = { cg, final in
                // kept for the moment its upload lands: the cloud copy's tile shows it until its own arrives (`twin`)
                if final, tile { ImageCache.shared.set("\(id)-thumbnail", UIImage(cgImage: cg)) }
                handler(cg, final)
            }
            // Kept in iCloud only (Optimize iPhone Storage): a photo that is in our cloud too comes from there (its
            // preview is at hand at once; PhotoKit's download took 10 s and more); a phone-only one PhotoKit downloads.
            let request = Fallback()
            var inCloud: (@MainActor () -> Void)?
            if !onPhone, !tile {
                inCloud = { @MainActor [weak self] in
                    guard let self, !request.isCancelled else { return }
                    request.second = cloudRequest(id, kind: kind, size: size, handler: handler)
                }
            }
            // by the scan's own PhotoKit object; by id only until the first scan of a launch is in
            request.first = if let asset = LocalPending.shared.phoneAssets[lid] { phone.request(asset, kind: want, inCloud: inCloud, handler: drawn) }
                else { phone.request(localIdentifier: lid, kind: want, inCloud: inCloud, handler: drawn) }
            return request
        }
        return cloudRequest(id, kind: kind, size: size, handler: handler)
    }

    // MARK: Details (the info panel, D6)

    func details(at i: Int) async -> MediaDetails? {
        guard let a = asset(at: i) else { return nil }
        if a.id.hasPrefix(LocalPending.prefix) { return await Self.phoneDetails(String(a.id.dropFirst(LocalPending.prefix.count))) }
        guard let dto = try? await ImmichClient.shared.asset(a.id) else { return nil }
        let e = dto.exifInfo
        let format = dto.originalMimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
            ?? dto.originalFileName.map { ($0 as NSString).pathExtension }
        let place = [e?.city, e?.country].compactMap { $0 }.joined(separator: ", ")
        let w = dto.width ?? e?.exifImageWidth, h = dto.height ?? e?.exifImageHeight
        return MediaDetails(fileName: dto.originalFileName, format: format?.uppercased(), camera: Self.camera(e?.make, e?.model),
                            lens: e?.lensModel, fileSize: e?.fileSizeInByte.map(Int64.init),
                            pixelSize: w.flatMap { w in h.map { CGSize(width: w, height: $0) } }, iso: e?.iso, focalLength: e?.focalLength,
                            aperture: e?.fNumber, shutter: e?.exposureTime, latitude: e?.latitude, longitude: e?.longitude,
                            place: place.isEmpty ? nil : place)
    }

    /// As Photos names it: an iPhone by its model alone, else the make and the model.
    nonisolated static func camera(_ make: String?, _ model: String?) -> String? {
        guard let model, !model.isEmpty else { return make }
        guard let make, !make.isEmpty, make != "Apple", !model.lowercased().hasPrefix(make.lowercased()) else { return model }
        return "\(make) \(model)"
    }

    /// "1/120" for an exposure in seconds; nil for a value no camera writes (0, negative, infinite: the file's say).
    nonisolated static func shutter(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0, seconds < 100_000, 1 / seconds < 1_000_000 else { return nil }
        return seconds < 1 ? "1/\(Int((1 / seconds).rounded()))" : String(format: "%g", seconds)
    }

    /// A phone-only photo: PhotoKit's facts, and the camera and exposure from the file's header when the file is on
    /// the phone (no iCloud download for a panel).
    private static func phoneDetails(_ lid: String) async -> MediaDetails? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: nil).firstObject else { return nil }
        let resource = PHAssetResource.assetResources(for: asset).first { [.photo, .video, .fullSizePhoto].contains($0.type) }
        var d = MediaDetails(fileName: resource?.originalFilename,
                             format: resource.flatMap { UTType($0.uniformTypeIdentifier)?.preferredFilenameExtension?.uppercased() },
                             // shortcut: PhotoKit has no public file size; the private key is asked for only where it exists
                             fileSize: resource.flatMap { $0.responds(to: NSSelectorFromString("fileSize")) ? ($0.value(forKey: "fileSize") as? NSNumber)?.int64Value : nil },
                             pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight),
                             latitude: asset.location?.coordinate.latitude, longitude: asset.location?.coordinate.longitude)
        guard asset.mediaType == .image else { return d }
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = false
        let url: URL? = await withCheckedContinuation { c in
            // PhotoKit calls this on its own serial queue: @Sendable, or Swift ties it to the main actor and traps (44c592e)
            asset.requestContentEditingInput(with: options) { @Sendable input, _ in c.resume(returning: input?.fullSizeImageURL) }
        }
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return d }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        d.camera = camera(tiff[kCGImagePropertyTIFFMake] as? String, tiff[kCGImagePropertyTIFFModel] as? String)
        d.lens = exif[kCGImagePropertyExifLensModel] as? String
        d.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first
        d.focalLength = exif[kCGImagePropertyExifFocalLength] as? Double
        d.exposureBias = exif[kCGImagePropertyExifExposureBiasValue] as? Double
        d.aperture = exif[kCGImagePropertyExifFNumber] as? Double
        d.shutter = (exif[kCGImagePropertyExifExposureTime] as? Double).flatMap(shutter)
        return d
    }

    /// The phone's picture first; the cloud's when the phone has it in iCloud only. Main thread only.
    private final class Fallback: MediaRequest, @unchecked Sendable {
        var first: (any MediaRequest)?
        var second: (any MediaRequest)?
        private(set) var isCancelled = false
        func cancel() { isCancelled = true; first?.cancel(); second?.cancel() }
    }

    private func cloudRequest(_ id: String, kind: MediaImageKind, size: ImmichClient.Size,
                              handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        if case .original(let zoomed) = kind { return original(id, zoomed: zoomed, handler: handler) }
        if case .thumbnail(let p) = kind, p <= 96 { return miniRequest(id, handler: handler) }
        // the viewer's neighbours come after the photo on screen (the core's `next` class, as the old app's prefetch)
        let next: Bool = if case .full = kind { viewerFocus.map { $0 != id } ?? false } else { false }
        let cache = ImageCache.shared
        let task = Task { @MainActor in
            await Task.yield()   // the handler never runs before this method returns
            if let img = cache.get("\(id)-\(size.rawValue)")?.cgImage { return handler(img, true) }
            // what is on hand first: the phone's own copy of a photo just backed up, a tile's small copy in memory.
            // A grid tile needs no blur (the GPU base shows the photo's square under it); the viewer gets the
            // ThumbHash, decoded off the main thread (a 15 -> 5 zoom spent 280 of 330 ms decoding them, 2026-12-13)
            var stand = twin[id].flatMap { cache.get("\($0)-\(ImmichClient.Size.thumbnail.rawValue)") }
            if stand == nil, case .thumbnail = kind { stand = cache.mini(id) }
            if stand == nil, case .full = kind { stand = await Task.detached(priority: .userInitiated) { cache.placeholder(id) }.value }
            guard !Task.isCancelled else { return }
            if let stand = stand?.cgImage { handler(stand, false) }
            guard let img = await cache.load(id, size, next: next), !Task.isCancelled, let cg = img.cgImage else { return }
            handler(cg, true)
        }
        return Request(task: task)
    }

    /// The year and month levels (96 px): the tile-sized copy kept on the phone (~2 KB, as Photos' thumbnail tables),
    /// its thumbnail fetched four at a time, after what is on screen, when the phone has none. Each asked the server
    /// for its whole thumbnail, decoded whole: ~2,300 requests a year-level screen, too many to keep in memory, so
    /// asked again on every zoom; on mobile data they held back the viewer (the operator's recording, 2026-12-13).
    // shortcut: the copy is 72 px, the 15-column level's squares ~86 px on a Pro Max (slightly soft); a 96 px copy
    // if the operator sees it
    private func miniRequest(_ id: String, handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        let cache = ImageCache.shared
        let task = Task { @MainActor in
            await Task.yield()   // the handler never runs before this method returns
            if let img = cache.mini(id)?.cgImage { return handler(img, true) }
            var img = await cache.loadMini(id)
            if img == nil, !Task.isCancelled { img = await cache.fetchMini(id) }
            if img == nil, !Task.isCancelled { img = await cache.load(id, .thumbnail) }   // no hash, so no small copy (videos)
            guard let cg = img?.cgImage, !Task.isCancelled else { return }
            handler(cg, true)
        }
        return Request(task: task)
    }

    /// Grid tiles up to 480 px take the thumbnail (a pack's 270×360 in v2); bigger tiles and the viewer the preview
    /// (2,048 px, D44); originals go through `original(_:zoomed:handler:)`. The overview never asks for previews.
    nonisolated static func size(for kind: MediaImageKind) -> ImmichClient.Size {
        switch kind {
        case .thumbnail(let p): p <= 480 ? .thumbnail : .preview
        case .full: .preview
        case .original: .original
        }
    }

    /// D44: zooming in fetches the original at once; a moment on the photo fetches it on Wi-Fi, on mobile data only
    /// with the setting on. Originals stay in memory (the last few), never on disk.
    private func original(_ id: String, zoomed: Bool, handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        // on by default, as in the old app ("Original immer anzeigen"); the operator, 2026-12-08
        let allowed = zoomed || Connectivity.shared.onWiFi || (UserDefaults.standard.object(forKey: Self.originalsOnMobileData) as? Bool ?? true)
        PerfLog.mark("D44 original: \(allowed ? "fetched" : "declined"), zoomed \(zoomed), Wi-Fi \(Connectivity.shared.onWiFi)")
        guard allowed else { return Request(task: nil) }
        let asked = Date()
        let task = Task { @MainActor in
            await Task.yield()
            let img = id.hasPrefix(LocalPending.prefix) ? await ImageCache.shared.load(id, .original) : await OriginalImages.shared.load(id)
            guard !Task.isCancelled, let img else { return }
            // the page draws a CGImage as is: a camera's sideways original is turned upright first
            guard let cg = img.imageOrientation == .up ? img.cgImage
                    : await Task.detached(priority: .userInitiated, operation: { Self.upright(img) }).value,
                  !Task.isCancelled else { return }
            PerfLog.mark("D44 original arrived: \(cg.width)×\(cg.height) after \(Int(Date().timeIntervalSince(asked) * 1000)) ms")
            #if DEBUG
            // UI tests: a slow network, so the loading indicator can be seen
            if ProcessInfo.processInfo.environment["FOTOS_TEST_SLOW_ORIGINAL"] != nil { try? await Task.sleep(for: .seconds(3)) }
            #endif
            handler(cg, true)
        }
        return Request(task: task)
    }

    nonisolated private static func upright(_ img: UIImage) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: img.size, format: format).image { _ in img.draw(at: .zero) }.cgImage
    }

    /// Settings → "Download originals on mobile data" (D44, off by default).
    static let originalsOnMobileData = "viewer.originalsOnMobileData"

    func prepareThumbnails(for indices: Range<Int>, pixels: Int) {
        guard pixels <= 480 else { return }
        let all = indices.prefix(120).compactMap { asset(at: $0)?.id }, copies = LocalPending.shared.phoneCopies
        let local = Set(all.compactMap { $0.hasPrefix(LocalPending.prefix) ? String($0.dropFirst(LocalPending.prefix.count)) : copies[$0] })
        let reset = pixels != warmPixels
        phone.cache(start: Array(reset ? local : local.subtracting(warm)), stop: reset ? [] : Array(warm.subtracting(local)),
                    pixels: pixels, resetAll: reset)
        warm = local; warmPixels = pixels
        let ids = all.filter { !$0.hasPrefix(LocalPending.prefix) && copies[$0] == nil && ImageCache.shared.get("\($0)-thumbnail") == nil }
        prefetch?.cancel()
        prefetch = Task(priority: .utility) {
            for id in ids where !Task.isCancelled { _ = await ImageCache.shared.load(id, .thumbnail) }
        }
    }

    func monthSections() async -> [MonthSection] {
        // dates are wall-clock times in a UTC calendar (`Asset.date`); a month not loaded yet has its start date
        FluidTimeline.monthSections(of: cells.map { c -> Date? in
            switch c {
            case .asset(let a, _): a.date
            case .placeholder(let b, _): TimeBucket(timeBucket: b, count: 0).monthDate
            }
        }, calendar: .wall).map { MonthSection(date: $0.date.wallClockHere, firstIndex: $0.firstIndex) }
    }

    func setFavorite(_ favorite: Bool, at i: Int) async throws {
        guard let a = asset(at: i) else { throw CoreFailure(message: "") }
        // a phone-only photo: its heart is PhotoKit's (D50)
        if a.id.hasPrefix(LocalPending.prefix) { return await PhoneActions.setFavorite([String(a.id.dropFirst(LocalPending.prefix.count))], favorite) }
        AssetActions.setFavorite([a], favorite, timeline: timeline)
    }

    /// The viewer's native player (K8): the phone's own copy first (instant, plays whatever the server can do), else
    /// the cloud — a v2 video from the core, a v1 video from the worker (D38).
    func playerItem(at i: Int) async -> AVPlayerItem? {
        guard let a = asset(at: i), a.isVideo else { return nil }
        // a phone-only video kept in iCloud (Optimize Storage): PhotoKit fetches it; never the worker for a local id
        if a.id.hasPrefix(LocalPending.prefix) { return await Self.phoneVideo(String(a.id.dropFirst(LocalPending.prefix.count))) }
        let av: AVAsset? = if LocalCopy.allowed, let local = await LocalCopy.video(a.id) { local }
            else { ImmichClient.shared.videoURL(a.id).map { ImmichClient.shared.avAsset($0) } }
        return av.map { AVPlayerItem(asset: $0) }
    }

    /// A Live Photo's motion: streamed from the cloud (the core or the worker, as for videos), or the phone's own clip.
    func livePhotoMotion(at i: Int) async -> AVPlayerItem? {
        guard let a = asset(at: i), a.isImage, let clip = a.livePhotoVideoId else { return nil }
        if a.id.hasPrefix(LocalPending.prefix) { return await Self.phoneMotion(String(a.id.dropFirst(LocalPending.prefix.count))) }
        if let lid = LocalPending.shared.phoneCopies[a.id], let motion = await Self.phoneMotion(lid) { return motion }   // R12
        return ImmichClient.shared.videoURL(clip).map { AVPlayerItem(asset: ImmichClient.shared.avAsset($0)) }
    }

    /// The paired clip of a phone Live Photo, written once to the caches (PhotoKit hands it over as a resource).
    /// The edited clip when there is one: a 16:9 or square photo is a 4:3 original with a crop, and its original clip
    /// played over the cropped still showed the still above and below (the operator, 2026-12-17).
    nonisolated private static func phoneMotion(_ lid: String) async -> AVPlayerItem? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: nil).firstObject else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let edited = resources.first { $0.type == .fullSizePairedVideo }
        guard let clip = edited ?? resources.first(where: { $0.type == .pairedVideo }) else { return nil }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("live-phone", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let version = edited == nil ? "" : "-e\(Int(asset.modificationDate?.timeIntervalSince1970 ?? 0))"   // a new edit, a new file
        let file = dir.appendingPathComponent(String(lid.unicodeScalars.filter(CharacterSet.alphanumerics.contains)) + version + ".mov")
        if !FileManager.default.fileExists(atPath: file.path) {
            let o = PHAssetResourceRequestOptions()
            o.isNetworkAccessAllowed = true
            let ok: Bool = await withCheckedContinuation { c in
                PHAssetResourceManager.default().writeData(for: clip, toFile: file, options: o) { c.resume(returning: $0 == nil) }
            }
            guard ok else { return nil }
        }
        return AVPlayerItem(url: file)
    }

    nonisolated private static func phoneVideo(_ lid: String) async -> AVPlayerItem? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: nil).firstObject else { return nil }
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = true
        o.deliveryMode = .automatic
        let item: SendableItem = await withCheckedContinuation { c in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: o) { item, _ in c.resume(returning: SendableItem(item: item)) }
        }
        return item.item
    }

    /// Sound as in Photos: on with the silent switch on, other apps' audio back once it stops.
    /// The photo on screen in the viewer: its neighbours' previews are asked for as `next`.
    private var viewerFocus: String?
    func viewerFocusChanged(to index: Int) { viewerFocus = asset(at: index)?.id }

    func videoPlaybackChanged(_ playing: Bool) {
        if playing { PlaybackAudioSession.activate() } else { PlaybackAudioSession.release() }
    }

    private final class Request: MediaRequest, @unchecked Sendable {
        let task: Task<Void, Never>?
        init(task: Task<Void, Never>?) { self.task = task }
        func cancel() { task?.cancel() }
        /// Declined (no task, e.g. D44 on mobile data): nothing is coming.
        var isPending: Bool { task != nil }
    }
}

extension Date {
    /// A wall-clock date (`Asset.date`: the time on the camera's clock, kept in a UTC calendar) as the instant that
    /// shows the same clock time in this phone's time zone: FluidTimeline formats dates in the phone's zone.
    var wallClockHere: Date { wallClock(in: .current) }

    func wallClock(in zone: TimeZone) -> Date {
        // the offset at the resulting instant (not at the wall-clock reading), so times near a DST change are right
        let guess = addingTimeInterval(-TimeInterval(zone.secondsFromGMT(for: self)))
        return addingTimeInterval(-TimeInterval(zone.secondsFromGMT(for: guess)))
    }
}

/// PhotoKit's player item, across the callback (it is only handed over, never shared).
private struct SendableItem: @unchecked Sendable { let item: AVPlayerItem? }
