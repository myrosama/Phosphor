#if canImport(UIKit)
import UIKit

/// Calls back once per frame while running, at the highest rate the display offers.
@MainActor
final class DisplayLinkDriver {
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private let onFrame: (TimeInterval) -> Void

    /// Lets tests and recordings supply the clock: while set, running drivers advance only
    /// when `stepAll` is called.
    static var isManual = false
    private static let running = NSHashTable<DisplayLinkDriver>.weakObjects()

    static func stepAll(by elapsed: TimeInterval) {
        for driver in running.allObjects { driver.onFrame(elapsed) }
    }

    /// - Parameter onFrame: Receives the time since the previous frame.
    init(onFrame: @escaping (TimeInterval) -> Void) { self.onFrame = onFrame }

    var isRunning: Bool { link != nil || Self.running.contains(self) }

    func start() {
        guard !isRunning else { return }
        if Self.isManual {
            Self.running.add(self)
            return
        }
        let link = CADisplayLink(target: Proxy(self), selector: #selector(Proxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        lastTimestamp = nil
    }

    func stop() {
        Self.running.remove(self)
        link?.invalidate()
        link = nil
        lastTimestamp = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        // Aim for when this frame will be on screen, and never leap after a stall.
        let elapsed = lastTimestamp.map { link.targetTimestamp - $0 } ?? (link.targetTimestamp - link.timestamp)
        lastTimestamp = link.targetTimestamp
        onFrame(min(max(elapsed, 0), 1 / 20))
    }

    /// Breaks the retain cycle between the display link and its owner.
    @MainActor private final class Proxy: NSObject {
        weak var owner: DisplayLinkDriver?
        init(_ owner: DisplayLinkDriver) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { return link.invalidate() }
            owner.tick(link)
        }
    }
}
#endif
