import FluidTimeline
import Foundation
import os

/// The Rust core (dc-core through dc-ffi), one per app process. Sign-in, restore and sign-out go through it (I4);
/// HomeRoll's client gets the worker's address and token from it until the core serves the rest (I5–I8).
enum CoreBridge {
    /// nil when the core could not start (its folders); `startError` says why.
    static let core: Core? = start()
    nonisolated(unsafe) private(set) static var startError: String?

    private static func start() -> Core? {
        _ = setLogSink(sink: CoreLog())
        let fm = FileManager.default
        let data = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("core")
        let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("core")
        do {
            let core = try Core(dataDir: data.path, cacheDir: cache.path)
            core.setSecretStore(store: KeychainSecrets())
            // the library index (dates, places, tiny previews) and the upload journal stay off iCloud and computer
            // backups, like the offline store: a backup must not keep them after sign-out
            var d = data; var v = URLResourceValues(); v.isExcludedFromBackup = true; try? d.setResourceValues(v)
            return core
        } catch { startError = message(error); return nil }
    }

    /// Signs in through the core and hands the worker's address and token to HomeRoll's client.
    /// The account's display name; the token stays in here.
    static func signIn(server: String, email: String, password: String) async throws -> String {
        guard let core else { throw CoreFailure(message: startError ?? "") }
        do {
            let s = try await core.signIn(address: server, email: email, password: password)
            save(s)
            adopt(s); sessionInCore = true; warm()
            return s.name
        } catch { throw CoreFailure(message: message(error)) }
    }

    /// At launch: the session kept in the Keychain back into the core and HomeRoll's client; false = sign in.
    static func restore() -> Bool {
        // Unreadable before the first unlock after a reboot (like UserDefaults): then nothing is wiped.
        guard let core, let s = stored() else { return false }
        // The Keychain outlives a deleted app, UserDefaults does not: a session from an earlier install is dropped,
        // and the core signs out so the master key it kept goes too (K4 Gate 3). Not in the guard above: before the
        // first unlock nothing may be wiped.
        guard UserDefaults.standard.bool(forKey: installKey) else { save(nil); try? core.signOut(); return false }
        // a session the core refuses is dropped, and with it whatever the core kept for it (the library index); the
        // app's own copies of that account go with the full sign-out once its screens exist (`refused`, FotosApp)
        do { try core.restore(session: s) } catch {
            UserDefaults.standard.set(true, forKey: refusedKey)   // first: a kill between the two still wipes (Gate 3)
            save(nil); try? core.signOut()
            return false
        }
        adopt(s); sessionInCore = true; warm()
        return true
    }

    /// Starts what the first pictures need (settings, the packs, a connection to Telegram) before the grid asks:
    /// its tiles then wait on this instead of starting it (the first tile of a launch was ~1.1 s).
    private static func warm() {
        Task.detached(priority: .userInitiated) { await core?.warm() }
    }

    static func signOut() {
        core?.insightsResetInstall()   // the next account's use is not tied to this one's (D52)
        sessionInCore = false
        ImmichClient.shared.setMedia(grid: nil, viewer: nil)
        try? core?.signOut()
        save(nil)
    }

