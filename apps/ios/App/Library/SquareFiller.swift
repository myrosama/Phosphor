import FluidTimeline
import Synchronization
import UIKit

/// Fills the grid's squares (the phone's packs, `TimelineView.fillSquares`) ahead of time: a few seconds after the app
/// comes to the front, and in the night task. Waits while the finger moves; never on a hot phone or in Low Power Mode;
/// a daytime run stops when the app leaves the screen. The next run continues where one stopped.
@MainActor
enum SquareFiller {
    private static var task: Task<Void, Never>?
    /// Read by the repack off the main thread.
    nonisolated private static let halt = Atomic<Bool>(false)

    static func kick(night: Bool = false) {
        guard task == nil, !OfflineSync.deviceStrained else { return }
        halt.store(false, ordering: .relaxed)
        task = Task {
            if !night { try? await Task.sleep(for: .seconds(5)) }   // after the launch's own work
            let start = Date()
            let n = await TimelineView.fillSquares(pause: { OfflineSync.shared.isUserBusy }, stop: {
                halt.load(ordering: .relaxed) || OfflineSync.deviceStrained || (!night && UIApplication.shared.applicationState == .background)
            })
            if n > 0 { PerfLog.mark(String(format: "packs: %d squares filled in %.0f s", n, Date().timeIntervalSince(start))) }
            task = nil
        }
    }

    static func stop() { halt.store(true, ordering: .relaxed) }

    /// The night task, after the fill: the packs rewritten in timeline order when gaps or disorder are worth it.
    static func repack() async {
        let start = Date()
        if await TimelineView.repackSquares(stop: { halt.load(ordering: .relaxed) }) {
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
