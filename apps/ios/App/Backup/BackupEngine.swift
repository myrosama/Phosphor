import Foundation
import UIKit
import Photos
import ImageIO
import CryptoKit
import UniformTypeIdentifiers
import BackgroundTasks

/// Sichert neue Fotos/Videos vom iPhone auf den eigenen Immich-Server (wie „iCloud-Fotos“, nur ohne Löschen).
/// - Lädt nur Originale (`.photo`, `.video`, `.pairedVideo`); eine Bearbeitung aus Fotos kommt als eigene Fassung
///   oben auf das Original (Stapel + Tag „Kategorie/Bearbeitet“) – wie beim iCloud-Import.
/// - Duplikate erkennt der Server über die SHA1 (`bulk-upload-check`, Header `x-immich-checksum`).
/// - Ältere Objekte als `importCutoff` liegen schon auf dem Server (z. B. per icloudpd importiert): werden nur geprüft,
///   wenn sie lokal liegen (kein Nachladen aus iCloud), und nur mit „Ganze Mediathek prüfen“. Ohne Datum wird alles gesichert.
@MainActor @Observable
final class BackupEngine {
    static let shared = BackupEngine()
    nonisolated static let taskID = "uz.daemonclient.photos.backup"
    /// Kurzer Hintergrund-Auftrag (wie die Immich-App): neue Fotos einreihen, auch ohne Ladekabel
    nonisolated static let refreshID = "uz.daemonclient.photos.refresh"

    enum Phase: Equatable { case idle, scanning, uploading, done, failed(String) }

