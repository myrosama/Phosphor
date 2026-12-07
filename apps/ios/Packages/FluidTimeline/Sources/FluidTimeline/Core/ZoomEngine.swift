import CoreGraphics
import Foundation

/// The whole zoom interaction as plain values: no views, no gestures, no clock.
///
/// The engine answers one question, "where does each level's grid go on screen right now?",
/// for all three states of the interaction:
///
/// - **resting** on a level, where the scroll offset is the only input;
/// - **tracking** a pinch, where the anchor photo follows the finger;
/// - **settling**, where the scroll view already holds the final offset and the engine adds
///   a decaying residual on top. Scrolling during a settle therefore just works.
public struct ZoomEngine: Sendable {
    /// Where to draw one level.
    public struct Placement: Equatable, Sendable {
        public var level: Int
        public var layout: GridLayout
        /// Viewport position of the cell at row 0, column 0.
        public var origin: CGPoint
        /// Current distance between neighbouring tiles.
        public var pitch: CGFloat
        /// `pitch` relative to the level's resting pitch.
        public var scale: CGFloat
        public var opacity: CGFloat
        /// Whether columns outside the grid repeat their row instead of staying empty.
        public var wraps: Bool
    }

    public enum Phase: Equatable, Sendable { case resting, tracking, settling }

    // MARK: Configuration

    public private(set) var levels: [GridLevel] = []
    public private(set) var pitches: [CGFloat] = []
    public private(set) var viewport: CGSize = .zero
    public private(set) var itemCount = 0
    public var topInset: CGFloat = 0
    public var bottomInset: CGFloat = 0
    public var spring: Spring = .zoomSettle

    // MARK: State

    public private(set) var phase: Phase = .resting
    /// The level being rested on, or settled towards.
    public private(set) var level = 0
    /// Phase of the resting level; see ``GridLayout/phase``.
    public private(set) var levelPhase = 0
    /// The scroll view's current offset. Set this before asking for placements.
    public var contentOffsetY: CGFloat = 0

    private var path: ZoomPath?
    private var logPitch = SpringValue(0)
    /// Vertical distance between the anchor and where it will rest, in two parts: one that
    /// closes in step with the zoom, and one that springs shut (and carries finger velocity).
    private var zoomDrift: CGFloat = 0
    private var drift = SpringValue(0)
    private var releasePitch: CGFloat = 0
    /// Finger position, in rows, measured from the top of the anchor's row.
    private var grip: CGFloat = 0
    private var focusY: CGFloat = 0
    private var rawStart: CGFloat = 0
    private var trackingStart: CGFloat = 0

    /// How far past the last level a pinch can pull, in log-scale.
    private static let overzoomLimit: CGFloat = 0.22
    /// Below this distance (in log-scale) a settle counts as finished for re-anchoring.
    private static let reanchorThreshold: CGFloat = 0.02

    public init() {}

    // MARK: - Setup

    /// Applies a new size, set of levels or item count. Any zoom in flight is ended.
    public mutating func configure(levels: [GridLevel], viewport: CGSize, itemCount: Int, level: Int) {
        precondition(!levels.isEmpty, "The timeline needs at least one level")
        self.levels = levels
        self.viewport = viewport
        self.itemCount = itemCount
        pitches = levels.map { $0.pitch(forWidth: viewport.width) }
        let newLevel = MotionMath.clamp(level, 0...(levels.count - 1))
        if newLevel != self.level || levelPhase >= levels[newLevel].columns { levelPhase = 0 }
        self.level = newLevel
        path = nil
        phase = .resting
    }

    public mutating func resetPhase() {
        guard phase == .resting else { return }
        levelPhase = 0
    }

    // MARK: - Resting geometry

    public func layout(forLevel k: Int) -> GridLayout {
        GridLayout(itemCount: itemCount, columns: levels[k].columns,
                   phase: path?.phases[k] ?? (k == level ? levelPhase : 0),
                   hidesIncompleteRows: levels[k].isOverview)
    }

    public var restingLayout: GridLayout { layout(forLevel: level) }
    public var restingPitch: CGFloat { pitches[level] }

    public var contentHeight: CGFloat {
        guard !levels.isEmpty else { return 0 }
        let rows = restingLayout.rows.count
        return rows == 0 ? 0 : CGFloat(rows) * restingPitch - levels[level].spacing
    }

