import AVKit
import FluidTimeline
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

    /// nil: the whole library, following the store.
    private var fixed: [Asset]?

    init(timeline: TimelineStore, assets: [Asset]? = nil) {
        self.timeline = timeline
        fixed = assets
        if let assets { show(assets) } else { rebuild(); observe() }
        NotificationCenter.default.addObserver(forName: .localBadgesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.badgesChanged() }
        }
    }

    var count: Int { cells.count }

    func asset(at i: Int) -> Asset? {
        guard cells.indices.contains(i), case .asset(let a, _) = cells[i] else { return nil }
        return a
    }

    func item(at i: Int) -> MediaItem {
        switch cells[i] {
        case .asset(let a, _):
            MediaItem(id: a.id, creationDate: a.date, pixelSize: CGSize(width: 1000 * a.ratio, height: 1000),
                      duration: a.durationMs.map { Double($0) / 1000 }, isFavorite: a.isFavorite, badgeSymbol: mark(a.id))
        case .placeholder(let b, let n):
            MediaItem(id: "\(b)#\(n)", creationDate: TimeBucket(timeBucket: b, count: 0).monthDate, pixelSize: CGSize(width: 1, height: 1))
        }
    }

    func index(of id: String) -> Int? { index[id] }

    // MARK: Contents

    /// A fixed list, oldest first (only for a library made with one).
    func show(_ assets: [Asset]) {
        guard fixed != nil else { return }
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
            guard let remote = BackupEngine.shared.remoteID(forLocal: String(lid.dropFirst(LocalPending.prefix.count))),
                  index[remote] != nil else { continue }
            justBackedUp[remote] = Date(); twin[remote] = lid
        }
        scheduleFade()
        onChange?()
    }

    /// D48's marks: not backed up, uploading, backed up (then gone after a few seconds). Cloud photos carry none.
    private func mark(_ id: String) -> String? {
        if id.hasPrefix(LocalPending.prefix) {
            switch LocalPending.shared.badges[id] {
            case .uploading: return "arrow.up.circle"
            case .processing: return "checkmark.icloud"
            case .waiting: return "icloud.slash"
            // not in the library's list (a phone album shows every photo): backed up ones carry no mark
            case nil: return BackupEngine.shared.remoteID(forLocal: String(id.dropFirst(LocalPending.prefix.count))) == nil ? "icloud.slash" : nil
            }
        }
        return justBackedUp[id] != nil ? "checkmark.icloud" : nil
    }

    private func badgesChanged() {
        let now = LocalPending.shared.badges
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
        // grid tiles up to 480 px take the thumbnail (a pack's 270×360 in v2); bigger tiles and the viewer the preview
        let size: ImmichClient.Size = if case .thumbnail(let p) = kind, p <= 480 { .thumbnail } else { .preview }
        let cache = ImageCache.shared
        let task = Task { @MainActor in
            await Task.yield()   // the handler never runs before this method returns
            if let img = cache.get("\(id)-\(size.rawValue)")?.cgImage { return handler(img, true) }
            // what is on hand first: the phone's own copy of a photo just backed up, else the ThumbHash
            let stand = twin[id].flatMap { cache.get("\($0)-\(ImmichClient.Size.thumbnail.rawValue)") } ?? cache.placeholder(id)
            if let stand = stand?.cgImage { handler(stand, false) }
            guard let img = await cache.load(id, size), !Task.isCancelled, let cg = img.cgImage else { return }
            handler(cg, true)
        }
        return Request(task: task)
    }

    func prepareThumbnails(for indices: Range<Int>, pixels: Int) {
        guard pixels <= 480 else { return }
        let ids = indices.prefix(120).compactMap { asset(at: $0)?.id }.filter { ImageCache.shared.get("\($0)-thumbnail") == nil }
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
        }, calendar: .wall)
    }

    func setFavorite(_ favorite: Bool, at i: Int) async throws {
        // a phone-only photo is not in the cloud yet: the viewer puts its heart back
        guard let a = asset(at: i), !a.id.hasPrefix(LocalPending.prefix) else { throw CoreFailure(message: "") }
        AssetActions.setFavorite([a], favorite, timeline: timeline)
    }

    /// The viewer's native player (K8): the phone's own copy first (instant, plays whatever the server can do), else
    /// the cloud — a v2 video from the core, a v1 video from the worker (D38).
    func playerItem(at i: Int) async -> AVPlayerItem? {
        guard let a = asset(at: i), a.isVideo else { return nil }
        let av: AVAsset? = if LocalCopy.allowed, let local = await LocalCopy.video(a.id) { local }
            else { ImmichClient.shared.videoURL(a.id).map { ImmichClient.shared.avAsset($0) } }
        return av.map { AVPlayerItem(asset: $0) }
    }

    /// Sound as in Photos: on with the silent switch on, other apps' audio back once it stops.
    func videoPlaybackChanged(_ playing: Bool) {
        if playing { PlaybackAudioSession.activate() } else { PlaybackAudioSession.release() }
    }

    private final class Request: MediaRequest, @unchecked Sendable {
        let task: Task<Void, Never>?
        init(task: Task<Void, Never>?) { self.task = task }
        func cancel() { task?.cancel() }
    }
}