    /// The core's media server addresses into the client (I5): at start, on every return to the app, and when a
    /// request finds its listener closed. Off the main thread — opening a listener can take ~2 s. Without a core or a
    /// session the client keeps using the worker's routes.
    static func refreshMedia() async {
        // one at a time: on resume dozens of tiles find the old port closed at once, and each call can block a
        // thread in the core for ~2 s per listener
        let task = refreshing.withLock { t -> Task<Void, Never> in
            if let t { return t }
            let n = Task.detached(priority: .userInitiated) {
                // only with a session in the core (the debug token path has none: every picture would be a 401)
                guard let core, sessionInCore else { return }
                let a = try? core.mediaServer()
                guard sessionInCore else { return }        // signed out meanwhile: don't set addresses again
                ImmichClient.shared.setMedia(grid: a.flatMap { URL(string: $0.gridBase) }, viewer: a.flatMap { URL(string: $0.viewerBase) })
            }
            t = n
            return n
        }
        await task.value
        refreshing.withLock { if $0 == task { $0 = nil } }
    }
    private static let refreshing = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    /// The core holds the session (signed in or restored through it), so its media server can serve.
    nonisolated(unsafe) private static var sessionInCore = false
    /// The launch's session was refused: FotosApp signs out fully (timeline cache, previews, squares, phone list) before
    /// anything shows (Gate 3: a partial wipe here left that account's caches on the phone). Kept on disk until that
    /// sign-out is done, so a launch killed before it still wipes on the next (fail closed); signed out meanwhile.
    static let refusedKey = "session.refused"
    static var refused: Bool { UserDefaults.standard.bool(forKey: refusedKey) }

    // MARK: The library index (K2, I6)

    /// The core holds this account's library index: the grid reads months and photos from the phone, no network.
    /// False on the debug token path (no core session): the timeline uses the worker's routes as before.
    static var hasLibrary: Bool { core != nil && sessionInCore }

    /// Brings the index up to date with the worker; the months it fetched again.
    static func syncLibrary() async throws -> LibrarySynced {
        guard let core, sessionInCore else { throw CoreFailure(message: startError ?? "") }
        do { return try await core.syncLibrary() } catch { throw CoreFailure(message: message(error)) }
    }

    /// Whether this account's worker takes v2 uploads (K5b); false without a core session.
    static func v2Uploads() async -> Bool {
        guard let core, sessionInCore else { return false }
        return await core.v2Uploads()
    }

    /// The backup's tidy-up: copies a lost send may have left in the chat are searched for and deleted. After a run
    /// that finished, and at night; never during a run (each search held a backup 5-30 minutes, 2026-12-13).
    static func backupTidy() async {
        guard let core, sessionInCore else { return }
        if let n = try? await core.backupTidy(), n > 0 { PerfLog.mark("backup tidy-up: \(n) batches searched") }
    }

    /// Stops the tidy-up at its next message (iOS ending the night task: the call itself cannot be cancelled).
    static func stopTidy() { core?.backupTidyStop() }

    /// Backs up 1 to 10 items in v2: the core seals, sends and creates them, and resumes its journal for the same items.
    /// `progress`: bytes sent of the batch's total, as its albums go (on the core's threads).
    static func backupBatch(_ items: [BackupItem], dailyCap: UInt32?,
                            progress: (@Sendable (UInt64, UInt64) -> Void)? = nil) async throws -> BackupOutcome {
        guard let core, sessionInCore else { throw CoreFailure(message: startError ?? "") }
        do { return try await core.backupBatch(items: items, dailyCap: dailyCap, progress: progress.map(BatchProgress.init)) }
        catch { throw CoreFailure(message: message(error)) }
    }

    /// The months in the index (nil without a core session). Reads SQLite: off the main thread for big libraries.
    static func months() -> [TimeBucket]? {
        guard let core, sessionInCore, let m = try? core.months() else { return nil }
        return m.map { TimeBucket(timeBucket: $0.bucket, count: Int($0.count)) }
    }

    /// One month from the index, hidden photos included (the store filters them). Off the main thread.
    static func month(_ bucket: String) -> [Asset]? {
        guard let core, sessionInCore, let rows = try? core.month(bucket: bucket) else { return nil }
        return rows.map(\.asset)
    }

    /// The app changed something in this month (a favourite): the next sync fetches it again.
    static func monthChanged(_ bucket: String) {
        guard let core, sessionInCore else { return }
        do { try core.monthChanged(bucket: bucket) } catch { PerfLog.mark("Index: Monat nicht markiert: \(message(error))") }
    }

