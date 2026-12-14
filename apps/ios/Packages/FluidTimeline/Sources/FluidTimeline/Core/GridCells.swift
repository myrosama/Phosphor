import CoreGraphics

/// Where a level's cells are, shared by the CALayer tiles and the GPU base so both put a photo in the same place.
enum GridCells {
    /// A cell's frame in its level's resting coordinates, snapped to device pixels, with the level's gap after it.
    static func frame(row: Int, column: Int, pitch: CGFloat, spacing: CGFloat, scale: CGFloat) -> CGRect {
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let x = snap(CGFloat(column) * pitch), y = snap(CGFloat(row) * pitch)
        return CGRect(x: x, y: y,
                      width: snap(CGFloat(column + 1) * pitch - spacing) - x,
                      height: snap(CGFloat(row + 1) * pitch - spacing) - y)
    }

    /// The cells of `placement` that show in `viewport` (grown by `margin` above and below), in viewport points.
    /// `pitch` is the level's resting pitch; the placement's scale and origin move and size them.
    static func visible(_ placement: ZoomEngine.Placement, pitch: CGFloat, spacing: CGFloat, scale: CGFloat,
                        viewport: CGRect, margin: CGFloat = 0) -> [(index: Int, frame: CGRect)] {
        let p = placement.pitch
        guard p > 0 else { return [] }
        let area = viewport.insetBy(dx: 0, dy: -margin)
        func cells(_ low: CGFloat, _ high: CGFloat) -> Range<Int> {
            let a = Int((low / p).rounded(.down)), b = Int((high / p).rounded(.up))
            return a..<max(a, b)
        }
        let rows = cells(area.minY - placement.origin.y, area.maxY - placement.origin.y).clamped(to: placement.layout.rows)
        var columns = cells(area.minX - placement.origin.x, area.maxX - placement.origin.x)
        if !placement.wraps { columns = columns.clamped(to: 0..<placement.layout.columns) }

        var out: [(index: Int, frame: CGRect)] = []
        out.reserveCapacity(rows.count * columns.count)
        for row in rows {
            for column in columns {
                guard let index = placement.layout.index(row: row, column: column, wrapping: placement.wraps) else { continue }
                let f = frame(row: row, column: column, pitch: pitch, spacing: spacing, scale: scale)
                let onScreen = CGRect(x: placement.origin.x + f.minX * placement.scale, y: placement.origin.y + f.minY * placement.scale,
                                      width: f.width * placement.scale, height: f.height * placement.scale)
                if onScreen.intersects(area) { out.append((index, onScreen)) }
            }
        }
        return out
    }
}
