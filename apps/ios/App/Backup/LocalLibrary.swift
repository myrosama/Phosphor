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
    /// Cloud photos whose phone copy is still on this iPhone: cloud id → PhotoKit id. The library draws those from the
    /// phone (R12); the cloud copy only when the phone's is gone.
    @ObservationIgnored private(set) var phoneCopies: [String: String] = [:]
    /// Every photo on this iPhone by PhotoKit id, from the last scan: tiles ask PhotoKit with these directly (a lookup by
    /// id per tile queued hundreds of fetches behind each other and left the dense levels empty).
    @ObservationIgnored private(set) var phoneAssets: [String: PHAsset] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var marks = MarkState()
    /// The last scan, shown at once on the next launch while PhotoKit is read again (W1: ~4 s for 6,000 photos).
    @ObservationIgnored private var restoredList = false

    /// Signed out: nothing of the previous account's phone marks stays.
    func clear() {
        task?.cancel(); reloadTask?.cancel(); reloadTask = nil
        badges = [:]; phoneCopies = [:]; phoneAssets = [:]; marks = MarkState(); restoredList = false
        reloadDelay = 6; lastProcessing = []
        try? FileManager.default.removeItem(at: Self.listDir)   // every account's saved list
    }

    private nonisolated static var listDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("phone-list", isDirectory: true)
    }
    nonisolated static func listFile(_ user: String) -> URL {
        listDir.appendingPathComponent(String(user.unicodeScalars.filter(CharacterSet.alphanumerics.contains)) + ".json")
    }

    /// The scan as saved: each photo with whether it waits (the marks settle again on apply, D48 fail closed).
    private struct SavedList: Codable {
        var items: [Asset]
        var waiting: Set<String>
        var copies: [String: String]
    }

    nonisolated static func saveList(_ user: String, _ c: (items: [(Asset, Badge)], copies: [String: String])) {
        let saved = SavedList(items: c.items.map(\.0), waiting: Set(c.items.filter { $0.1 == .waiting }.map(\.0.id)), copies: c.copies)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: listDir, withIntermediateDirectories: true)
        try? data.write(to: listFile(user), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    nonisolated static func loadList(_ user: String) -> (items: [(Asset, Badge)], copies: [String: String])? {
        guard let data = try? Data(contentsOf: listFile(user)), let s = try? JSONDecoder().decode(SavedList.self, from: data) else { return nil }
        return (s.items.map { ($0, s.waiting.contains($0.id) ? Badge.waiting : .processing) }, s.copies)
    }

    /// `scan: false` (the launch's first call, before the network): the saved list only; the full scan follows with
    /// the next refresh (Gate 3: two scans and two grid rebuilds at launch).
    func refresh(scan: Bool = true) {
        task?.cancel()
        task = Task { @MainActor in
            if !restoredList, let user = timeline?.account, !user.isEmpty {
                restoredList = true
                let saved = await Task.detached(priority: .userInitiated) { Self.loadList(user) }.value
                guard !Task.isCancelled else { restoredList = false; return }   // a newer refresh restores instead
                if let saved, badges.isEmpty {
                    apply(saved, save: false)
                    // their PhotoKit objects in one fetch: tiles must not look photos up one by one until the scan is in
                    let ids = saved.items.map { String($0.0.id.dropFirst(Self.prefix.count)) } + saved.copies.values
                    let found = await Task.detached(priority: .userInitiated) { Self.lookUp(ids) }.value
                    if !Task.isCancelled, phoneAssets.isEmpty { phoneAssets = found.assets }   // a sign-out's `clear` meanwhile
                }
            }
            guard scan else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }   // a newer refresh runs instead (never "no photos" for this)
            guard let input = snapshot() else { return apply(([], [:])) }
            // PhotoKit is read off the main thread: a whole library (85,000 photos) takes a few hundred ms; a newer
            // refresh cancels this one, its PhotoKit pass included
            let work = Task.detached(priority: .userInitiated) { Self.collect(input) }
            let scan = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            phoneAssets = scan.assets
            apply((scan.items, scan.copies))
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

    private struct Found: @unchecked Sendable { let assets: [String: PHAsset] }   // see `Scan`

    private nonisolated static func lookUp(_ ids: [String]) -> Found {
        var assets: [String: PHAsset] = [:]
        if !ids.isEmpty { PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in assets[a.localIdentifier] = a } }
        return Found(assets: assets)
    }

    /// One PhotoKit pass. PhotoKit's objects are immutable snapshots, safe between threads (not marked `Sendable`).
    private struct Scan: @unchecked Sendable {
        let items: [(Asset, Badge)]
        let copies: [String: String]
        let assets: [String: PHAsset]
    }

    private nonisolated static func collect(_ input: Input) -> Scan {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var out: [(Asset, Badge)] = []
        var copies: [String: String] = [:]
        var assets: [String: PHAsset] = [:]
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            let lid = a.localIdentifier
            assets[lid] = a
            let done = input.backedUp[lid]
            // the version the timeline shows: the edited one where there is one
            if let done { copies[done.edited ?? done.remote] = lid }
            if let cutoff = input.cutoff, (a.creationDate ?? .distantPast) < cutoff { return }
            // schon gesichert und in der Zeitleiste → das Server-Objekt zeigt es. Bei Bearbeiteten zeigt die Zeitleiste
            // nur die Fassung oben auf dem Stapel, das Original selbst nie → auch nach der bearbeiteten Fassung schauen.
            if let r = done?.remote, input.inTimeline[r] != nil || input.hidden.contains(r) { return }
            if let e = done?.edited, input.inTimeline[e] != nil || input.hidden.contains(e) { return }
            let badge: Badge = input.uploading[lid].map { .uploading($0) } ?? (done != nil ? .processing : .waiting)
            out.append((asset(a), badge))
        }
        return Scan(items: out, copies: copies, assets: assets)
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

    private func apply(_ collected: (items: [(Asset, Badge)], copies: [String: String]), save: Bool = true) {
        let items = collected.items
        phoneCopies = collected.copies
        if save, let user = timeline?.account, !user.isEmpty {
            Task.detached(priority: .utility) { Self.saveList(user, collected) }
        }
        let start = Date()
        defer { PerfLog.slow("phone photos applied (\(items.count))", since: start) }
        let b = marks.settle(Dictionary(items.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a }), at: Date())
        if b != badges { badges = b; NotificationCenter.default.post(name: .localBadgesChanged, object: nil) }
        timeline?.setLocal(items.map(\.0))
        // uploaded, not in the timeline yet: fetch the newest months shortly (bounded by the window above)
        if b.values.contains(.processing) { reloadSoon() }
    }

    /// How long `reloadSoon` waits: 6 s after new uploads, doubling to 60 s while the same photos still wait for their
    /// cloud copies. Every 6 s through a long backup was a library reload (worker reads) and a rescan each time.
    @ObservationIgnored private var reloadDelay: Double = 6
    @ObservationIgnored private var lastProcessing: Set<String> = []

    /// Nach einem Upload: der Server braucht ein paar Sekunden (Vorschau, Metadaten) → dann neueste Monate nachladen.
    func reloadSoon() {
        guard reloadTask == nil else { return }
        let processing = Set(badges.filter { $0.value == .processing }.keys)
        reloadDelay = processing == lastProcessing ? min(reloadDelay * 2, 60) : 6
        lastProcessing = processing
        reloadTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(reloadDelay))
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
