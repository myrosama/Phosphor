import CoreGraphics
import Testing
@testable import FluidTimeline

/// The GPU base and the CALayer tiles must put every photo in the same place: both use `GridCells.frame`, and
/// `GridCells.visible` must find exactly the cells a viewport shows, at any zoom.
@Suite struct GridCellsTests {
    private let viewport = CGRect(x: 0, y: 0, width: 430, height: 932)

    private func placement(columns: Int, items: Int, scale: CGFloat, origin: CGPoint, wraps: Bool) -> (ZoomEngine.Placement, CGFloat) {
        let spacing: CGFloat = columns > 9 ? 0.5 : 1.5
        let pitch = (viewport.width + spacing) / CGFloat(columns)
        let layout = GridLayout(itemCount: items, columns: columns, phase: 2, hidesIncompleteRows: columns > 9)
        return (ZoomEngine.Placement(level: 0, layout: layout, origin: origin, pitch: pitch * scale, scale: scale,
                                     opacity: 1, wraps: wraps), spacing)
    }

    @Test(arguments: [(33, CGFloat(1)), (15, 1), (15, 0.6), (5, 1), (5, 2.2), (3, 1)])
    func visibleIsExactlyWhatTheViewportShows(columns: Int, scale: CGFloat) {
        for wraps in [false, true] {
            let (p, spacing) = placement(columns: columns, items: 5_000, scale: scale, origin: CGPoint(x: -37, y: -2_345.5), wraps: wraps)
            let pitch = p.pitch / p.scale
            let cells = GridCells.visible(p, pitch: pitch, spacing: spacing, scale: 3, viewport: viewport)

            var expected: [Int: CGRect] = [:]
            let span = wraps ? -columns..<(2 * columns) : 0..<columns
            for row in p.layout.rows {
                for column in span {
                    guard let index = p.layout.index(row: row, column: column, wrapping: wraps) else { continue }
                    let f = GridCells.frame(row: row, column: column, pitch: pitch, spacing: spacing, scale: 3)
                    let onScreen = CGRect(x: p.origin.x + f.minX * p.scale, y: p.origin.y + f.minY * p.scale,
                                          width: f.width * p.scale, height: f.height * p.scale)
                    if onScreen.intersects(viewport) { expected[column * 1_000_003 + index] = onScreen }
                }
            }
            #expect(cells.count == expected.count, "\(columns) columns, scale \(scale), wraps \(wraps)")
            for cell in cells {
                let match = expected.values.contains { abs($0.minX - cell.frame.minX) < 0.01 && abs($0.minY - cell.frame.minY) < 0.01
                    && abs($0.width - cell.frame.width) < 0.01 && abs($0.height - cell.frame.height) < 0.01 }
                #expect(match, "cell \(cell.index) at \(cell.frame)")
            }
        }
    }

    @Test func framesSnapToPixelsAndLeaveTheGap() {
        let f = GridCells.frame(row: 7, column: 4, pitch: 28.7, spacing: 0.5, scale: 3)
        for v in [f.minX, f.minY, f.maxX, f.maxY] { #expect(abs(v * 3 - (v * 3).rounded()) < 1e-9) }
        let next = GridCells.frame(row: 7, column: 5, pitch: 28.7, spacing: 0.5, scale: 3)
        #expect(next.minX - f.maxX > 0.3 && next.minX - f.maxX < 0.7)
    }

    @Test func emptyLayoutHasNoCells() {
        let (p, spacing) = placement(columns: 15, items: 0, scale: 1, origin: .zero, wraps: false)
        #expect(GridCells.visible(p, pitch: p.pitch, spacing: spacing, scale: 3, viewport: viewport).isEmpty)
    }
}
