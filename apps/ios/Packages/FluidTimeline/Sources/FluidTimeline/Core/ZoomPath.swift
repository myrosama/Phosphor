import CoreGraphics
import Foundation

/// The route an anchored photo takes through every zoom level.
///
/// At each level the anchor is assigned the column underneath the finger. Its leading edge
/// at the level's resting pitch becomes a knot, and between knots the edge moves linearly
/// with pitch. Because the finger is inside the anchor's cell at both ends of every segment,
/// linearity keeps it inside the cell the whole way: the photo never slips out from under
/// the finger, and it always arrives exactly on a column.
public struct ZoomPath: Sendable {
    public let anchor: Int
    public let columns: [Int]
    public let phases: [Int]
    public let pitches: [CGFloat]
    /// Screen x the grid scales about when pulled past the densest or sparsest level.
    public internal(set) var focusX: CGFloat

    /// - Parameters:
    ///   - anchor: The item being zoomed.
    ///   - focus: The finger position in the viewport.
    ///   - startLevel: The level the grid rests on; its phase is left untouched.
    public init(anchor: Int, focus: CGPoint, levels: [GridLevel], pitches: [CGFloat], startLevel: Int, startPhase: Int) {
        self.anchor = anchor
        self.pitches = pitches
        focusX = focus.x

        var columns: [Int] = []
        var phases: [Int] = []
        for (k, level) in levels.enumerated() {
            let n = level.columns
            if k == startLevel {
                columns.append(GridLayout.mod(anchor + startPhase, n))
                phases.append(GridLayout.mod(startPhase, n))
                continue
            }
            // Close to the start of the library the first row would come on screen with
            // holes in it, so fall back to the natural, gap-free arrangement.
            let rowsAbove = CGFloat(anchor / n)
            if rowsAbove * pitches[k] <= focus.y + 2 * pitches[k] {
                columns.append(anchor % n)
                phases.append(0)
            } else {
                let column = MotionMath.clamp(Int((focus.x / pitches[k]).rounded(.down)), 0...(n - 1))
                columns.append(column)
                phases.append(GridLayout.phase(placing: anchor, inColumn: column, of: n))
            }
        }
        self.columns = columns
        self.phases = phases
    }

    /// Leading edge of the anchor's cell, in viewport coordinates.
    public func anchorX(atPitch p: CGFloat) -> CGFloat {
        func knot(_ k: Int) -> CGFloat { CGFloat(columns[k]) * pitches[k] }
        let last = pitches.count - 1
        if p <= pitches[0] { return focusX - (focusX - knot(0)) * p / pitches[0] }
        if p >= pitches[last] { return focusX - (focusX - knot(last)) * p / pitches[last] }
        let k = segment(containing: p)
        let t = (p - pitches[k]) / (pitches[k + 1] - pitches[k])
        return MotionMath.lerp(knot(k), knot(k + 1), t)
    }

    /// Index of the last level whose resting pitch is at or below `p`.
    func segment(containing p: CGFloat) -> Int {
        var k = 0
        while k + 2 < pitches.count, pitches[k + 1] <= p { k += 1 }
        return k
    }
}

/// How visible the sparser of two neighbouring levels is while zooming between them.
public enum Crossfade {
    /// Fraction of the way (in log-zoom) at which the sparser level starts to appear.
    static let onset: CGFloat = 0.4

    /// - Parameter progress: 0 at the denser level's resting zoom, 1 at the sparser one's,
    ///   linear in the logarithm of the pitch.
    public static func opacity(progress: CGFloat) -> CGFloat {
        let t = MotionMath.progress(progress, from: onset, to: 1)
        return t * t
    }

    public static func opacity(pitch: CGFloat, from dense: CGFloat, to sparse: CGFloat) -> CGFloat {
        guard dense > 0, sparse > dense, pitch > 0 else { return pitch >= sparse ? 1 : 0 }
        return opacity(progress: log(pitch / dense) / log(sparse / dense))
    }
}