    /// The app took an asset out of the timeline (hidden, deleted): out of the index at once, so a launch before the
    /// next sync never shows it again.
    static func assetRemoved(_ id: String) {
        guard let core, sessionInCore else { return }
        do { try core.assetRemoved(assetId: id) } catch { PerfLog.mark("Index: Objekt nicht entfernt: \(message(error))") }
    }

    /// Whether this video plays from the core's media server (a v2 video, K4.4); every v1 video stays on the worker
    /// for good (D38). The core decides, from the phone only.
    static func videoFromCore(_ id: String) -> Bool {
        guard let core, sessionInCore else { return false }
        return core.videoFromCore(assetId: id)
    }

    /// In the user's language by kind; otherwise the core's own words (the generated `errorDescription` shows the
    /// type name).
    static func message(_ error: Error) -> String {
        switch error as? CoreError {
        case .WrongCredentials: String(localized: "Wrong email or password.")
        case .NotProvisioned: String(localized: "Your storage isn't set up yet. Finish setting it up at accounts.daemonclient.uz.")
        case .BadAddress: String(localized: "No Phosphor server answers at this address.")
        case .Network: String(localized: "Can't reach the server. Check your connection and try again.")
        case .SignedOut: String(localized: "You were signed out. Please sign in again.")
        case .Failed(let m): m
        // e.g. a panic UniFFI caught: its text is not scrubbed by the core
        case nil: String(localized: "Something went wrong. Please try again.")
        }
    }

    private static func adopt(_ s: SignedIn) {
        if let u = URL(string: s.workerUrl) { ImmichClient.shared.activate(server: u, token: s.token) }
    }

    // The whole session in one Keychain item (the token is in it); never UserDefaults.
    private static let installKey = "session.thisInstall"

    private static func save(_ s: SignedIn?) {
        UserDefaults.standard.set(s != nil, forKey: installKey)
        guard let s else { Keychain.set(nil, for: "session"); return }
        let d = ["workerUrl": s.workerUrl, "token": s.token, "userId": s.userId, "email": s.email, "name": s.name]
        Keychain.set((try? JSONEncoder().encode(d)).flatMap { String(data: $0, encoding: .utf8) }, for: "session")
    }

    private static func stored() -> SignedIn? {
        guard let j = Keychain.get("session")?.data(using: .utf8),
              let d = try? JSONDecoder().decode([String: String].self, from: j),
              let w = d["workerUrl"], let t = d["token"], let u = d["userId"], let e = d["email"], let n = d["name"]
        else { return nil }
        return SignedIn(workerUrl: w, token: t, userId: u, email: e, name: n)
    }
}

struct CoreFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The core's log lines (tokens scrubbed by the core; it logs no URL or secret of its own) into the system log.
private final class CoreLog: LogSink {
    private let log = Logger(subsystem: "uz.daemonclient.photos", category: "core")
    #if DEBUG
    func line(line: String) { log.info("\(line, privacy: .public)") }
    #else
    func line(line: String) {
        log.info("\(line, privacy: .private)")
        // R13: Telegram's pauses in the performance log too (the line holds only the seconds)
        if line.contains("rate limited") { PerfLog.mark(line) }
    }
    #endif
}

/// The core keeps an opened master key here between launches, so the slow key derivation runs once per device
/// (K4; the operator's heat concern). The Keychain, this device only: never in iCloud or a computer backup.
final class KeychainSecrets: SecretStore {
    func get(name: String) -> Data? { Keychain.get("core." + name).flatMap { Data(base64Encoded: $0) } }
    func set(name: String, value: Data?) { Keychain.set(value?.base64EncodedString(), for: "core." + name) }
}

/// The core's batch progress, handed to a closure.
private final class BatchProgress: BackupProgress {
    let report: @Sendable (UInt64, UInt64) -> Void
    init(_ report: @escaping @Sendable (UInt64, UInt64) -> Void) { self.report = report }
    func sent(sentBytes: UInt64, totalBytes: UInt64) { report(sentBytes, totalBytes) }
}
