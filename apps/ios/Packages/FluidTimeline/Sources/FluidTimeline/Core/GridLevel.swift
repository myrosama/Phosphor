import CoreGraphics

/// One of the zoom stops the timeline can rest on.
public struct GridLevel: Hashable, Sendable {
    public var columns: Int
    /// Gap between tiles, in points, when the grid rests on this level.
    public var spacing: CGFloat
    /// The bird's-eye level: shows month labels, drops ragged rows, and a tap zooms in
    /// instead of opening the photo.
    public var isOverview: Bool
    /// An overview labelled by year ("2026") rather than by month, as Photos' densest level.
    public var showsYears: Bool

    public init(columns: Int, spacing: CGFloat, isOverview: Bool = false, showsYears: Bool = false) {
        precondition(columns > 0, "A grid level needs at least one column")
        self.columns = columns
        self.spacing = spacing
        self.isOverview = isOverview
        self.showsYears = showsYears
    }

    /// Distance between the leading edges of neighbouring tiles when the grid fills `width`.
    public func pitch(forWidth width: CGFloat) -> CGFloat {
        (width + spacing) / CGFloat(columns)
    }

    /// Levels ordered from dense to sparse. Odd column counts keep the middle column in the
    /// middle at every level, so zooming reads as moving straight in and out.
    /// On a phone these are Photos' own (measured on an iPhone 15 Pro Max, iOS 27): years at 33 columns, months at 15,
    /// then 5, 3 and 1.
    public static func standard(forWidth width: CGFloat) -> [GridLevel] {
        if width < 600 {
            return [GridLevel(columns: 33, spacing: 0.5, isOverview: true, showsYears: true),
                    GridLevel(columns: 15, spacing: 0.5, isOverview: true),
                    GridLevel(columns: 5, spacing: 1.5), GridLevel(columns: 3, spacing: 1.5), GridLevel(columns: 1, spacing: 1.5)]
        }
        let columns = width < 1000 ? [25, 9, 5, 3] : [35, 13, 9, 5]
        return columns.enumerated().map { offset, count in
            GridLevel(columns: count, spacing: offset == 0 ? 0.5 : 1.5, isOverview: offset == 0)
        }
    }
}
