import UIKit
import Photos

extension Asset {
    /// Liegt (noch) nur auf diesem iPhone – Kennung „local:<PhotoKit-ID>“, wird nach dem Sichern durch das Server-Objekt ersetzt
    var isLocalOnly: Bool { id.hasPrefix(LocalPending.prefix) }
    var localIdentifier: String? { isLocalOnly ? String(id.dropFirst(LocalPending.prefix.count)) : nil }
}

/// Neue Fotos und Bildschirmfotos bemerken, solange die App offen ist (Fotos-Änderungsmeldung) – dann gleich sichern
/// und in der Mediathek zeigen. Die Immich-App macht das nur beim Öffnen; ein Beobachter weckt keine eingefrorene App.
final class LibraryWatcher: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = LibraryWatcher()
    private var registered = false
    private var pending: Task<Void, Never>?

    /// Nur mit Fotozugriff anmelden – sonst würde iOS hier nach der Freigabe fragen
    @MainActor func start() {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard !registered, s == .authorized || s == .limited else { return }
        registered = true
        PHPhotoLibrary.shared().register(self)
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            // mehrere Meldungen kurz hintereinander (Serienbild, Live Photo) zusammenfassen
            pending?.cancel()
            pending = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                LocalPending.shared.refresh()
                BackupEngine.shared.libraryChanged()
            }
        }
    }
}

/// Every photo on this iPhone that the library does not show from the cloud yet (D48: all of them, backed up or not),
/// drawn from the phone with its mark: not backed up, uploading, or backed up and on its way into the timeline.
@MainActor @Observable
final class LocalPending {
    static let shared = LocalPending()
    nonisolated static let prefix = "local:"
    enum Badge: Equatable, Sendable { case waiting, uploading(Double), processing }

    @ObservationIgnored weak var timeline: TimelineStore?
    /// Zustand je Kachel-Kennung
    private(set) var badges: [String: Badge] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var marks = MarkState()

    /// Signed out: nothing of the previous account's phone marks stays.
    func clear() {
        task?.cancel(); reloadTask?.cancel(); reloadTask = nil
        badges = [:]; marks = MarkState()
    }

