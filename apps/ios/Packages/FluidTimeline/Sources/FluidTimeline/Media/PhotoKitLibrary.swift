#if canImport(UIKit)
import AVKit
import Photos
import UIKit

/// The user's photo library.
@MainActor
public final class PhotoKitLibrary: NSObject, MediaLibrary {
    public var onChange: (() -> Void)?

    private var assets: PHFetchResult<PHAsset>
    private let images = PhotoKitImages()
    private var manager: PHCachingImageManager { images.manager }
    private var observer: ChangeObserver?
    private var prepared: (range: Range<Int>, pixels: Int)?

    /// Asks for access if needed and returns a library if it was granted.
    public static func authorized() async -> PhotoKitLibrary? {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        guard status == .authorized || status == .limited else { return nil }
        return PhotoKitLibrary()
    }

    public override init() {
        assets = PhotoKitLibrary.fetch()
        super.init()
        let observer = ChangeObserver { [weak self] change in self?.apply(change) }
        PHPhotoLibrary.shared().register(observer)
        self.observer = observer
    }

    private static func fetch() -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        return PHAsset.fetchAssets(with: options)
    }

    private func apply(_ change: PHChange) {
        guard let details = change.changeDetails(for: assets) else { return }
        assets = details.fetchResultAfterChanges
        manager.stopCachingImagesForAllAssets()
        prepared = nil
        onChange?()
    }

    // MARK: MediaLibrary

    public var count: Int { assets.count }

    public func item(at index: Int) -> MediaItem {
        // Fetch results trap on bad indices, and the library can shrink underneath us.
        guard (0..<assets.count).contains(index) else { return MediaItem(id: "", creationDate: nil, pixelSize: .zero) }
        let asset = assets.object(at: index)
        return MediaItem(
            id: asset.localIdentifier, creationDate: asset.creationDate,
            pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight),
            duration: asset.mediaType == .video ? asset.duration : nil, isFavorite: asset.isFavorite,
            pictureVersion: asset.modificationDate.map { String(Int($0.timeIntervalSince1970)) }
        )
    }

    public func requestImage(at index: Int, kind: MediaImageKind,
                             handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        guard (0..<assets.count).contains(index) else { return PhotoKitImages.Request(manager: manager) }
        let asset = SendableBox(assets.object(at: index))
        return images.request({ asset.value }, kind: kind, handler: handler)
    }

    public func monthSections() async -> [MonthSection] {
        let assets = SendableBox(assets)
        return await Task.detached(priority: .userInitiated) {
            FluidTimeline.monthSections(of: (0..<assets.value.count).lazy.map { assets.value.object(at: $0).creationDate })
        }.value
    }

    public func setFavorite(_ favorite: Bool, at index: Int) async throws {
        guard (0..<assets.count).contains(index) else { return }
        let asset = SendableBox(assets.object(at: index))
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            PHAssetChangeRequest(for: asset.value).isFavorite = favorite
        }
    }

    public func prepareThumbnails(for indices: Range<Int>, pixels: Int) {
        let valid = indices.clamped(to: 0..<assets.count)
        let previous = prepared
        guard previous?.range != valid || previous?.pixels != pixels else { return }
        prepared = (valid, pixels)

        let keep = previous?.pixels == pixels ? previous?.range ?? 0..<0 : 0..<0
        let added = SendableBox(valid.filter { !keep.contains($0) }.map { assets.object(at: $0) })
        let removed = SendableBox(previous?.pixels == pixels
            ? keep.clamped(to: 0..<assets.count).filter { !valid.contains($0) }.map { assets.object(at: $0) } : [])
        let resetAll = previous != nil && previous?.pixels != pixels
        let manager = manager
        let size = CGSize(width: pixels, height: pixels)
        images.queue.async {
            let options = PhotoKitImages.tileOptions(pixels: pixels)
            if resetAll { manager.stopCachingImagesForAllAssets() }
            if !removed.value.isEmpty {
                manager.stopCachingImages(for: removed.value, targetSize: size, contentMode: .aspectFill, options: options)
            }
            if !added.value.isEmpty {
                manager.startCachingImages(for: added.value, targetSize: size, contentMode: .aspectFill, options: options)
            }
        }
    }

    public func play(at index: Int, from presenter: UIViewController) {
        guard (0..<assets.count).contains(index) else { return }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        manager.requestPlayerItem(forVideo: assets.object(at: index), options: options) { @Sendable item, _ in
            let item = SendableBox(item)
            DispatchQueue.main.async {
                guard let item = item.value else { return }
                let controller = AVPlayerViewController()
                controller.player = AVPlayer(playerItem: item)
                presenter.present(controller, animated: true) { controller.player?.play() }
            }
        }
    }

    // MARK: Helpers

    private final class ChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
        private let handler: @MainActor (PHChange) -> Void
        init(handler: @escaping @MainActor (PHChange) -> Void) { self.handler = handler }

        func photoLibraryDidChange(_ changeInstance: PHChange) {
            let change = SendableBox(changeInstance)
            let handler = handler
            DispatchQueue.main.async { handler(change.value) }
        }
    }
}

/// Phone photos drawn as Photos draws them: a quick first image, then the sharp one, decoded off the main thread.
/// `PhotoKitLibrary` uses it, and so can an app that mixes phone photos into a library of its own.
public final class PhotoKitImages: Sendable {
    let manager = PHCachingImageManager()
    /// Requests are issued off the main thread: each one costs a fraction of a millisecond,
    /// and the overview asks for hundreds at once.
    let queue = DispatchQueue(label: "FluidTimeline.PhotoKit", qos: .userInitiated)
    /// The viewer's own: the photo opened never waits behind the grid's tiles (2,300 of them a screen at 33 columns
    /// queued ahead of it, and a phone photo took seconds to sharpen).
    private let viewerQueue = DispatchQueue(label: "FluidTimeline.PhotoKit.viewer", qos: .userInteractive)
    private let decodeQueue = DispatchQueue(label: "FluidTimeline.Decode", qos: .userInitiated, attributes: .concurrent)

