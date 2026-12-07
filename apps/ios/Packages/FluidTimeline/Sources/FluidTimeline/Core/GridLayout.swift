import CoreGraphics

/// Maps items to rows and columns at one zoom level.
///
/// `phase` is the number of empty slots before the first item. Shifting the phase slides
/// every item sideways by whole cells, which is how an anchored photo can be placed in
/// *any* column of a level without changing the order of the library.
public struct GridLayout: Hashable, Sendable {
    public let itemCount: Int
    public let columns: Int
    public let phase: Int
    /// Rows that are actually shown. Excludes ragged first/last rows when asked to.
    public let rows: Range<Int>

    public init(itemCount: Int, columns: Int, phase: Int = 0, hidesIncompleteRows: Bool = false) {
        precondition(columns > 0)
        self.itemCount = max(itemCount, 0)
        self.columns = columns
        self.phase = GridLayout.mod(phase, columns)

        let slots = self.itemCount + self.phase
        let total = self.itemCount == 0 ? 0 : (slots + columns - 1) / columns
        var first = 0
        var last = total
        // With only a handful of rows, hiding one would look like photos went missing.
        if hidesIncompleteRows, total >= 5 {
            if self.phase > 0 { first = 1 }
            if slots % columns != 0 { last -= 1 }
        }
        rows = first..<max(first, last)
    }

    public func row(of index: Int) -> Int { (index + phase) / columns }
    public func column(of index: Int) -> Int { (index + phase) % columns }

    /// The item at a cell, or nil for empty slots. With `wrapping`, columns outside the grid
    /// repeat the same row, so an over-zoomed grid never shows a bare edge.
    public func index(row: Int, column: Int, wrapping: Bool = false) -> Int? {
        guard rows.contains(row) else { return nil }
        guard wrapping || (0..<columns).contains(column) else { return nil }
        let index = row * columns + GridLayout.mod(column, columns) - phase
        return (0..<itemCount).contains(index) ? index : nil
    }

    /// The phase that puts `index` in `column`.
    public static func phase(placing index: Int, inColumn column: Int, of columns: Int) -> Int {
        mod(column - index, columns)
    }

    static func mod(_ value: Int, _ modulus: Int) -> Int {
        let r = value % modulus
        return r < 0 ? r + modulus : r
    }
}