    var enabled = UserDefaults.standard.object(forKey: "backup.enabled") as? Bool ?? true { didSet { save() } }
    /// Entwicklung mit echtem Konto: Backup fest aus (FOTOS_BACKUP_OFF), damit nichts hochgeladen wird.
    private var hardOff: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["FOTOS_BACKUP_OFF"] != nil
        #else
        false
        #endif
    }
    var wifiOnly = UserDefaults.standard.object(forKey: "backup.wifiOnly") as? Bool ?? true { didSet { save() } }
    var fullLibrary = UserDefaults.standard.bool(forKey: "backup.full") { didSet { save() } }
    /// Großer Hintergrund-Lauf nur am Ladekabel (vorher immer so); aus = auch im Akkubetrieb, wenn iOS es zulässt
    var chargingOnly = UserDefaults.standard.bool(forKey: "backup.chargingOnly") { didSet { save(); schedule() } }
    /// Gerade übertragene iPhone-Fotos und ihr Fortschritt (0…1) – für die Ringe auf den Kacheln.
    /// Mehrere gleichzeitig (siehe `parallelUploads`).
    private(set) var uploading: [String: Double] = [:]
    func setProgress(_ lid: String, _ p: Double) {
        guard uploading[lid] != nil else { return }
        uploading[lid] = p
        LocalPending.shared.progressChanged(lid)
    }
    /// Bei offener App zwei Objekte gleichzeitig: Während eins hochlädt, wird das nächste schon kopiert, geprüft und
    /// beim Server angefragt – auf langen Strecken (~265 ms je Rückfrage) fiel sonst zwischen den Uploads viel Zeit weg.
    /// Mehr bringt nichts (eine Verbindung nutzt die Leitung schon aus, Speedtest 20.11.2026). Im Hintergrund nur
    /// eins: dort angelegte Übertragungen schiebt iOS nach eigenem Ermessen und sie blockieren sonst später.
    nonisolated static let parallelUploads = 2
    /// Videos werden vor dem Hochladen kopiert (Zwischendatei + Rumpf) → höchstens eins gleichzeitig
    nonisolated static let parallelVideos = 1
    /// Während eines Laufs kam ein neues Foto dazu → danach gleich noch einmal
    @ObservationIgnored private var rerun = false
    /// Bis hierher ist die Mediathek schon auf dem Server (eigener Import); nil = ganze Mediathek sichern.
    var importCutoff = UserDefaults.standard.object(forKey: "backup.importCutoff") as? Date { didSet { save() } }
    var lastRun = UserDefaults.standard.object(forKey: "backup.lastRun") as? Date
    /// Für welchen Server der Nutzer dem Backup zugestimmt hat (GitHub-Issue #11): nichts wird hochgeladen, bevor er
    /// einmal „Backup einschalten“ gewählt hat, und nach einem Serverwechsel wird erneut gefragt.
    private(set) var consentedServer = UserDefaults.standard.string(forKey: "backup.consentedServer")
    /// The account the person agreed to back up to. Consent belongs to the account, not to the address it is reached
    /// at: the worker's own host and api.daemonclient.uz are the same server, and the change of address asked again
    /// (a "Not now" there turned the backup off, 2026-12-08).
    private(set) var consentedAccount = UserDefaults.standard.string(forKey: "backup.consentedAccount")
    var needsConsent: Bool {
        guard enabled, !hardOff, ImmichClient.shared.baseURL != nil,
              let account = LocalPending.shared.timeline?.account, !account.isEmpty else { return false }
        // who agreed before (to a server address, or an older version that backed up without asking) keeps that
        if consentedAccount == nil, consentedServer != nil || lastRun != nil { remember(account) }
        return consentedAccount != account
    }
    func consent(_ yes: Bool) {
        if let account = LocalPending.shared.timeline?.account, !account.isEmpty { remember(account) }
        enabled = yes
        if yes { start() }
    }
    private func remember(_ account: String) {
        consentedAccount = account
        UserDefaults.standard.set(account, forKey: "backup.consentedAccount")
    }
    /// Pausiert bis (wie iCloud-Fotos „Pausieren“: einen Tag lang, auch nachts im Hintergrund); nil = läuft.
    private(set) var pausedUntil = UserDefaults.standard.object(forKey: "backup.pausedUntil") as? Date
    var paused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    /// Noch NICHT auf dem Server laut letztem Lauf (fehlgeschlagene zählen mit – sonst stand „gesichert“ da, obwohl ein
    /// Video fehlte, 07.11.2026); nil = unbekannt.
    var pending: Int? { total > 0 ? max(0, total - uploaded - duplicates) : storedPending }
    private var storedPending = UserDefaults.standard.object(forKey: "backup.pending") as? Int

    var phase: Phase = .idle { didSet { keepAwake() } }

    /// Wie beim Erst-Import in Fotos: Solange gesichert wird, die App offen ist und das iPhone am Strom hängt, sperrt
    /// sich der Bildschirm nicht – sonst stoppt iOS das Hochladen bei offener App nach der Auto-Sperre.
    private func keepAwake() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let plugged = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        let on = running && plugged && UIApplication.shared.applicationState == .active
        if UIApplication.shared.isIdleTimerDisabled != on { UIApplication.shared.isIdleTimerDisabled = on }
    }
    var total = 0
    var finished = 0
    var uploaded = 0
    var duplicates = 0
    var failed = 0
    var current = ""
    /// D49: the batch on its way, its bytes as the core reports them (nil while the next photos are being prepared).
    var sendingBytes: (sent: UInt64, total: UInt64)?
    /// Bytes a second over the last half minute of sending (0 until measured).
    var speed: Double = 0
    @ObservationIgnored private var speedSamples: [(at: Date, bytes: UInt64)] = []
    @ObservationIgnored private var sentBefore: UInt64 = 0
    /// A backup started here, kept going by iOS after the app leaves the screen (iOS 26), its progress on show.
    @ObservationIgnored private var continued: BGContinuedProcessingTask? { didSet { goesOnInBackground = continued != nil } }
    /// Whether this run goes on when the app leaves the screen (iOS took the continued task).
    private(set) var goesOnInBackground = false
    /// Objekte, die (noch) nicht gesichert werden konnten – mit Grund.
    var problems: [String] = []
    var running: Bool { phase == .scanning || phase == .uploading }

    /// Why the backup waits on the phone or the network, as Apple's Photos names it (research 2026-12-13; D54), in
    /// its order: heat first and never overridden; then no connection; the rest yield to "Back up now".
    enum Hold: Equatable {
        case tooWarm, offline, lowPower, lowBattery, lowData, wifi, charger

        static func pick(warm: Bool, online: Bool, overriding: Bool, lowPower: Bool, battery: Float, plugged: Bool,
                         lowData: Bool, wifiOnly: Bool, onWiFi: Bool, chargingOnly: Bool) -> Hold? {
            if warm { return .tooWarm }
            if !online { return .offline }
            if overriding { return nil }
            if lowPower { return .lowPower }
            if !plugged, battery >= 0, battery < 0.2 { return .lowBattery }   // battery -1: unknown (Simulator)
            if lowData { return .lowData }
            if wifiOnly, !onWiFi { return .wifi }
            if chargingOnly, !plugged { return .charger }
            return nil
        }

        /// Whether "Back up now" can go ahead anyway.
        var yields: Bool { self != .tooWarm && self != .offline }

        /// The notice, in Apple's words where Photos has them.
        var line: String {
            switch self {
            case .tooWarm: String(localized: "Paused: iPhone needs to cool down")
            case .offline: String(localized: "Waiting for a connection")
            case .lowPower: String(localized: "Paused: Low Power Mode")
            case .lowBattery: String(localized: "Paused: battery low")
            case .lowData: String(localized: "Paused: Low Data Mode")
            case .wifi: String(localized: "Waiting for Wi-Fi")
            case .charger: String(localized: "Waiting for the charger")
            }
        }

        var symbol: String {
            switch self {
            case .tooWarm: "thermometer.high"
            case .offline: "wifi.slash"
            case .lowPower: "battery.25percent"
            case .lowBattery: "battery.0percent"
            case .lowData: "antenna.radiowaves.left.and.right.slash"
            case .wifi: "wifi"
            case .charger: "powerplug"
            }
        }
    }

    /// The reason now, or nil. Re-checked when power, heat, the battery or the network change (`reconsider`).
    private(set) var hold: Hold?
    /// "Back up now": this run goes ahead in all but heat and no connection, as Apple's "Sync Now".
    @ObservationIgnored private(set) var overriding = false

    private func currentHold() -> Hold? {
        let p = ProcessInfo.processInfo, c = Connectivity.shared, d = UIDevice.current
        d.isBatteryMonitoringEnabled = true
        return Hold.pick(warm: p.thermalState == .serious || p.thermalState == .critical, online: c.pathUp,
                         overriding: overriding, lowPower: p.isLowPowerModeEnabled, battery: d.batteryLevel,
                         plugged: d.batteryState == .charging || d.batteryState == .full, lowData: c.constrained,
                         wifiOnly: wifiOnly, onWiFi: c.onWiFi, chargingOnly: chargingOnly)
    }

    /// Power, heat, battery or network changed: a reason starting stops the run; one ending resumes by itself.
    func reconsider() {
        let was = hold
        hold = currentHold()
        guard hold != was else { return }
        if let hold { PerfLog.mark("backup holds: \(hold)"); if running { cancel() } }
        else { runIfDue() }
    }

    /// "Back up now" from the notice: one run despite Low Power Mode, a low battery, Low Data Mode, mobile data or no
    /// charger.
    func backUpNow() {
        overriding = true
        hold = currentHold()
        start()
    }

    /// Listens for what can make the backup wait; once, at launch.
    func watchDevice() {
        let names: [Notification.Name] = [.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
                                          UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { BackupEngine.shared.reconsider() }
            }
        }
        hold = currentHold()
    }
    /// Übertragungen aus einer früheren Sitzung, die iOS noch im Hintergrund erledigt
    var background = 0

    private var task: Task<Void, Never>?
    private var state: [String: Entry] = [:] { didSet { byRemote = nil } }
    private var stateUser = ""
    /// Server-ID → iPhone-Foto (für „lokale Kopie bevorzugen“, LocalCopy); nach jeder Änderung neu gebaut
    @ObservationIgnored private var byRemote: [String: String]?
    func localID(forRemote id: String) -> String? {
        if byRemote == nil { byRemote = Dictionary(state.map { ($0.value.remote, $0.key) }, uniquingKeysWith: { a, _ in a }) }
        return byRemote?[id]
    }

    /// `tagged`: Kategorie-Tags (Bildschirmfotos, Panoramen …) sind sicher auf dem Server; nil = noch nachholen.
    /// `editedAt`: Stand der Bearbeitung (Änderungsdatum in Fotos), die als `edited` auf dem Server liegt.
    struct Entry: Codable, Sendable { var remote: String; var edited: String?; var tagged: Bool?; var editedAt: Date? }

    private func save() {
        let d = UserDefaults.standard
        d.set(enabled, forKey: "backup.enabled"); d.set(wifiOnly, forKey: "backup.wifiOnly"); d.set(fullLibrary, forKey: "backup.full")
        d.set(importCutoff, forKey: "backup.importCutoff"); d.set(chargingOnly, forKey: "backup.chargingOnly")
    }

    // MARK: Start / Hintergrund

    /// Beim App-Start einmal registrieren (vor dem Ende von didFinishLaunching).
    nonisolated static func registerBackgroundTask() {
        // Hauptwarteschlange: der Handler läuft dann auf dem MainActor.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: .main) { t in
            nonisolated(unsafe) let task = t   // läuft auf .main, wird nur dort benutzt
            MainActor.assumeIsolated { BackupEngine.shared.handle(task) }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: .main) { t in
            nonisolated(unsafe) let task = t
            MainActor.assumeIsolated { BackupEngine.shared.handleRefresh(task) }
        }
    }

    /// iOS 26: a backup the person started goes on after the app leaves the screen, with the system's progress.
    nonisolated static let continuedID = "uz.daemonclient.photos.backup.continued"

    /// Asked for when a run starts with the app on screen (only then does iOS take it).
    private func requestContinued() {
        guard continued == nil, UIApplication.shared.applicationState == .active else { return }
        // registered with its own identifier just before it is asked for (Info.plist allows the `continued.*` family);
        // submitting one with no handler registered is an assertion in BackgroundTasks, not an error
        let id = "\(Self.continuedID).\(UUID().uuidString.prefix(8))"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { t in
            nonisolated(unsafe) let task = t   // on .main, used only there
            MainActor.assumeIsolated { BackupEngine.shared.adoptContinued(task) }
        }
        guard registered else { return PerfLog.mark("continued backup: not registered") }
        let r = BGContinuedProcessingTaskRequest(identifier: id, title: String(localized: "Backing up photos"),
                                                 subtitle: String(localized: "Getting ready…"))
        r.strategy = .fail
        do { try BGTaskScheduler.shared.submit(r) } catch { PerfLog.mark("continued backup not taken: \(error.localizedDescription)") }
    }

    private func adoptContinued(_ t: BGTask) {
        guard let task = t as? BGContinuedProcessingTask, running else { return t.setTaskCompleted(success: false) }
        continued = task
        task.expirationHandler = { Task { @MainActor in
            // iOS ends it (the person stopped it in the system's view, or it ran out): this run stops too
            BackupEngine.shared.continued = nil
            if UIApplication.shared.applicationState != .active { BackupEngine.shared.cancel() }
        } }
        updateContinued()
    }

    /// The system's progress view: photos done of the run, moving with the bytes of the batch on its way.
    private func updateContinued() {
        guard let task = continued else { return }
        let share = sendingBytes.map { $0.total > 0 ? Double($0.sent) / Double($0.total) : 0 } ?? 0
        task.progress.totalUnitCount = Int64(max(total, 1)) * 100
        task.progress.completedUnitCount = Int64(finished) * 100 + Int64(share * 100)
        task.updateTitle(String(localized: "Backing up photos"),
                         subtitle: String(localized: "\(finished.formatted()) of \(total.formatted())"))
    }

    private func endContinued() {
        continued?.setTaskCompleted(success: !Task.isCancelled)
        continued = nil
    }

    /// Kurzer Auftrag (iOS gibt ~30 s): neue Fotos prüfen und an die Hintergrund-Übertragung übergeben – die läuft
    /// nach dem Ende des Auftrags im System weiter, `adopt` trägt das Ergebnis später ein.
    private func handleRefresh(_ t: BGTask) {
        t.expirationHandler = { Task { @MainActor in if UIApplication.shared.applicationState != .active { BackupEngine.shared.cancel() } } }
        Task {
            // Nur einen Lauf beenden, den dieser Auftrag selbst gestartet hat – und nie, solange die App offen ist.
            // Vorher brach der Weckruf nach 22 s auch ein gerade laufendes Backup bei offener App ab (17.11.2026:
            // Lauf nach 52 s mit 0 Uploads beendet, Backup schien zu hängen).
            if !paused, !running {
                start()
                let deadline = Date().addingTimeInterval(22)
                while running, Date() < deadline { try? await Task.sleep(for: .milliseconds(500)) }
                if UIApplication.shared.applicationState != .active { cancel() }
            }
            t.setTaskCompleted(success: true)
            schedule()
        }
    }

    private func handle(_ t: BGTask) {
        t.expirationHandler = { Task { @MainActor in
            if UIApplication.shared.applicationState != .active { BackupEngine.shared.cancel(); OfflineSync.shared.stop() }
        } }
        Task {
            if !paused { await run() }
            await CoreBridge.backupTidy()
            await OfflineSync.shared.runAndWait()      // danach Vorschauen fürs Offline-Blättern nachladen
            t.setTaskCompleted(success: phase == .done)
            schedule()
        }
    }

    /// Nachts sichern, wenn das iPhone am Strom und im Netz ist.
    func schedule() {
        guard enabled, !hardOff else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID); return }
        let r = BGProcessingTaskRequest(identifier: Self.taskID)
        r.requiresNetworkConnectivity = true
        r.requiresExternalPower = chargingOnly
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
        let q = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        q.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(q)
    }

    /// Beim Öffnen der App: jedes Mal abgleichen (nur Neues kostet Zeit), höchstens alle 30 s.
    func runIfDue() {
        // E2: why no run began, once per reason (the log showed no run for a day and no reason)
        hold = currentHold()
        let why = !enabled ? "backup off" : paused ? "paused" : running ? "already running (\(phase))" : needsConsent ? "waiting for consent"
            : hold != nil ? "holds: \(hold!)"
            : Date().timeIntervalSince(lastRun ?? .distantPast) <= 30 ? nil : ""
        if let why, !why.isEmpty, why != lastSkip { lastSkip = why; PerfLog.mark("backup not started: \(why)") }
        guard why == "" else { return }
        lastSkip = nil
        start()
    }
    private var lastSkip: String?

    /// Neues Foto oder Bildschirmfoto, während die App offen ist (LibraryWatcher) → gleich sichern.
    func libraryChanged() {
        guard enabled, !paused, !needsConsent, !hardOff, hold == nil else { return }
        if running { rerun = true } else { start() }
    }

    /// The tidy-up after a finished run (`CoreBridge.backupTidy`); a new run stops it.
    @ObservationIgnored private var tidying: Task<Void, Never>?

    func start() {
        tidying?.cancel(); tidying = nil
        guard !running, !paused else { return }
        hold = currentHold()
        guard hold == nil else { overriding = false; return }
        task = Task {
            // Weiterlaufen, wenn die App in den Hintergrund geht (iOS gibt dafür begrenzt Zeit; was nicht fertig wird,
            // gilt als nicht gesichert und kommt beim nächsten Lauf dran)
            let bg = UIApplication.shared.beginBackgroundTask(withName: "backup") {
                // the short background time is over: stop, unless iOS keeps the backup going (continued task)
                MainActor.assumeIsolated {
                    guard BackupEngine.shared.continued == nil else { return }
                    PerfLog.mark("backup: background time over, stopped (no continued task)")
                    BackupEngine.shared.cancel()
                }
            }
            await run()
            while rerun, !Task.isCancelled { rerun = false; await run() }
            overriding = false   // "Back up now" was for this run
            endContinued()
            UIApplication.shared.endBackgroundTask(bg)
        }
    }

    /// Wie iCloud-Fotos: einen Tag pausieren (laufender Upload stoppt sofort, Nachtlauf wartet).
    func pause(for seconds: TimeInterval = 24 * 3600) {
        pausedUntil = Date(timeIntervalSinceNow: seconds)
        UserDefaults.standard.set(pausedUntil, forKey: "backup.pausedUntil")
        cancel()
        BackgroundUploader.shared.cancelAll()
    }

    #if DEBUG
    /// Simulator: Zustände der Mediathek-Fußzeile ansehen, ohne etwas hochzuladen (FOTOS_BACKUP_DEMO=uploading|paused|done|failed).
    func demo(_ s: String) {
        total = 988; finished = 312; lastRun = Date(timeIntervalSinceNow: -300)
        switch s {
        case "uploading": phase = .uploading
        case "paused": pausedUntil = Date(timeIntervalSinceNow: 3600)
        case "lowpower": hold = .lowPower
        case "warm": hold = .tooWarm
        case "wifi": hold = .wifi
        case "failed": phase = .failed(String(localized: "Server nicht erreichbar"))
        default: total = 0; finished = 0; phase = .done
        }
    }
    #endif

    func resume() {
        pausedUntil = nil
        UserDefaults.standard.removeObject(forKey: "backup.pausedUntil")
        if case .failed = phase { phase = .idle }
        start()
    }

    func cancel() { task?.cancel(); task = nil }

    // MARK: Ablauf

    func run() async {
        guard !running, !hardOff, !paused, !needsConsent else { return }
        problems = []; total = 0; finished = 0; uploaded = 0; duplicates = 0; failed = 0; current = ""
        phase = .scanning
        let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            PerfLog.mark("backup run: no photo access")
            phase = .failed(String(localized: "Kein Zugriff auf Fotos – in den Einstellungen erlauben.")); return
        }
        let api = ImmichClient.shared
        guard let me = try? await api.me() else {
            PerfLog.mark("backup run: server not reachable (me)")
            phase = .failed(String(localized: "Server nicht erreichbar")); return
        }
        loadState(user: me.id)

        let opts = PHFetchOptions()
        opts.includeHiddenAssets = true
        opts.includeAllBurstAssets = true
        // newest first (operator, 2026-12-07): the photos just taken are safe first, an old video waits its turn
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if !fullLibrary, let cutoff = importCutoff { opts.predicate = NSPredicate(format: "creationDate >= %@", cutoff as NSDate) }
        let result = PHAsset.fetchAssets(with: opts)
        var todo: [PHAsset] = []
        result.enumerateObjects { a, _, _ in
            if a.mediaType == .image || a.mediaType == .video, self.state[a.localIdentifier] == nil { todo.append(a) }
        }
        total = todo.count
        PerfLog.mark("backup run: \(todo.count) not backed up\(fullLibrary || importCutoff == nil ? "" : " (after the import cutoff)")")
        let inFlight = await BackgroundUploader.shared.activeLocalIDs()
        background = inFlight.count
        await Self.sweepLeftovers()
        phase = .uploading
        if total > 0 { requestContinued() }

        // Mehrere gleichzeitig: auf langen Strecken mit Paketverlust bringt eine einzelne Verbindung nur einen
        // Bruchteil der Leitung (siehe `parallelUploads`). Reihenfolge bleibt grob nach Aufnahmedatum.
        let list = todo.filter { !inFlight.contains($0.localIdentifier) }   // laufen schon im Hintergrund (frühere Sitzung)
        // v2 (K5b): when switched on and the worker takes them, the core seals and sends batches of up to 10;
        // otherwise v1 below, as before
        if v2Enabled {
            // never a silent v1 run when v2 was asked for: a library meant to be all v2 stays v2 (D42)
            if !list.isEmpty, !(await CoreBridge.v2Uploads()) {
                PerfLog.mark("backup run: v2 uploads not available")
                phase = .failed(String(localized: "Sicherung im neuen Format gerade nicht möglich"))
                return
            }
            PerfLog.mark("backup run (v2): \(list.count) to go")
            await runV2(list)
            PerfLog.mark("backup run ended: \(finished) of \(total) done, \(failed) failed\(Task.isCancelled ? ", stopped" : "")\(paused ? ", paused" : "")")
            Insights.record("backup_run", code: Task.isCancelled ? "stopped" : "done", value: Double(finished))
            current = ""
            lastRun = Date(); UserDefaults.standard.set(lastRun, forKey: "backup.lastRun")
            storedPending = max(0, total - uploaded - duplicates); UserDefaults.standard.set(storedPending, forKey: "backup.pending")
            if phase == .uploading { phase = Task.isCancelled ? .idle : .done }
            if !Task.isCancelled, finished == total { tidying = Task { await CoreBridge.backupTidy() } }
            return
        }
        var next = 0
        var heldVideos: [PHAsset] = []
        func take(videosRunning: Int) -> PHAsset? {
            if videosRunning < Self.parallelVideos, !heldVideos.isEmpty { return heldVideos.removeFirst() }
            while next < list.count {
                let a = list[next]; next += 1
                if a.mediaType == .video, videosRunning >= Self.parallelVideos { heldVideos.append(a); continue }
                return a
            }
            return nil
        }
        await withTaskGroup(of: (video: Bool, stop: Bool).self) { g in
            var active = 0, videos = 0, stop = false
            while true {
                while !stop, !Task.isCancelled,
                      active < (UIApplication.shared.applicationState == .active ? Self.parallelUploads : 1),
                      let a = take(videosRunning: videos) {
                    let v = a.mediaType == .video
                    active += 1; if v { videos += 1 }
                    let lid = a.localIdentifier   // PHAsset ist nicht Sendable → per ID weiterreichen
                    g.addTask { (v, await BackupEngine.shared.backupOne(lid)) }
                }
                guard let r = await g.next() else { break }
                active -= 1; if r.video { videos -= 1 }
                if r.stop { stop = true }
            }
        }
        current = ""
        lastRun = Date(); UserDefaults.standard.set(lastRun, forKey: "backup.lastRun")
        storedPending = max(0, total - uploaded - duplicates); UserDefaults.standard.set(storedPending, forKey: "backup.pending")
        phase = Task.isCancelled ? .idle : .done
    }

    /// v2 backups (K5b), off until switched on on purpose: K5b's Gate 2, then D42 on the emptied test account.
    var v2Enabled = UserDefaults.standard.bool(forKey: "backup.v2") {
        didSet { UserDefaults.standard.set(v2Enabled, forKey: "backup.v2") }
    }

    /// D46's optional daily cap (photos a day); nil = no cap (D45). Its screen comes with the iOS phase.
    var dailyCap: UInt32? { (UserDefaults.standard.object(forKey: "backup.dailyCap") as? Int).map { UInt32(max(0, $0)) } }

    /// One photo of a v2 run: its items (a Live Photo's video first, then the still) and their files.
    private struct V2Group { let lid: String; let name: String; let hidden: Bool; var items: [BackupItem]; var files: [URL] }

    /// v2 (K5b): photos in batches of at most 10 items, sealed and sent by the core.
    /// A batch's size at most (originals): a long video goes alone, photos ten at a time.
    private static let batchBytes = 150 << 20
    private static let batchItems: Int = {
        #if DEBUG
        // Simulator checks: small batches, so preparing-while-sending runs with a handful of photos
        if let n = ProcessInfo.processInfo.environment["FOTOS_TEST_BATCH_ITEMS"].flatMap(Int.init), n > 0 { return min(n, 10) }
        #endif
        return 10
    }()

    /// v2 (K5b): photos in batches of at most 10 items and ~150 MB, sealed and sent by the core. The next batch is
    /// prepared (iCloud downloads, previews) while the one before is sent.
    private func runV2(_ list: [PHAsset]) async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("backup-v2", isDirectory: true)
        // copies of originals a stopped run left behind (one run at a time: nothing here is in use)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var groups: [V2Group] = []
        var count = 0, bytes = 0
        var filling = Date()   // when this batch began: its iCloud downloads and pictures (D42's measurements)
        var sending: Task<Bool, Never>?   // the batch before, on its way while this one is prepared
        _ = Connectivity.shared   // its Wi-Fi monitor reports while the first batch is prepared (`sendV2` asks it)
        /// The batch so far goes once the one before has gone; false: stop (no Wi-Fi, the daily limit, cancelled).
        func flush() async -> Bool {
            if let previous = sending {
                sending = nil
                guard await withTaskCancellationHandler(operation: { await previous.value }, onCancel: { previous.cancel() }) else { return false }
            }
            guard !groups.isEmpty, !Task.isCancelled else { return !Task.isCancelled }
            let batch = groups, preparing = Date().timeIntervalSince(filling)
            groups = []; count = 0; bytes = 0; filling = Date()
            sending = Task { await self.sendV2(batch, preparing: preparing) }
            return true
        }
        for a in list {
            if Task.isCancelled || paused { break }
            let name = PHAssetResource.assetResources(for: a).first?.originalFilename ?? ""
            current = name
            do {
                let started = Date()
                let group = try await prepareV2(a, name: name, in: dir)
                let took = Date().timeIntervalSince(started)
                if took > 10 {   // E2: an original from iCloud can hold a run up for minutes
                    PerfLog.mark(String(format: "v2: one %@ took %.0f s to get ready (%.1f MB)", a.mediaType == .video ? "video" : "photo", took,
                                        Double(group.files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0) }) / 1e6))
                }
                // already in the cloud (another device, the website, a reinstall that lost this phone's record):
                // paired by checksum and never sent again (operator, 2026-12-07: "match")
                if let existing = await alreadyInCloud(group) {
                    state[group.lid] = Entry(remote: existing, edited: nil, editedAt: nil)
                    duplicates += 1; finished += 1
                    PerfLog.mark("v2: already in the cloud, paired by checksum (not sent)")
                    saveState()
                    for f in group.files { try? FileManager.default.removeItem(at: f) }
                    continue
                }
                let size = group.files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0) }
                if !groups.isEmpty, count + group.items.count > Self.batchItems || bytes + size > Self.batchBytes {
                    guard await flush() else {
                        for f in group.files { try? FileManager.default.removeItem(at: f) }
                        break
                    }
                }
                groups.append(group); count += group.items.count; bytes += size
            } catch {
                failed += 1; finished += 1
                problems.append("\(name): \(error.localizedDescription)")
            }
        }
        if !Task.isCancelled, !paused { _ = await flush() }
        if let last = sending {
            if Task.isCancelled || paused { last.cancel() }
            _ = await last.value
        }
        for g in groups { for f in g.files { try? FileManager.default.removeItem(at: f) } }
        sendingBytes = nil
    }

    /// The original (and a Live Photo's video) written to files, with the pictures and metadata the core needs.
    private func prepareV2(_ a: PHAsset, name: String, in dir: URL) async throws -> V2Group {
        let res = PHAssetResource.assetResources(for: a)
        let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
        guard let main = res.first(where: { $0.type == mainType }) else { throw BackupError.noOriginal }
        let allowNetwork = importCutoff.map { (a.creationDate ?? .distantPast) >= $0 } ?? true
        let device = UIDevice.current.identifierForVendor?.uuidString ?? "iphone"
        let created = ISO8601DateFormatter().string(from: a.creationDate ?? Date())
        var files: [URL] = []
        func item(_ r: PHAssetResource, video: Bool, live: UInt32?) async throws -> BackupItem {
            // the original's extension kept: AVFoundation opens a movie by its extension (Gate 2: -11828 without one)
            let named = (r.originalFilename as NSString).pathExtension
            let file = dir.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(named.isEmpty ? UTType(r.uniformTypeIdentifier)?.preferredFilenameExtension ?? "" : named)
            files.append(file)
            try await Self.write(r, to: file, network: allowNetwork)
            let pictures: ImageEngine.Pictures
            var capture = ImageEngine.Capture()
            if video {
                pictures = try await ImageEngine.pictures(videoAt: file)
            } else {
                // a whole photo decoded and scaled: off the main thread, where it made the library stutter (R1)
                (pictures, capture) = try await Task.detached(priority: .utility) {
                    (try ImageEngine.pictures(photoAt: file), ImageEngine.capture(photoAt: file))
                }.value
            }
            // videos and screenshots carry no capture time of their own: the phone's wall clock and zone
            if capture.dateTimeOriginal == nil {
                let local = ImageEngine.capture(at: a.creationDate ?? Date())
                capture.dateTimeOriginal = local.dateTimeOriginal; capture.timeZone = local.timeZone
            }
            return BackupItem(
                path: file.path, fileName: r.originalFilename,
                mime: UTType(r.uniformTypeIdentifier)?.preferredMIMEType ?? "application/octet-stream",
                fileCreatedAt: created, dateTimeOriginal: capture.dateTimeOriginal, timeZone: capture.timeZone,
                width: UInt32(a.pixelWidth), height: UInt32(a.pixelHeight),
                durationMs: video && a.mediaType == .video ? UInt64(max(0, a.duration * 1000)) : nil,
                livePhotoVideo: live, favorite: a.isFavorite, deviceAssetId: a.localIdentifier, deviceId: device,
                thumbhash: pictures.thumbhash, exifJson: capture.exifJSON,
                latitude: a.location?.coordinate.latitude, longitude: a.location?.coordinate.longitude,
                preview: pictures.preview, thumbnail: pictures.thumbnail, micro: pictures.micro)
        }
        var items: [BackupItem] = []
        do {
            if a.mediaSubtypes.contains(.photoLive), let pv = res.first(where: { $0.type == .pairedVideo }) {
                items.append(try await item(pv, video: true, live: nil))
                items.append(try await item(main, video: false, live: 0))   // its video, first in the group
            } else {
                items.append(try await item(main, video: a.mediaType == .video, live: nil))
            }
        } catch {
            for f in files { try? FileManager.default.removeItem(at: f) }
            throw error
        }
        return V2Group(lid: a.localIdentifier, name: name, hidden: a.isHidden, items: items, files: files)
    }

    /// One batch through the core; false = stop the run (the daily cap, no Wi-Fi). One line per batch in the
    /// performance log: sizes, times and results only, never a name (D42).
    private func sendV2(_ groups: [V2Group], preparing: TimeInterval) async -> Bool {
        var items: [BackupItem] = []
        var last: [Int: Int] = [:]   // a photo's answer is its last item's (a Live Photo's still)
        for (g, group) in groups.enumerated() {
            let offset = UInt32(items.count)
            for var it in group.items {
                if let v = it.livePhotoVideo { it.livePhotoVideo = v + offset }
                items.append(it)
            }
            last[items.count - 1] = g
        }
        for g in groups { uploading[g.lid] = 0 }
        defer {
            for g in groups { uploading[g.lid] = nil; for f in g.files { try? FileManager.default.removeItem(at: f) } }
            LocalPending.shared.refresh()
        }
        // a reason to wait (D54) stops before the next batch: the core's own connections can't be held to Wi-Fi
        if let h = currentHold() {
            hold = h
            return false
        }
        let bytes = items.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0) }
        let sending = Date()
        var outcome: BackupOutcome?
        var lastError = ""
        sendingBytes = (0, UInt64(bytes)); sentBefore = 0
        defer { sendingBytes = nil; updateContinued() }
        for attempt in 0..<3 where !Task.isCancelled {
            do {
                outcome = try await CoreBridge.backupBatch(items, dailyCap: dailyCap) { sent, total in
                    Task { @MainActor in BackupEngine.shared.batchProgress(sent: sent, total: total) }
                }
                break
            } catch {
                lastError = error.localizedDescription
                try? await Task.sleep(for: .seconds(2 << attempt))
            }
        }
        let mb = Double(bytes) / 1_048_576, secs = Date().timeIntervalSince(sending)
        PerfLog.mark(String(format: "v2 batch: %d items, %.1f MB; preparing %.0f s, sending %.0f s (%.1f MB/s); new %d, already there %d, failed %d%@",
                            items.count, mb, preparing, secs, mb / max(secs, 0.1), outcome?.created.count ?? 0,
                            outcome?.duplicates.count ?? 0, outcome?.failed.count ?? (Task.isCancelled ? 0 : groups.count),
                            outcome != nil ? "" : Task.isCancelled ? " (interrupted: sent again next run)" : " (batch error)"))
        guard let outcome else {
            if Task.isCancelled { return false }
            failed += groups.count; finished += groups.count
            problems.append(lastError)
            return true
        }
        if outcome.capped {
            phase = .failed(String(localized: "Tageslimit für Sicherungen erreicht"))
            return false
        }
        for r in outcome.created { if let g = last[Int(r.index)] {
            state[groups[g].lid] = Entry(remote: r.value, edited: nil, editedAt: nil); uploaded += 1
            // the worker's create keeps `timeline`: a photo hidden on the iPhone is hidden afterwards
            if groups[g].hidden { try? await ImmichClient.shared.update([r.value], ["visibility": "archive"]) }
        } }
        for r in outcome.duplicates { if let g = last[Int(r.index)] {
            state[groups[g].lid] = Entry(remote: r.value, edited: nil, editedAt: nil); duplicates += 1
        } }
        for r in outcome.failed { if let g = last[Int(r.index)] {
            failed += 1; problems.append("\(groups[g].name): \(r.value)")
        } }
        finished += groups.count
        saveState()
        updateContinued()
        return true
    }

    /// The cloud photo with this photo's checksum, if there is one (its still, for a Live Photo). Nil when the check
    /// cannot be made: the photo is then sent, and the worker's own create still keeps a duplicate out.
    private func alreadyInCloud(_ group: V2Group) async -> String? {
        guard let main = group.items.last else { return nil }
        let path = URL(fileURLWithPath: main.path)
        let started = Date()
        defer {
            let took = Date().timeIntervalSince(started)
            if took > 3 { PerfLog.mark(String(format: "v2: the cloud check took %.0f s", took)) }
        }
        guard let sha1 = try? await Task.detached(priority: .utility, operation: { try Self.sha1(of: path) }).value else { return nil }
        return try? await ImmichClient.shared.bulkUploadCheck(id: group.lid, checksum: sha1)
    }

    /// The core's report for the batch on its way: bytes sent, the speed over the last half minute, the system view.
    func batchProgress(sent: UInt64, total: UInt64) {
        guard sendingBytes != nil else { return }
        sendingBytes = (sent, total)
        let now = Date()
        speedSamples = (speedSamples + [(now, sentBefore + sent)]).filter { now.timeIntervalSince($0.at) < 30 }
        if let first = speedSamples.first, let last = speedSamples.last, last.at.timeIntervalSince(first.at) > 2, last.bytes > first.bytes {
            speed = Double(last.bytes - first.bytes) / last.at.timeIntervalSince(first.at)
        }
        updateContinued()
    }

    /// Ein Objekt des Laufs sichern und zählen. true = Lauf anhalten (pausiert/abgebrochen).
    private func backupOne(_ lid: String) async -> Bool {
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: nil).firstObject else { return false }
        let name = PHAssetResource.assetResources(for: a).first?.originalFilename ?? ""
        current = name
        uploading[lid] = 0
        defer { uploading[lid] = nil; LocalPending.shared.refresh() }
        do {
            if let r = try await backup(a) {
                let (id, edited, isNew) = r
                state[lid] = Entry(remote: id, edited: edited, editedAt: edited != nil ? a.modificationDate : nil)
                if isNew { uploaded += 1 } else { duplicates += 1 }
                saveState()
            }
        } catch is CancellationError {
            return true
        } catch let e as URLError where e.code == .cancelled {
            return true   // Pausieren bricht den laufenden Upload ab – kein Fehler, das Objekt kommt beim nächsten Lauf dran
        } catch {
            failed += 1
            problems.append("\(name): \(error.localizedDescription)")
        }
        finished += 1
        return false
    }

    /// Ein Objekt sichern → (Server-ID, ID der bearbeiteten Fassung, neu hochgeladen?) oder nil = übersprungen.
    private func backup(_ a: PHAsset) async throws -> (String, String?, Bool)? {
        let res = PHAssetResource.assetResources(for: a)
        let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
        guard let main = res.first(where: { $0.type == mainType }) else { throw BackupError.noOriginal }
        // Vor dem Import liegt alles schon auf dem Server: nie aus iCloud nachladen, nur Lokales prüfen.
        let allowNetwork = importCutoff.map { (a.creationDate ?? .distantPast) >= $0 } ?? true

        // Live Photo: zuerst das Video, damit das Foto darauf zeigen kann.
        var liveID: String?
        if a.mediaSubtypes.contains(.photoLive), let pv = res.first(where: { $0.type == .pairedVideo }) {
            liveID = try await send(pv, of: a, network: allowNetwork, extra: [:], kind: "live").id
        }
        var extra: [String: String] = [:]
        if let liveID { extra["livePhotoVideoId"] = liveID }
        if a.isFavorite { extra["isFavorite"] = "true" }
        if a.isHidden { extra["visibility"] = "archive" }
        if a.mediaType == .video { extra["duration"] = String(Int(a.duration * 1000)) }
        // Bildschirmfotos (PNG) und Videos tragen keine Zeitzone → Immich zeigte sonst UTC (wie beim iCloud-Import).
        let local = Self.needsLocalDate(a, main) ? Self.localISO(a.creationDate ?? Date()) : nil
        let r = try await send(main, of: a, network: allowNetwork, extra: extra, localDate: local)

        // Originals only (SPEC D30): an edit made in Apple's Photos is not sent.
        return (r.id, nil, r.isNew)
    }

    /// Datei in den Zwischenordner holen, Prüfsumme bilden, beim Server nachfragen, ggf. hochladen.
    private func send(_ res: PHAssetResource, of a: PHAsset, network: Bool, extra: [String: String],
                      name: String? = nil, kind: String = "main", localDate: String? = nil) async throws -> (id: String, isNew: Bool) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try await Self.write(res, to: file, network: network)
        let sha1 = try await Task.detached { try Self.sha1(of: file) }.value
        let api = ImmichClient.shared
        if let existing = try await api.bulkUploadCheck(id: a.localIdentifier, checksum: sha1) { return (existing, false) }
        // Von Fotos gerenderte Bearbeitungen (fullSizePhoto) tragen oft gar kein Aufnahmedatum → Immich nähme UTC.
        var localDate = localDate
        if localDate == nil, kind != "live", a.mediaType == .image, !Self.fileHasTimeZone(file) {
            localDate = Self.localISO(a.creationDate ?? Date())
        }
        let created = ISO8601DateFormatter().string(from: a.creationDate ?? Date())
        let modified = ISO8601DateFormatter().string(from: a.modificationDate ?? a.creationDate ?? Date())
        var fields = ["fileCreatedAt": created, "fileModifiedAt": modified, "filename": name ?? res.originalFilename]
        fields.merge(extra) { $1 }
        // Rumpf an einem festen Ort: die Hintergrund-Übertragung braucht ihn, auch wenn die App inzwischen weg ist
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("backup-uploads")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = dir.appendingPathComponent(UUID().uuidString)
        let req: URLRequest
        do {
            req = try api.prepareUpload(file: file, filename: name ?? res.originalFilename, uti: res.uniformTypeIdentifier,
                                        fields: fields, checksum: sha1, expensive: !wifiOnly || overriding, body: body)
        } catch { try? FileManager.default.removeItem(at: body); throw error }
        try? FileManager.default.removeItem(at: file)   // Platz sparen: ab hier zählt nur noch der Rumpf
        let meta = BackgroundUploader.Meta(user: stateUser, localID: a.localIdentifier, kind: kind, body: body.path,
                                           localDate: localDate, checksum: sha1)
        let r = try await BackgroundUploader.shared.upload(req, body: body, meta: meta)
        // the worker's upload ignores `visibility`: a photo hidden on the iPhone is hidden afterwards
        if a.isHidden, r.status != "duplicate" { try? await api.update([r.id], ["visibility": "archive"]) }
        return (r.id, r.status != "duplicate")
    }

    /// Zwischenkopien wegräumen, die ein früherer Lauf nicht mehr löschen konnte: Beendet iOS die App mitten im
    /// Kopieren oder Prüfsummenbilden, läuft kein `defer` – ein 5,4-GB-Video ließ so 26 Kopien liegen (141 GB, 07.11.2026).
    nonisolated static func sweepLeftovers() async {
        let active = await BackgroundUploader.shared.activeBodies()
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
            func files(_ dir: URL) -> [URL] {
                ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [])
                    .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            }
            let dayAgo = Date().addingTimeInterval(-24 * 3600)
            for f in files(fm.temporaryDirectory) {
                let n = f.lastPathComponent
                // „backup-…“ legt nur `send` an; aufgeräumt wird vor dem Start eines Laufs → alles Vorhandene ist verwaist.
                // „upload-…“ kann gerade vom Kürzen im Editor stammen → nur Altes löschen.
                let old = ((try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) < dayAgo
                if n.hasPrefix("backup-") || (n.hasPrefix("upload-") && old) { try? fm.removeItem(at: f) }
            }
            // Rümpfe, die zu keiner laufenden Hintergrund-Übertragung mehr gehören (App starb vor dem Start der Übertragung)
            let bodies = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("backup-uploads")
            for f in files(bodies) where !active.contains(f.lastPathComponent) { try? fm.removeItem(at: f) }
        }.value
    }

    /// The original into `url`. Cancellable: a stopped run used to wait here for good on an iCloud download (`writeData`
    /// cannot be cancelled), so the engine stayed "running" and no later run began (E2: no batch for a day).
    /// PhotoKit calls the handlers below on its own queues: they are `@Sendable`, so not tied to the main actor (one
    /// made inside the main actor's code is checked to run there, and the backup crashed on its first photo, 2026-12-10).
    private static func write(_ res: PHAssetResource, to url: URL, network: Bool) async throws {
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = network
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw BackupError.noOriginal }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let manager = PHAssetResourceManager.default()
        let request = DataRequest()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let id = manager.requestData(for: res, options: o, dataReceivedHandler: { @Sendable data in
                    do { try file.write(contentsOf: data) } catch { request.fail(error) }
                }, completionHandler: { @Sendable err in
                    if let err { c.resume(throwing: network ? err : BackupError.onlyInICloud) }
                    else if let failed = request.failure { c.resume(throwing: failed) } else { c.resume() }
                })
                if request.started(id) { manager.cancelDataRequest(id) }   // cancelled before it began
            }
        } onCancel: {
            if let id = request.cancel() { manager.cancelDataRequest(id) }
        }
    }

    /// A PhotoKit data request that a task's cancellation can stop, whichever comes first.
    private final class DataRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var id: PHAssetResourceDataRequestID?
        private var cancelled = false
        private var error: Error?
        /// true: cancelled already, stop it now.
        func started(_ id: PHAssetResourceDataRequestID) -> Bool { lock.withLock { self.id = id; return cancelled } }
        func cancel() -> PHAssetResourceDataRequestID? { lock.withLock { cancelled = true; return id } }
        func fail(_ error: Error) { lock.withLock { self.error = self.error ?? error } }
        var failure: Error? { lock.withLock { error } }
    }

    /// Dateien ohne Zeitzone (Videos, Bildschirmfotos, PNG) – sonst zeigt Immich UTC. Gilt auch für bearbeitete Fassungen.
    static func needsLocalDate(_ a: PHAsset, _ res: PHAssetResource) -> Bool {
        a.mediaType == .video || a.mediaSubtypes.contains(.photoScreenshot) || res.uniformTypeIdentifier == "public.png"
    }

    /// Trägt das Bild Aufnahmedatum und Zeitzonen-Versatz in den EXIF-Daten?
    nonisolated static func fileHasTimeZone(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] else { return false }
        return exif[kCGImagePropertyExifDateTimeOriginal] != nil && exif[kCGImagePropertyExifOffsetTimeOriginal] != nil
    }

    /// Zeitpunkt mit Zeitzonen-Versatz des iPhones, z. B. 2026-11-05T00:20:01+01:00.
    static func localISO(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.timeZone = .current; f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    nonisolated private static func sha1(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var sha = Insecure.SHA1()
        try h.forEachChunk { sha.update(data: $0) }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Ergebnis einer Hintergrund-Übertragung, deren Ende die App nicht mehr selbst erlebt hat (beendet/eingefroren).
    /// Nur das Hauptobjekt ohne bearbeitete Fassung wird direkt übernommen; alles andere holt der nächste Lauf nach
    /// (der Server erkennt die Datei dann an der Prüfsumme, es wird nichts doppelt geladen).
    func adopt(_ r: ImmichClient.UploadResult, meta: BackgroundUploader.Meta) async {
        PerfLog.mark("Hintergrund-Übertragung fertig (\(meta.kind))")
        background = max(0, background - 1)
        guard meta.kind == "main", !meta.user.isEmpty else { return }
        loadState(user: meta.user)
        guard state[meta.localID] == nil else { return }
        let a = PHAsset.fetchAssets(withLocalIdentifiers: [meta.localID], options: nil).firstObject
        let edited = a.map { PHAssetResource.assetResources(for: $0).contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo } } ?? false
        guard !edited else { return }
        state[meta.localID] = Entry(remote: r.id, edited: nil)
        saveState()
        if a?.isHidden == true, r.status != "duplicate" { try? await ImmichClient.shared.update([r.id], ["visibility": "archive"]) }
        if let p = storedPending, p > 0 { storedPending = p - 1; UserDefaults.standard.set(p - 1, forKey: "backup.pending") }
    }

    // MARK: Gedächtnis (je Server-Nutzer, damit Test- und echtes Konto getrennt bleiben)

    private var stateURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("backup-\(stateUser).json")
    }
    private func loadState(user: String) {
        guard user != stateUser else { return }
        stateUser = user
        state = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: stateURL))) ?? [:]
    }
    private func saveState() {
        if let d = try? JSONEncoder().encode(state) { try? d.write(to: stateURL, options: .atomic) }
    }
    var backedUpCount: Int { state.count }
    /// Für die Mediathek: Sicherungsstand dieses Kontos kennen, ohne einen Lauf zu starten
    func useAccount(_ user: String) { if !user.isEmpty { loadState(user: user) } }
    func remoteID(forLocal lid: String) -> String? { state[lid]?.remote }
    /// Every phone photo already backed up, for the library's merge (D48): the map as it is (copy on write, no work on
    /// the main thread); the merge reads it off the main thread.
    var backedUp: [String: Entry] { state }
    /// Server-ID der zuletzt gesicherten bearbeiteten Fassung (liegt oben auf dem Stapel, das Original darunter).
    func editedID(forLocal lid: String) -> String? { state[lid]?.edited }

    /// Nach dem Löschen auf dem iPhone die lokalen IDs vergessen.
    func forget(_ localIDs: [String]) {
        for id in localIDs { state[id] = nil }
        saveState()
    }

    enum BackupError: LocalizedError {
        case noOriginal, onlyInICloud
        var errorDescription: String? {
            switch self {
            case .noOriginal: String(localized: "Kein Original gefunden")
            case .onlyInICloud: String(localized: "Liegt nur in iCloud (nicht auf dem iPhone)")
            }
        }
    }
}