    public var minimumOffsetY: CGFloat { -topInset }
    public var maximumOffsetY: CGFloat {
        max(minimumOffsetY, contentHeight + restingBottomInset - viewport.height)
    }

    /// The overview rests a little higher than other levels. Zooming out at the end of the
    /// library would otherwise pull the photos away from the fingers.
    public var restingBottomInset: CGFloat {
        guard !levels.isEmpty, levels[level].isOverview else { return bottomInset }
        return bottomInset + viewport.height * 0.15
    }

    /// Top of an item's row in content coordinates.
    public func restingRowY(of index: Int) -> CGFloat {
        let layout = restingLayout
        return CGFloat(layout.row(of: index) - layout.rows.lowerBound) * restingPitch
    }

    /// Zoom relative to the densest level: 1 in the overview, larger when zoomed in.
    public var zoomScale: CGFloat { pitches.isEmpty ? 1 : currentPitch / pitches[0] }

    public var currentPitch: CGFloat {
        phase == .resting ? restingPitch : exp(CGFloat(logPitch.value))
    }

    // MARK: - Placements

    /// The grids to draw, back to front. One while resting, up to two while zooming.
    public func placements() -> [Placement] {
        guard itemCount > 0, !levels.isEmpty else { return [] }
        guard phase != .resting, let path else { return [restingPlacement] }

        let p = currentPitch
        let x = path.anchorX(atPitch: p)
        let y = anchorRowY(pitch: p, path: path)

        func place(_ k: Int, opacity: CGFloat, wraps: Bool) -> Placement {
            let layout = layout(forLevel: k)
            return Placement(
                level: k, layout: layout,
                origin: CGPoint(x: x - CGFloat(path.columns[k]) * p, y: y - CGFloat(layout.row(of: path.anchor)) * p),
                pitch: p, scale: p / pitches[k], opacity: opacity, wraps: wraps
            )
        }

        let last = pitches.count - 1
        if p <= pitches[0] || last == 0 { return [place(0, opacity: 1, wraps: true)] }
        if p >= pitches[last] { return [place(last, opacity: 1, wraps: false)] }

        // The denser grid stays opaque underneath and the sparser one fades in over it. Both
        // are drawn at the same pitch with the anchor's cells coinciding, so the anchor's
        // row is the same photos in the same places and never appears to change.
        let k = path.segment(containing: p)
        let opacity = Crossfade.opacity(pitch: p, from: pitches[k], to: pitches[k + 1])
        var result = [place(k, opacity: 1, wraps: true)]
        if opacity > 0.002 { result.append(place(k + 1, opacity: opacity, wraps: false)) }
        return result
    }

    private var restingPlacement: Placement {
        let layout = restingLayout
        return Placement(
            level: level, layout: layout,
            origin: CGPoint(x: 0, y: -contentOffsetY - CGFloat(layout.rows.lowerBound) * restingPitch),
            pitch: restingPitch, scale: 1, opacity: 1, wraps: false
        )
    }

    private func anchorRowY(pitch p: CGFloat, path: ZoomPath) -> CGFloat {
        switch phase {
        case .resting: return -contentOffsetY + restingRowY(of: path.anchor)
        case .tracking: return focusY - grip * p
        case .settling: return restingGripY(path) + zoomDrift * zoomRemaining(at: p) + CGFloat(drift.value) - grip * p
        }
    }

    /// 1 when a settle begins and 0 when it arrives, linear in pitch.
    private func zoomRemaining(at p: CGFloat) -> CGFloat {
        let span = restingPitch - releasePitch
        return abs(span) < 1e-6 ? 0 : MotionMath.clamp((restingPitch - p) / span, -0.25...1.25)
    }

    /// Where the gripped point of the anchor sits once everything is at rest.
    private func restingGripY(_ path: ZoomPath) -> CGFloat {
        restingRowY(of: path.anchor) + grip * restingPitch - contentOffsetY
    }

    /// Frame of an item in the viewport, taken from the most visible grid.
    public func frame(ofItemAt index: Int) -> CGRect? {
        guard (0..<itemCount).contains(index), let placement = dominantPlacement else { return nil }
        let layout = placement.layout
        guard layout.rows.contains(layout.row(of: index)) else { return nil }
        let size = placement.pitch - levels[placement.level].spacing * placement.scale
        return CGRect(x: placement.origin.x + CGFloat(layout.column(of: index)) * placement.pitch,
                      y: placement.origin.y + CGFloat(layout.row(of: index)) * placement.pitch,
                      width: size, height: size)
    }

