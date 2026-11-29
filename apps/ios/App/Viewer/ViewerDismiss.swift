import SwiftUI
import UIKit

/// Ist das gerade gezeigte Foto gezoomt? (setzt `ZoomScroll`) – dann gehört Wischen dem Foto, nicht dem Schließen.
@MainActor enum ViewerZoom { static var zoomed = false }

/// Wischen nach unten zum Schließen wie in Fotos – selbst gebaut (GitHub #59), am Wurzel-View der Einzelansicht.
struct ViewerDismissGesture: UIViewRepresentable {
    let changed: (CGSize) -> Void
    let ended: (CGSize, CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> Probe {
        let v = Probe()
        v.isUserInteractionEnabled = false
        v.coordinator = context.coordinator
        context.coordinator.parent = self
        return v
    }
    func updateUIView(_ v: Probe, context: Context) { context.coordinator.parent = self }

    final class Probe: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let c = coordinator, c.pan == nil, window != nil else { return }
            // the probe takes no touches itself: the pan goes on the viewer's root view
            var host = superview
            while let v = host, !(v.next is UIViewController), let up = v.superview, !(up is UIWindow) { host = up }
            let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
            pan.delegate = c
            pan.maximumNumberOfTouches = 1
            host?.addGestureRecognizer(pan)
            c.pan = pan
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ViewerDismissGesture?
        weak var pan: UIPanGestureRecognizer?

        @objc func pan(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            switch g.state {
            case .changed: parent?.changed(CGSize(width: t.x, height: max(0, t.y)))
            case .ended, .cancelled, .failed: parent?.ended(CGSize(width: t.x, height: max(0, t.y)), g.velocity(in: g.view))
            default: break
            }
        }
        /// Nur senkrecht nach unten und nur ungezoomt – seitlich bleibt Blättern, gezoomt bleibt Schieben.
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let p = g as? UIPanGestureRecognizer, !ViewerZoom.zoomed else { return false }
            let v = p.velocity(in: p.view)
            return v.y > 0 && v.y > abs(v.x) * 1.2
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { true }
    }
}