    public init() {}

    /// A phone photo by its PhotoKit identifier (looked up off the main thread).
    public func request(localIdentifier: String, kind: MediaImageKind, inCloud: (@MainActor () -> Void)? = nil,
                        handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        request({ PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject }, kind: kind,
                inCloud: inCloud, handler: handler)
    }

    /// A phone photo the app already holds (no lookup by id). `inCloud`: see `request(_:kind:inCloud:handler:)`.
    public func request(_ asset: PHAsset, kind: MediaImageKind, inCloud: (@MainActor () -> Void)? = nil,
                        handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        let box = SendableBox(asset)
        return request({ box.value }, kind: kind, inCloud: inCloud, handler: handler)
    }

    /// Keeps grid tiles ready: `start` and `stop` are PhotoKit identifiers, `pixels` the tile's side.
    public func cache(start: [String], stop: [String], pixels: Int, resetAll: Bool = false) {
        let manager = manager
        queue.async {
            let size = CGSize(width: pixels, height: pixels), options = Self.tileOptions(pixels: pixels)
            func assets(_ ids: [String]) -> [PHAsset] {
                var out: [PHAsset] = []
                if !ids.isEmpty { PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in out.append(a) } }
                return out
            }
            if resetAll { manager.stopCachingImagesForAllAssets() }
            let gone = assets(stop), new = assets(start)
            if !gone.isEmpty { manager.stopCachingImages(for: gone, targetSize: size, contentMode: .aspectFill, options: options) }
            if !new.isEmpty { manager.startCachingImages(for: new, targetSize: size, contentMode: .aspectFill, options: options) }
        }
    }

    /// The options for tiles: caching and requesting must use the same ones, or the cache is not hit. A small tile
    /// (the overview levels) takes PhotoKit's one fast picture instead of a quick one and then a sharp one.
    static func tileOptions(pixels: Int = .max) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = pixels <= Self.smallTile ? .fastFormat : .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return options
    }
    static let smallTile = 120

    /// `inCloud`: asks for what is on the phone only, and is called when the picture is in iCloud only (Optimize
    /// iPhone Storage), so the caller can take it from somewhere faster. Nil: PhotoKit downloads it.
    func request(_ asset: @escaping @Sendable () -> PHAsset?, kind: MediaImageKind,
                 inCloud: (@MainActor () -> Void)? = nil,
                 handler: @escaping @MainActor (CGImage, Bool) -> Void) -> any MediaRequest {
        let request = Request(manager: manager)
        let manager = manager
        let decodeQueue = decodeQueue
        let tile: Bool = if case .thumbnail = kind { true } else { false }
        (tile ? queue : viewerQueue).async {
            guard !request.isCancelled, let asset = asset() else { return }
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.isNetworkAccessAllowed = inCloud == nil
            let size: CGSize
            let mode: PHImageContentMode
            switch kind {
            case .thumbnail(let pixels):
                options.resizeMode = .fast
                if pixels <= Self.smallTile { options.deliveryMode = .fastFormat }
                size = CGSize(width: pixels, height: pixels)
                mode = .aspectFill
            case .full(let maxPixels):
                options.resizeMode = .exact
                size = CGSize(width: maxPixels, height: maxPixels)
                mode = .aspectFit
            case .original:
                options.resizeMode = .none
                size = PHImageManagerMaximumSize
                mode = .default
            }
            let id = manager.requestImage(for: asset, targetSize: size, contentMode: mode,
                                          options: options) { @Sendable image, info in
                if image == nil, let inCloud, (info?[PHImageResultIsInCloudKey] as? Bool) == true, !request.isCancelled {
                    DispatchQueue.main.async { if !request.isCancelled { inCloud() } }
                }
                guard let image, !request.isCancelled else { return }
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                // Results can arrive on the main thread. Decode elsewhere, so the first
                // frame that shows the image does not pay for it.
                decodeQueue.async {
                    guard !request.isCancelled, let ready = image.decodedUprightCGImage else { return }
                    DispatchQueue.main.async {
                        guard !request.isCancelled else { return }
                        handler(ready, !degraded)
                    }
                }
            }
            request.started(id)
        }
        return request
    }

    final class Request: MediaRequest, @unchecked Sendable {
        private let lock = NSLock()
        private let manager: PHImageManager
        private var id: PHImageRequestID?
        private var cancelled = false

        init(manager: PHImageManager) { self.manager = manager }

        var isCancelled: Bool { lock.withLock { cancelled } }

        func started(_ id: PHImageRequestID) {
            let cancelNow = lock.withLock { () -> Bool in
                self.id = id
                return cancelled
            }
            if cancelNow { manager.cancelImageRequest(id) }
        }

        func cancel() {
            let id = lock.withLock { () -> PHImageRequestID? in
                cancelled = true
                return self.id
            }
            if let id { manager.cancelImageRequest(id) }
        }
    }
}

/// Photos model objects are immutable snapshots that are safe to hand between threads, but
/// the framework does not annotate them as `Sendable`.
struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private extension UIImage {
    /// A bitmap that is ready to composite and needs no rotation.
    var decodedUprightCGImage: CGImage? {
        if imageOrientation == .up { return (preparingForDisplay() ?? self).cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in draw(at: .zero) }.cgImage
    }
}
#endif
