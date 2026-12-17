import FluidTimeline
import Synchronization
import UIKit

/// Fills the grid's squares (the phone's packs, `TimelineView.fillSquares`) ahead of time: a few seconds after the app
/// comes to the front, when Wi-Fi comes back, and in the night task. Phone photos on any network, cloud-only ones on
/// Wi-Fi only (a new phone's cloud squares are hundreds of MB; the phone's log 2026-12-17: on mobile data at launch, no
/// square was filled at all and the year level's first visit stuttered while the grid asked for them); waits
/// while the finger moves; never on a hot phone or in Low Power Mode; a daytime run stops when the app leaves the
/// screen; nothing runs past the night task's end. The next run continues where one stopped.
@MainActor
enum SquareFiller {
    private static var task: Task<Void, Never>?
    /// Kicked while a run went on (Wi-Fi came back): one more run when it ends, for the cloud-only squares it skipped.
    private static var again = false
    /// Read by the repack off the main thread. `halt` stops the run going; `expired` (iOS's deadline for the night
    /// task) also keeps the rest of the night's chain from starting, until the next night task arms it again.
    nonisolated private static let halt = Atomic<Bool>(false)
    nonisolated private static let expired = Atomic<Bool>(false)

    /// Wi-Fi came back: the cloud-only squares the fill skipped off Wi-Fi, now or after the run going on.
    static func wifiReturned() {
        if task != nil { again = true } else { kick() }
    }

    static func kick(night: Bool = false) {
        guard task == nil, !OfflineSync.deviceStrained, !(night && expired.load(ordering: .relaxed)) else { return }
        halt.store(false, ordering: .relaxed)
        task = Task {
            if !night { try? await Task.sleep(for: .seconds(5)) }   // after the launch's own work
            let start = Date()
            let n = await TimelineView.fillSquares(pause: { OfflineSync.shared.isUserBusy }, stop: {
                halt.load(ordering: .relaxed) || OfflineSync.deviceStrained || (!night && UIApplication.shared.applicationState == .background)
            }, skip: { id in
                // drawn from the cloud: its picture is a download
                !Connectivity.shared.onWiFi && !id.hasPrefix(LocalPending.prefix) && LocalPending.shared.phoneCopies[id] == nil
            })
            if n > 0 { PerfLog.mark(String(format: "packs: %d squares filled in %.0f s", n, Date().timeIntervalSince(start))) }
            task = nil
            if again, !night, !halt.load(ordering: .relaxed) { again = false; kick() }
        }
    }

    static func stop() { halt.store(true, ordering: .relaxed); again = false }

    /// The night task begins: its chain may run.
    static func armNight() { expired.store(false, ordering: .relaxed) }

    /// iOS's deadline for the night task: the running step stops and none after it starts.
    static func expire() {
        expired.store(true, ordering: .relaxed)
        stop()
    }

    /// The night task, after the fill: the packs rewritten in timeline order when gaps or disorder are worth it.
    static func repack() async {
        guard !expired.load(ordering: .relaxed) else { return }
        let start = Date()
        if await TimelineView.repackSquares(stop: { halt.load(ordering: .relaxed) || expired.load(ordering: .relaxed) }) {
            PerfLog.mark(String(format: "packs: repacked in %.0f s", Date().timeIntervalSince(start)))
        }
    }

    /// The night task: fill until done or stopped (iOS's deadline).
    static func runAndWait() async {
        if task != nil { stop(); await task?.value }
        kick(night: true)
        await task?.value
    }
}
