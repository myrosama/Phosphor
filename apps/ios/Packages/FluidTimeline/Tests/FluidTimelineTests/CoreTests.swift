import CoreGraphics
import Foundation
import Testing
@testable import FluidTimeline

@Suite struct SpringTests {
    @Test(arguments: [1.0, 0.7]) func steppingIsFrameRateIndependent(damping: Double) {
        let spring = Spring(response: 0.5, dampingRatio: damping)
        var coarse = SpringValue(100, velocity: -400, target: 0)
        var fine = coarse
        for _ in 0..<30 { coarse.advance(by: 1 / 60, spring: spring) }
        for _ in 0..<60 { fine.advance(by: 1 / 120, spring: spring) }
        #expect(abs(coarse.value - fine.value) < 1e-9)
        #expect(abs(coarse.velocity - fine.velocity) < 1e-9)
    }

    @Test func criticallyDampedNeverOvershoots() {
        var v = SpringValue(1, target: 0)
        for _ in 0..<200 {
            v.advance(by: 1 / 120, spring: Spring(response: 0.4))
            #expect(v.value >= 0)
        }
        #expect(v.isSettled(within: 1e-3))
    }

    @Test func reportedVelocityIsTheDerivative() {
        for damping in [1.0, 0.6] {
            let spring = Spring(response: 0.45, dampingRatio: damping)
            let h = 1e-6
            let a = spring.step(displacement: 3, velocity: 12, time: 0.1 - h)
            let b = spring.step(displacement: 3, velocity: 12, time: 0.1 + h)
            let mid = spring.step(displacement: 3, velocity: 12, time: 0.1)
            #expect(abs((b.displacement - a.displacement) / (2 * h) - mid.velocity) < 1e-3)
        }
    }
}

@Suite struct CrossfadeTests {
    /// Opacity of the five-column grid measured from a 60 fps recording of Photos
    /// (visible columns, opacity), while zooming from 15 columns to 5.
    @Test(arguments: [(9.02, 0.05), (8.01, 0.09), (7.13, 0.195), (6.43, 0.35), (5.88, 0.57), (5.37, 0.85), (5.0, 1.0)])
    func matchesMeasuredCurve(columns: Double, opacity: Double) {
        let modelled = Crossfade.opacity(pitch: 440 / columns, from: 440 / 15, to: 440 / 5)
        #expect(abs(modelled - opacity) < 0.06)
    }

    @Test func isClampedAndMonotonic() {
        var previous: CGFloat = -1
        for i in -10...30 {
            let value = Crossfade.opacity(progress: CGFloat(i) / 20)
            #expect((0...1).contains(value))
            #expect(value >= previous)
            previous = value
        }
    }
}

@Suite struct GridLayoutTests {
    @Test func indexInvertsRowAndColumn() {
        for columns in [1, 3, 5, 15] {
            for phase in 0..<columns {
                let layout = GridLayout(itemCount: 97, columns: columns, phase: phase)
                for i in 0..<97 {
                    #expect(layout.index(row: layout.row(of: i), column: layout.column(of: i)) == i)
                }
            }
        }
    }

    @Test func phasePlacesItemInRequestedColumn() {
        for columns in [1, 3, 5, 15] {
            for column in 0..<columns {
                let phase = GridLayout.phase(placing: 41, inColumn: column, of: columns)
                #expect(GridLayout(itemCount: 100, columns: columns, phase: phase).column(of: 41) == column)
            }
        }
    }

    @Test func leadingSlotsAreEmpty() {
        let layout = GridLayout(itemCount: 10, columns: 5, phase: 2)
        #expect(layout.index(row: 0, column: 0) == nil)
        #expect(layout.index(row: 0, column: 1) == nil)
        #expect(layout.index(row: 0, column: 2) == 0)
    }

    @Test func overviewDropsRaggedRows() {
        let layout = GridLayout(itemCount: 100, columns: 15, phase: 4, hidesIncompleteRows: true)
        #expect(layout.rows == 1..<6)
        #expect(GridLayout(itemCount: 7, columns: 15, hidesIncompleteRows: true).rows == 0..<1)
        #expect(GridLayout(itemCount: 0, columns: 15, hidesIncompleteRows: true).rows.isEmpty)
    }

    @Test func wrappingRepeatsTheRow() {
        let layout = GridLayout(itemCount: 30, columns: 5)
        #expect(layout.index(row: 2, column: -1) == nil)
        #expect(layout.index(row: 2, column: -1, wrapping: true) == 14)
        #expect(layout.index(row: 2, column: 5, wrapping: true) == 10)
    }
}