    public func item(at point: CGPoint) -> Int? {
        guard let placement = dominantPlacement else { return nil }
        let column = Int(((point.x - placement.origin.x) / placement.pitch).rounded(.down))
        let row = Int(((point.y - placement.origin.y) / placement.pitch).rounded(.down))
        return placement.layout.index(row: row, column: column, wrapping: placement.wraps)
    }

    public var dominantPlacement: Placement? {
        let all = placements()
        return all.last(where: { $0.opacity >= 0.5 }) ?? all.first
    }

    /// The item nearest to a point, even if the point is between or beyond tiles.
    public func nearestItem(to point: CGPoint) -> Int? {
        guard let placement = dominantPlacement, !placement.layout.rows.isEmpty else { return nil }
        let layout = placement.layout
        let column = MotionMath.clamp(Int(((point.x - placement.origin.x) / placement.pitch).rounded(.down)), 0...(layout.columns - 1))
        let row = MotionMath.clamp(Int(((point.y - placement.origin.y) / placement.pitch).rounded(.down)),
                                   layout.rows.lowerBound...(layout.rows.upperBound - 1))
        return MotionMath.clamp(row * layout.columns + column - layout.phase, 0...(itemCount - 1))
    }

    // MARK: - Tracking

    /// Starts (or takes over) a zoom with the fingers centred on `focus`.
    public mutating func begin(at focus: CGPoint) {
        guard itemCount > 0, !levels.isEmpty else { return }

        if phase != .resting, let path, abs(CGFloat(logPitch.value) - log(restingPitch)) > Self.reanchorThreshold {
            // Caught mid-flight. Two grids are on screen, aligned on the current anchor, so
            // keep it and only move the point being gripped.
            let p = currentPitch
            grip = (focus.y - anchorRowY(pitch: p, path: path)) / p
            if p > pitches[0], p < pitches[pitches.count - 1] { self.path?.focusX = focus.x }
        } else {
            let placement = restingPlacement
            guard let anchor = nearestItem(to: focus) else { return }
            let p = phase == .resting ? restingPitch : currentPitch
            let top: CGFloat
            if phase != .resting, let path {
                // Practically settled: keep the visible offset, adopt the new anchor.
                let y = anchorRowY(pitch: p, path: path)
                top = y + CGFloat(placement.layout.row(of: anchor) - placement.layout.row(of: path.anchor)) * p
            } else {
                top = placement.origin.y + CGFloat(placement.layout.row(of: anchor)) * p
            }
            grip = (focus.y - top) / p
            path = ZoomPath(anchor: anchor, focus: focus, levels: levels, pitches: pitches,
                            startLevel: level, startPhase: levelPhase)
            logPitch = SpringValue(Double(log(p)))
        }
        focusY = focus.y
        drift = SpringValue(0)
        rawStart = unresisted(CGFloat(logPitch.value))
        trackingStart = CGFloat(logPitch.value)
        logPitch.velocity = 0
        phase = .tracking
    }

    /// - Parameter scale: Finger spread relative to when tracking began.
    public mutating func update(scale: CGFloat, focus: CGPoint) {
        guard phase == .tracking, scale > 0 else { return }
        logPitch.value = Double(resisted(rawStart + log(scale)))
        focusY = focus.y
    }

    // MARK: - Settling

    /// Lets go, choosing the level the motion is heading for.
    ///
    /// On return `contentHeight` and `contentOffsetY` describe the destination; apply them to
    /// the scroll view straight away.
    /// - Parameters:
    ///   - velocity: Rate of change of `log(scale)` per second.
    ///   - panVelocity: Vertical finger velocity in points per second.
    public mutating func release(velocity: CGFloat, panVelocity: CGFloat = 0) {
        guard phase == .tracking else { return }
        settle(on: destination(velocity: velocity), velocity: velocity, panVelocity: panVelocity)
    }

    /// Animates to a level, keeping the item under `focus` in place.
    public mutating func zoom(to target: Int, at focus: CGPoint) {
        guard itemCount > 0, levels.indices.contains(target) else { return }
        let velocity = phase == .settling ? CGFloat(logPitch.velocity) : 0
        begin(at: focus)
        settle(on: target, velocity: velocity, panVelocity: 0)
    }

