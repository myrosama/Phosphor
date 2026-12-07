import CoreGraphics

/// One of the zoom stops the timeline can rest on.
public struct GridLevel: Hashable, Sendable {
    public var columns: Int
    /// Gap between tiles, in points, when the grid rests on this level.
    public var spacing: CGFloat
    /// The bird's-eye level: shows month labels, drops ragged rows, and a tap zooms in
    /// instead of opening the photo.
    public var isOverview: Bool

    public init(columns: Int, spacing: CGFloat, isOverview: Bool = false) {
        precondition(columns > 0, "A grid level needs at least one column")
        self.columns = columns
        self.spacing = spacing
        self.isOverview = isOverview
    }

    /// Distance between the leading edges of neighbouring tiles when the grid fills `width`.
    public func pitch(forWidth width: CGFloat) -> CGFloat {
        (width + spacing) / CGFloat(columns)
    }

    /// Levels ordered from dense to sparse. Odd column counts keep the middle column in the
    /// middle at every level, so zooming reads as moving straight in and out.
    public static func standard(forWidth width: CGFloat) -> [GridLevel] {
        let columns: [Int]
        switch width {
        case ..<600: columns = [15, 5, 3, 1]
        case ..<1000: columns = [25, 9, 5, 3]
        default: columns = [35, 13, 9, 5]
        }
        return columns.enumerated().map { offset, count in
            GridLevel(columns: count, spacing: offset == 0 ? 0.5 : 1.5, isOverview: offset == 0)
        }
    }
}