@Suite struct ZoomEngineTests {
    static let size = CGSize(width: 440, height: 956)

    /// 20,000 photos: at 33 columns 2,000 fit on the screen whole, and a grid that cannot scroll cannot keep the photo
    /// under the fingers.
    func engine(count: Int = 20_000, level: Int = 3) -> ZoomEngine {
        var e = ZoomEngine()
        e.configure(levels: GridLevel.standard(forWidth: Self.size.width), viewport: Self.size, itemCount: count, level: level)
        e.topInset = 110
        e.bottomInset = 60
        e.contentOffsetY = e.maximumOffsetY * 0.6
        return e
    }

    static let focuses: [CGPoint] = [10, 73, 146, 147, 219, 300, 366, 431].flatMap { x in
        [130, 400, 477, 803].map { CGPoint(x: x, y: $0) }
    }

    /// A release settles on one of the two levels around the fingers, however fast it was: a quick pinch out of the
    /// overview lands on the next level, never two away (operator, 2026-12-07: "too fast").
    @Test func aFastPinchMovesOneLevel() {
        let focus = CGPoint(x: 219, y: 477)
        for (scale, velocity) in [(1.15, 30.0), (1.4, 9.0), (1.05, 6.0)] {
            var e = engine(level: 0)
            e.begin(at: focus)
            e.update(scale: scale, focus: focus)
            e.release(velocity: velocity)
            #expect(e.level == 1, "scale \(scale), velocity \(velocity) settled on level \(e.level)")
        }
        // and back: a fast pinch in from 3 columns stops at 5, not in the overview
        var e = engine(level: 3)
        e.begin(at: focus)
        e.update(scale: 0.9, focus: focus)
        e.release(velocity: -30)
        #expect(e.level == 2)
    }

    /// The photo under the fingers stays under the fingers at every scale.
    @Test(arguments: focuses) func anchorNeverLeavesTheFinger(focus: CGPoint) throws {
        for level in 0...4 {
            var e = engine(level: level)
            let anchor = try #require(e.item(at: focus))
            e.begin(at: focus)
            for i in -60...60 {
                e.update(scale: exp(CGFloat(i) / 20), focus: focus)
                for p in e.placements() {
                    let column = p.layout.column(of: anchor), row = p.layout.row(of: anchor)
                    let cell = CGRect(x: p.origin.x + CGFloat(column) * p.pitch, y: p.origin.y + CGFloat(row) * p.pitch,
                                      width: p.pitch, height: p.pitch)
                    #expect(cell.insetBy(dx: -0.01, dy: -0.01).contains(focus), "from level \(level), placement level \(p.level), scale step \(i)")
                }
            }
        }
    }

    /// Both grids put the anchor in the same place, so its row holds identical photos.
    @Test(arguments: focuses) func overlappingGridsAgreeOnTheAnchorRow(focus: CGPoint) throws {
        var e = engine(level: 2)
        let anchor = try #require(e.item(at: focus))
        e.begin(at: focus)
        for i in -50...30 {
            e.update(scale: exp(CGFloat(i) / 20), focus: focus)
            let ps = e.placements()
            guard ps.count == 2 else { continue }
            let (base, over) = (ps[0], ps[1])
            #expect(base.pitch == over.pitch)
            for column in 0..<over.layout.columns {
                guard let overIndex = over.layout.index(row: over.layout.row(of: anchor), column: column) else { continue }
                let shift = base.layout.column(of: anchor) - over.layout.column(of: anchor)
                guard let baseIndex = base.layout.index(row: base.layout.row(of: anchor), column: column + shift) else { continue }
                #expect(overIndex == baseIndex)
            }
        }
    }

    /// The opaque grid always spans the full width: no black edges mid-zoom.
    @Test(arguments: focuses) func opaqueGridCoversTheWidth(focus: CGPoint) {
        for level in 0...3 {
            var e = engine(level: level)
            e.begin(at: focus)
            for i in -80...80 {
                e.update(scale: exp(CGFloat(i) / 20), focus: focus)
                guard let base = e.placements().first, base.pitch >= e.pitches[0], base.pitch <= e.pitches[3] else { continue }
                #expect(base.origin.x <= 0.01)
                #expect(base.origin.x + CGFloat(base.layout.columns) * base.pitch >= Self.size.width - 0.01)
            }
        }
    }