    private mutating func settle(on target: Int, velocity: CGFloat, panVelocity: CGFloat) {
        guard let path else { return }
        // Fingers can be well outside the anchor's cell: beyond the content, or after catching
        // the grid mid-flight. Let go from the nearest point of the cell, so that clamping below
        // acts on the photo and not on empty space far away from it.
        let p = currentPitch
        let y = anchorRowY(pitch: p, path: path)
        grip = MotionMath.clamp(grip, 0...1)
        focusY = y + grip * p

        level = target
        levelPhase = path.phases[target]
        phase = .settling

        let ideal = restingRowY(of: path.anchor) + grip * restingPitch - focusY
        contentOffsetY = MotionMath.clamp(ideal, minimumOffsetY...maximumOffsetY)
        // Where the resting offset was clamped, the anchor has to travel. Most of that distance is
        // tied to the zoom itself, so it moves in a straight line however far the zoom goes; the
        // less zoom there is to hide behind, the more of it is left to the spring.
        let distance = focusY - restingGripY(path)
        let zoomAmount = abs(log(restingPitch / p))
        let share = zoomAmount / (zoomAmount + 0.25)
        releasePitch = p
        zoomDrift = distance * share
        drift = SpringValue(Double(distance * (1 - share)), velocity: Double(MotionMath.clamp(panVelocity, -1500...1500)), target: 0)
        logPitch.target = Double(log(restingPitch))
        logPitch.velocity = Double(MotionMath.clamp(velocity, -Self.maxSettleVelocity...Self.maxSettleVelocity))
    }

    /// How much of the fingers' speed a settle keeps (log scale per second). 9 snapped (operator, 2026-12-07).
    static let maxSettleVelocity: CGFloat = 4

    /// Picks the level a release should settle on.
    func destination(velocity: CGFloat) -> Int {
        let logs = pitches.map { log($0) }
        let current = CGFloat(logPitch.value)
        // Speed only decides between the two levels around where the fingers are: a quick pinch moves one
        // level, never two (operator, 2026-12-07: "too fast").
        if current <= logs[0] { return 0 }
        if current >= logs[logs.count - 1] { return logs.count - 1 }
        var k = 0
        while k + 2 < logs.count, logs[k + 1] <= current { k += 1 }
        let projected = current + MotionMath.clamp(velocity, -9...9) * 0.1
        let t = MotionMath.clamp((projected - logs[k]) / (logs[k + 1] - logs[k]), 0...1)
        // Lean towards wherever the gesture was already going, so a short deliberate pinch
        // moves one level instead of falling back.
        let direction = abs(velocity) > 0.2 ? velocity : current - trackingStart
        let threshold: CGFloat = direction > 0 ? 0.36 : direction < 0 ? 0.64 : 0.5
        return t >= threshold ? k + 1 : k
    }

    /// Moves a settle forward. Returns true while there is still motion to draw.
    @discardableResult
    public mutating func advance(by time: Double) -> Bool {
        guard phase == .settling else { return phase == .tracking }
        logPitch.advance(by: time, spring: spring)
        drift.advance(by: time, spring: spring)
        // Finish once the furthest corner of the viewport would move less than a quarter point.
        let reach = Double(max(viewport.width, viewport.height, 1))
        if logPitch.isSettled(within: 0.25 / reach), drift.isSettled(within: 0.25) {
            finishSettling()
            return false
        }
        return true
    }

    public mutating func finishSettling() {
        guard phase == .settling else { return }
        phase = .resting
        path = nil
    }

    // MARK: - Over-zoom

    private func resisted(_ raw: CGFloat) -> CGFloat {
        let lower = log(pitches[0]), upper = log(pitches[pitches.count - 1])
        if raw < lower { return lower + MotionMath.rubberBand(raw - lower, limit: Self.overzoomLimit) }
        if raw > upper { return upper + MotionMath.rubberBand(raw - upper, limit: Self.overzoomLimit) }
        return raw
    }

    /// Inverse of `resisted`, so grabbing a stretched grid does not make it jump.
    private func unresisted(_ value: CGFloat) -> CGFloat {
        let lower = log(pitches[0]), upper = log(pitches[pitches.count - 1])
        let edge = value < lower ? lower : value > upper ? upper : value
        let pull = min(abs(value - edge), Self.overzoomLimit * 0.98)
        let raw = pull * Self.overzoomLimit / (Self.overzoomLimit - pull)
        return value < edge ? edge - raw : edge + raw
    }
}