    func refresh() {
        task?.cancel()
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }   // a newer refresh runs instead (never "no photos" for this)
            guard let input = snapshot() else { return apply([]) }
            // PhotoKit is read off the main thread: a whole library (85,000 photos) takes a few hundred ms; a newer
            // refresh cancels this one, its PhotoKit pass included
            let work = Task.detached(priority: .userInitiated) { Self.collect(input) }
            let items = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            apply(items)
        }
    }

    /// What `collect` needs from the main actor, copied once.
    private struct Input: Sendable {
        let backedUp: [String: BackupEngine.Entry]
        let uploading: [String: Double]
        let inTimeline: [String: Int]
        /// Cloud photos hidden (the library leaves them out): their phone copies stay out too.
        let hidden: Set<String>
        /// "Older photos are already on the server" (another import, e.g. icloudpd): the backup never looks before this
        /// date, so it cannot pair those phone photos with their cloud copies; they stay out rather than show twice.
        let cutoff: Date?
    }

    private func snapshot() -> Input? {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard s == .authorized || s == .limited, let timeline, !timeline.account.isEmpty else { return nil }
        let engine = BackupEngine.shared
        engine.useAccount(timeline.account)
        return Input(backedUp: engine.backedUp, uploading: engine.uploading, inTimeline: timeline.gridIndex, hidden: timeline.hiddenIDs,
                     cutoff: engine.fullLibrary ? nil : engine.importCutoff)
    }

    private nonisolated static func collect(_ input: Input) -> [(Asset, Badge)] {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var out: [(Asset, Badge)] = []
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            if let cutoff = input.cutoff, (a.creationDate ?? .distantPast) < cutoff { return }
            let lid = a.localIdentifier
            let done = input.backedUp[lid]
            // schon gesichert und in der Zeitleiste → das Server-Objekt zeigt es. Bei Bearbeiteten zeigt die Zeitleiste
            // nur die Fassung oben auf dem Stapel, das Original selbst nie → auch nach der bearbeiteten Fassung schauen.
            if let r = done?.remote, input.inTimeline[r] != nil || input.hidden.contains(r) { return }
            if let e = done?.edited, input.inTimeline[e] != nil || input.hidden.contains(e) { return }
            let badge: Badge = input.uploading[lid].map { .uploading($0) } ?? (done != nil ? .processing : .waiting)
            out.append((asset(a), badge))
        }
        return out
    }

    /// A phone photo as the app's `Asset` (`local:` id, wall-clock date like the cloud's).
    nonisolated static func asset(_ a: PHAsset) -> Asset {
        // a fixed date for a photo without one: "now" would change on every refresh and rebuild the library each time
        let created = a.creationDate ?? a.modificationDate ?? .distantPast
        let wall = created.addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT(for: created)))
        let ratio = a.pixelHeight > 0 ? Double(a.pixelWidth) / Double(a.pixelHeight) : 1
        return Asset(id: prefix + a.localIdentifier, isImage: a.mediaType == .image, isFavorite: a.isFavorite, date: wall, ratio: ratio,
                     durationMs: a.mediaType == .video ? Int(a.duration * 1000) : nil,
                     // a phone Live Photo: its clip comes from PhotoKit (`CoreMediaLibrary.livePhotoMotion`)
                     livePhotoVideoId: a.mediaSubtypes.contains(.photoLive) ? "phone" : nil, city: nil, country: nil)
    }

    private func apply(_ items: [(Asset, Badge)]) {
        let b = marks.settle(Dictionary(items.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a }), at: Date())
        if b != badges { badges = b; NotificationCenter.default.post(name: .localBadgesChanged, object: nil) }
        timeline?.setLocal(items.map(\.0))
        // uploaded, not in the timeline yet: fetch the newest months shortly (bounded by the window above)
        if b.values.contains(.processing) { reloadSoon() }
    }

    /// Nach einem Upload: der Server braucht ein paar Sekunden (Vorschau, Metadaten) → dann neueste Monate nachladen.
    func reloadSoon() {
        guard reloadTask == nil else { return }
        reloadTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }   // cleared at sign-out: no reload of the old account
            reloadTask = nil
            await timeline?.reload()
            refresh()
        }
    }

    /// Fortschritt während des Hochladens nur am Ring ändern, ohne die Mediathek neu zu bündeln
    func progressChanged(_ lid: String) {
        guard let p = BackupEngine.shared.uploading[lid] else { return }
        let id = Self.prefix + lid
        // only the change into "uploading" shows (one tile, named in the notice); every sent chunk lands here
        guard let old = badges[id], old == .waiting else { return }
        badges[id] = .uploading(p)
        NotificationCenter.default.post(name: .localBadgesChanged, object: nil, userInfo: ["id": id])
    }

    /// Vorschau direkt aus der Fotos-Mediathek
    nonisolated static func image(_ lid: String, _ size: ImmichClient.Size) async -> UIImage? {
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: nil).firstObject else { return nil }
        let px: CGSize = switch size {
        case .thumbnail: CGSize(width: 360, height: 360)
        case .preview: CGSize(width: 1440, height: 1440)
        // the viewer's original, as the cloud's (`OriginalImages`): 4096 px at most, a 48 MP photo is ~190 MB decoded
        case .original: CGSize(width: 4096, height: 4096)
        default: PHImageManagerMaximumSize
        }
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = true
        o.resizeMode = .fast
        return await withCheckedContinuation { c in
            PHImageManager.default().requestImage(for: a, targetSize: px, contentMode: .aspectFill, options: o) { img, _ in
                c.resume(returning: img)
            }
        }
    }
}

/// The phone marks' memory between refreshes (D48, fail closed): "backed up" only for an upload that finished here a
/// moment ago, so the library never claims a cloud copy that may be gone (deleted on the website, say). The engine's
/// own record says `.processing` for every photo it once sent; this keeps that only right after the change.
struct MarkState {
    /// How long a just-uploaded photo shows "backed up" while the library fetches its cloud copy.
    static let window: TimeInterval = 180
    /// The previous refresh as the engine saw it (never the settled marks: those would make every refresh look new).
    private(set) var raw: [String: LocalPending.Badge] = [:]
    private(set) var finished: [String: Date] = [:]

    mutating func settle(_ now: [String: LocalPending.Badge], at time: Date) -> [String: LocalPending.Badge] {
        finished = finished.filter { time.timeIntervalSince($0.value) <= Self.window }
        var out = now
        for (id, badge) in now where badge == .processing && finished[id] == nil {
            if let before = raw[id], before != .processing { finished[id] = time }   // it was waiting or uploading
            else { out[id] = .waiting }
        }
        raw = now
        return out
    }
}

extension Notification.Name { static let localBadgesChanged = Notification.Name("localBadgesChanged") }