    /// Tiny changes in scale make tiny changes on screen, including across level boundaries.
    @Test(arguments: focuses) func motionIsContinuous(focus: CGPoint) throws {
        var e = engine(level: 1)
        let anchor = try #require(e.item(at: focus))
        e.begin(at: focus)
        var previous: CGPoint?
        for i in -3000...3000 {
            e.update(scale: exp(CGFloat(i) / 1000), focus: focus)
            let p = try #require(e.placements().last)
            let point = CGPoint(x: p.origin.x + CGFloat(p.layout.column(of: anchor)) * p.pitch,
                                y: p.origin.y + CGFloat(p.layout.row(of: anchor)) * p.pitch)
            if let previous { #expect(hypot(point.x - previous.x, point.y - previous.y) < 1.2) }
            previous = point
        }
    }

    @Test func settlesExactlyOnALevel() {
        for start in 0...3 {
            for velocity in stride(from: CGFloat(-8), through: 8, by: 1) {
                var e = engine(level: start)
                e.begin(at: CGPoint(x: 220, y: 500))
                e.update(scale: exp(velocity / 20), focus: CGPoint(x: 220, y: 500))
                e.release(velocity: velocity)
                var frames = 0
                while e.advance(by: 1 / 120), frames < 600 { frames += 1 }
                #expect(frames < 180, "took \(frames) frames")
                #expect(e.phase == .resting)
                let p = e.placements()
                #expect(p.count == 1 && p[0].scale == 1 && p[0].origin.x == 0 && p[0].opacity == 1)
                #expect(e.contentOffsetY >= e.minimumOffsetY && e.contentOffsetY <= e.maximumOffsetY)
            }
        }
    }

    /// The last settling frame and the first resting frame draw the same picture.
    @Test func settlingEndsWithoutAJump() throws {
        var e = engine(level: 0)
        e.zoom(to: 2, at: CGPoint(x: 367, y: 720))
        let anchor = try #require(e.nearestItem(to: CGPoint(x: 367, y: 720)))
        var last = CGRect.zero
        while e.advance(by: 1 / 120) { last = e.frame(ofItemAt: anchor) ?? last }
        let rest = try #require(e.frame(ofItemAt: anchor))
        #expect(abs(rest.minX - last.minX) < 0.5 && abs(rest.minY - last.minY) < 0.5)
    }

    /// Letting go never moves anything in that instant, even at the ends of the library where
    /// the resting offset is clamped and the grid has to travel back.
    @Test(arguments: [0.0, 0.6, 1.0]) func settlingStartsWithoutAJump(scrollFraction: Double) throws {
        for scale in [0.2, 0.45, 2.0] as [CGFloat] {
            var e = engine(level: 2)
            e.contentOffsetY = MotionMath.lerp(e.minimumOffsetY, e.maximumOffsetY, scrollFraction)
            e.begin(at: CGPoint(x: 120, y: 300))
            e.update(scale: scale, focus: CGPoint(x: 130, y: 360))
            let before = e.placements()
            e.release(velocity: -2, panVelocity: 300)
            let after = e.placements()
            #expect(before.count == after.count)
            for (a, b) in zip(before, after) {
                #expect(abs(a.origin.x - b.origin.x) < 0.01 && abs(a.origin.y - b.origin.y) < 0.01 && abs(a.pitch - b.pitch) < 0.001)
            }
        }
    }

    @Test func regrabbingMidFlightDoesNotJump() {
        for elapsed in [0.02, 0.1, 0.2, 0.35, 0.6] {
            var e = engine(level: 2)
            e.begin(at: CGPoint(x: 200, y: 400))
            e.update(scale: 0.3, focus: CGPoint(x: 200, y: 420))
            e.release(velocity: -3)
            e.advance(by: elapsed)
            let before = e.placements()
            e.begin(at: CGPoint(x: 330, y: 610))
            let after = e.placements()
            for a in before where a.opacity >= 0.95 {
                guard let b = after.first(where: { $0.level == a.level }) else { continue }
                #expect(abs(a.pitch - b.pitch) < 0.01)
                #expect(abs(a.origin.x - b.origin.x) < 8 && abs(a.origin.y - b.origin.y) < 0.5)
            }
        }
    }

    /// Scrolling while the zoom is still settling moves the grid by exactly that much.
    @Test func scrollingDuringASettleIsAdditive() {
        var e = engine(level: 2)
        e.zoom(to: 1, at: CGPoint(x: 200, y: 400))
        e.advance(by: 0.1)
        let before = e.placements()[0].origin.y
        e.contentOffsetY += 37
        #expect(abs(e.placements()[0].origin.y - (before - 37)) < 0.001)
    }

    @Test func overzoomResistsAndComesBack() {
        var e = engine(level: 0)
        e.begin(at: CGPoint(x: 220, y: 500))
        e.update(scale: 0.05, focus: CGPoint(x: 220, y: 500))
        #expect(e.currentPitch < e.pitches[0])
        #expect(e.currentPitch > e.pitches[0] * 0.75)
        e.release(velocity: -5)
        #expect(e.level == 0)
        while e.advance(by: 1 / 120) {}
        #expect(e.currentPitch == e.pitches[0])
    }

    /// From 3 columns a short, deliberate pinch in settles on 5.
    @Test func shortDeliberatePinchMovesOneLevel() {
        var e = engine(level: 3)
        e.begin(at: CGPoint(x: 220, y: 500))
        e.update(scale: 0.78, focus: CGPoint(x: 220, y: 500))
        e.release(velocity: -0.4)
        #expect(e.level == 2)
    }

    @Test func startOfLibraryHasNoHoles() {
        var e = engine(level: 2)
        e.contentOffsetY = e.minimumOffsetY
        e.zoom(to: 1, at: CGPoint(x: 400, y: 300))
        while e.advance(by: 1 / 120) {}
        #expect(e.levelPhase == 0)
    }

    /// When the anchor has to travel to a clamped position, it goes straight there. (Only the
    /// anchor: other photos change rows between levels.)
    @Test(arguments: [1, 3, 16, 2000]) func theAnchorNeverTakesADetour(count: Int) throws {
        var worst: CGFloat = 0
        for (from, to) in [(0, 3), (3, 0), (0, 2), (2, 0), (2, 1), (1, 3)] {
            for focusY in [150, 480, 900] as [CGFloat] {
                for atEnd in [false, true] {
                    var e = engine(count: count, level: from)
                    e.contentOffsetY = atEnd ? e.maximumOffsetY : e.minimumOffsetY
                    let focus = CGPoint(x: 220, y: focusY)
                    let anchor = try #require(e.nearestItem(to: focus))
                    func y() -> CGFloat? { e.frame(ofItemAt: anchor)?.minY }
                    guard let start = y() else { continue }
                    e.zoom(to: to, at: focus)
                    var path = [start]
                    while e.advance(by: 1 / 120) { if let y = y() { path.append(y) } }
                    guard let end = y() else { continue }
                    for y in path { worst = max(worst, min(start, end) - y, y - max(start, end)) }
                }
            }
        }
        #expect(worst < 12, "strayed \(worst) pt")
    }

    @Test func anUnconfiguredEngineIsInert() {
        var e = ZoomEngine()
        #expect(e.contentHeight == 0 && e.maximumOffsetY == 0)
        #expect(e.placements().isEmpty && e.item(at: .zero) == nil && e.frame(ofItemAt: 0) == nil)
        e.begin(at: .zero)
        e.update(scale: 2, focus: .zero)
        e.release(velocity: 1)
        #expect(e.phase == .resting)
    }

    @Test(arguments: [0, 1, 2, 4, 16]) func tinyLibrariesAreSafe(count: Int) {
        var e = engine(count: count)
        e.contentOffsetY = e.minimumOffsetY
        e.begin(at: CGPoint(x: 400, y: 900))
        e.update(scale: 0.2, focus: CGPoint(x: 10, y: 10))
        _ = e.placements()
        e.release(velocity: -4)
        while e.advance(by: 1 / 60) {}
        _ = e.placements()
        _ = e.item(at: .zero)
        #expect(e.contentOffsetY == e.minimumOffsetY)
    }
}

@Suite struct MotionMathTests {
    @Test func rubberBandIsBoundedAndOdd() {
        for x in stride(from: CGFloat(0), to: 10, by: 0.1) {
            #expect(MotionMath.rubberBand(x, limit: 0.2) < 0.2)
            #expect(MotionMath.rubberBand(-x, limit: 0.2) == -MotionMath.rubberBand(x, limit: 0.2))
        }
    }

    @Test func aspectFitAndFill() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 200)
        #expect(MotionMath.aspectFit(1, in: bounds) == CGRect(x: 0, y: 50, width: 100, height: 100))
        #expect(MotionMath.aspectFill(1, covering: bounds.size) == CGSize(width: 200, height: 200))
    }
}
