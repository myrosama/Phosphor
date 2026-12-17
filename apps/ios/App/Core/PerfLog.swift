import Foundation
import UIKit
import QuartzCore
import FluidTimeline

/// Leistungsprotokoll – läuft auch in der installierten App, damit Ruckeln auf dem echten iPhone messbar ist:
/// Hänger des Hauptthreads ab 250 ms und Ruckler beim Scrollen/Zoomen (zu spät gezeichnete Bilder, „Hitches“).
/// Datei in Application Support/leistung.log, teilbar unter „Backup & Offline“.
enum PerfLog {
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("leistung.log")
    private static let t0 = Date()
    private static let queue = DispatchQueue(label: "perflog", qos: .utility)
    /// Was gerade zu sehen ist / passiert (vom Hauptthread gesetzt, vom Wächter gelesen)
    nonisolated(unsafe) private static var screen = "Start"
    nonisolated(unsafe) private static var activity = ""

    @MainActor static func start() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = t0
        trim()
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        var sys = utsname(); uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        write("=== Start \(Date().formatted(.dateTime.day().month().hour().minute().locale(Locale(identifier: "de_DE")))) · \(model) · iOS \(UIDevice.current.systemVersion) · App \(version) ===")
        Thread.detachNewThread {
            Thread.current.name = "Hänger-Wächter"
            while true {
                let sem = DispatchSemaphore(value: 0)
                let start = Date()
                DispatchQueue.main.async { sem.signal() }
                if sem.wait(timeout: .now() + 0.25) == .timedOut {
                    sem.wait()
                    let ms = Date().timeIntervalSince(start) * 1000
                    // nicht im Hintergrund zählen (iOS friert die App dort ein)
                    if ms < 30_000 {
                        line(String(format: "HÄNGER %.0f ms", ms))
                        Insights.record("hang", screen: Insights.screen(screen), value: ms.rounded())
                    }
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    static func setScreen(_ s: String) {
        if s != screen, let named = Insights.screen(s) { Insights.record("screen", screen: named) }
        screen = s
    }
    static func mark(_ s: String) { line(s) }
    /// A step on the main thread that took more than 30 ms (R1: what follows a backup batch).
    static func slow(_ what: String, since start: Date) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        if ms > 30 { line("slow: \(what) \(ms) ms") }
    }

    private static func line(_ s: String) {
        let ctx = activity.isEmpty ? screen : "\(screen), \(activity)"
        write(String(format: "%7.2fs %@ · %@", Date().timeIntervalSince(t0), s, ctx))
    }

    private static func write(_ s: String) {
        queue.async {
            let d = Data((s + "\n").utf8)
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
            else { try? d.write(to: url) }
        }
    }

    /// Datei klein halten: über 400 KB nur die letzten 200 KB behalten.
    private static func trim() {
        guard let d = try? Data(contentsOf: url), d.count > 400_000 else { return }
        var tail = d.suffix(200_000)
        if let nl = tail.firstIndex(of: 10) { tail = tail[(nl + 1)...] }
        try? Data(tail).write(to: url)
    }

    static func clear() { queue.async { try? Data().write(to: url) } }

    // MARK: Ruckler-Messung

    @MainActor private static let meter = HitchMeter()
    /// Scrollen/Zoomen beginnt (`what` erscheint im Protokoll).
    @MainActor static func motionBegan(_ what: String) {
        if activity.isEmpty { _ = TimelineView.takeEmptyCells(); _ = TimelineView.takeFrameCosts() }   // this gesture's only
        activity = what
        meter.begin(what)
    }
    @MainActor static func motionEnded() {
        // "leer": cells the GPU drew without their square (grey); 0 once the phone's packs hold the library
        // "Takt": the timeline's main-thread time per frame (tiles, labels and the GPU base), "GPU": the GPU base's part
        if let r = meter.end() { line(r + " · leer \(TimelineView.takeEmptyCells()) · \(TimelineView.takeFrameCosts())") }
        activity = ""
    }
}

/// Misst, wie viele Bilder beim Scrollen zu spät kamen (wie Apples „Hitch-Rate“ in ms pro Sekunde).
@MainActor
private final class HitchMeter: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var started: CFTimeInterval = 0
    private var hitch: CFTimeInterval = 0
    private var longest: CFTimeInterval = 0
    private var frames = 0
    private var what = ""
    /// The main thread's longest busy stretch (from waking to going back to sleep): a long one means the lag is work on
    /// the main thread, a short one while frames still come late means it is the GPU's drawing (the log's "Haupt").
    private var busy: CFRunLoopObserver?
    private var wokeAt: CFTimeInterval = 0
    private var busiest: CFTimeInterval = 0

    func begin(_ w: String) {
        what = w
        guard link == nil else { return }
        hitch = 0; longest = 0; frames = 0; last = 0; busiest = 0; wokeAt = 0
        started = CACurrentMediaTime()
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue,
                                                          true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting { self.wokeAt = now }
                else if self.wokeAt > 0 { self.busiest = max(self.busiest, now - self.wokeAt); self.wokeAt = 0 }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        busy = observer
        wokeAt = started   // begun mid-turn (a tap's handler): this turn's work counts too
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick(_ l: CADisplayLink) {
        defer { last = l.timestamp }
        guard last > 0 else { return }
        let dt = l.timestamp - last, frame = l.targetTimestamp - l.timestamp
        frames += 1
        longest = max(longest, dt)
        if frame > 0, dt > frame * 1.5 { hitch += dt - frame }
    }

    func end() -> String? {
        guard let l = link else { return nil }
        l.invalidate(); link = nil
        if let busy { CFRunLoopRemoveObserver(CFRunLoopGetMain(), busy, .commonModes); self.busy = nil }
        let dur = CACurrentMediaTime() - started
        guard dur > 0.3, frames > 10 else { return nil }
        let rate = hitch * 1000 / dur
        // unter 5 ms/s merkt man nichts (Apple: „gut“) – dann nur kurz
        return String(format: "%@ %.1f s · Ruckler %.0f ms/s · längstes Bild %.0f ms · Haupt max %.0f ms%@", what, dur, rate,
                      longest * 1000, busiest * 1000, rate >= 10 ? " · RUCKELT" : "")
    }
}

#if DEBUG
/// UI tests (`-DCDumpAnimations YES`): which layers keep animating, every 3 s, into the log. XCUITest waited 30 s for
/// the app to idle whenever the Months page was hidden (2026-12-18), with nothing moving on screen.
@MainActor enum AnimationProbe {
    static func start() {
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in MainActor.assumeIsolated { dump() } }
    }

    private static func dump() {
        var found: [String] = []
        func walk(_ layer: CALayer, _ path: String) {
            let name = layer.delegate.map { String(describing: type(of: $0)) } ?? String(describing: type(of: layer))
            if let keys = layer.animationKeys(), !keys.isEmpty {
                found.append("\(path)/\(name) [\(keys.joined(separator: ","))] hidden \(layer.isHidden) opacity \(layer.opacity)")
            }
            for sub in layer.sublayers ?? [] { walk(sub, String(name.prefix(24))) }
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { walk(window.layer, "w") }
        }
        PerfLog.mark("animating: " + (found.isEmpty ? "none" : "\(found.count): " + found.prefix(6).joined(separator: " | ")))
    }
}
#endif
