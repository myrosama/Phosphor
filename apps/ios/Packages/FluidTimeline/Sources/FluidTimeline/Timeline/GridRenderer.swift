#if canImport(UIKit)
import UIKit

/// Everything a tile needs to fill itself in.
@MainActor
protocol GridRendererDelegate: AnyObject {
    func rendererItem(at index: Int) -> MediaItem
    func rendererImage(for id: String, tier: Int) -> (image: CGImage, isExact: Bool)?
    func rendererLoad(at index: Int, id: String, tier: Int, handler: @escaping @MainActor (CGImage) -> Void) -> any MediaRequest
    func rendererIsSelected(at index: Int) -> Bool
    /// The photo's square from the phone's packs: a tile shows it while its sharp picture loads. From memory at once,
    /// else nil now and `handler` later (read off the main thread).
    func rendererSquare(for item: MediaItem, handler: @escaping @MainActor (CGImage) -> Void) -> CGImage?
}

/// Draws one zoom level.
///
/// Tiles are laid out once at the level's resting size inside a container layer. Zooming only
/// changes that container's transform and opacity, so a frame of a pinch costs two property
/// writes, plus creating or recycling the few tiles that crossed an edge.
@MainActor
final class GridRenderer {
    let layer = CALayer()
    let levelIndex: Int
    private(set) var layout: GridLayout

    private let level: GridLevel
    private let pitch: CGFloat
    private let displayScale: CGFloat
    private let tier: Int
    private weak var delegate: GridRendererDelegate?
    private var tiles: [Cell: Tile] = [:]
    private var pool: [Tile] = []
    private var visible: CellRange?
    /// Layer positions are relative to this row, so they stay small (and exact) even
    /// millions of points into a library.
    private var baseRow = 0
    private var wraps = false

    var hiddenIndex: Int? {
        didSet {
            guard hiddenIndex != oldValue else { return }
            for tile in tiles.values { tile.layer.isHidden = tile.index == hiddenIndex }
        }
    }

    private struct Cell: Hashable { var row: Int; var column: Int }

    private struct CellRange: Equatable {
        var rows: Range<Int>
        var columns: Range<Int>
        func contains(_ cell: Cell) -> Bool { rows.contains(cell.row) && columns.contains(cell.column) }
    }

    init(levelIndex: Int, level: GridLevel, layout: GridLayout, pitch: CGFloat, displayScale: CGFloat, delegate: GridRendererDelegate) {
        self.levelIndex = levelIndex
        self.level = level
        self.layout = layout
        self.pitch = pitch
        self.displayScale = displayScale
        self.delegate = delegate
        tier = ThumbnailStore.tier(forPixels: pitch * displayScale)
        layer.anchorPoint = .zero
    }

    var tilePixels: Int { tier }
    var visibleTileCount: Int { tiles.count }

    /// Whether this renderer can draw a placement as is.
    func matches(_ placement: ZoomEngine.Placement) -> Bool {
        placement.level == levelIndex && placement.layout == layout
    }

    // MARK: Drawing

    /// Positions the level. Call inside a transaction with actions disabled.
    func apply(_ placement: ZoomEngine.Placement, viewport: CGRect) {
        wraps = placement.wraps
        updateVisibleCells(placement, viewport: viewport)
        layer.position = CGPoint(x: placement.origin.x, y: placement.origin.y + CGFloat(baseRow) * placement.pitch)
        layer.setAffineTransform(CGAffineTransform(scaleX: placement.scale, y: placement.scale))
        lastPlacement = placement
        layer.opacity = Float(placement.opacity)
    }

    private func updateVisibleCells(_ placement: ZoomEngine.Placement, viewport: CGRect) {
        let p = placement.pitch
        func cells(_ low: CGFloat, _ high: CGFloat) -> Range<Int> {
            let a = Int((low / p).rounded(.down)), b = Int((high / p).rounded(.up))
            return a..<max(a, b)
        }
        // A little extra above and below gives images a head start while scrolling.
        let margin = min(viewport.height * 0.25, p * 2)
        var rows = cells(viewport.minY - margin - placement.origin.y, viewport.maxY + margin - placement.origin.y)
            .clamped(to: layout.rows)
        var columns = cells(viewport.minX - placement.origin.x, viewport.maxX - placement.origin.x)
        if !wraps { columns = columns.clamped(to: 0..<layout.columns) }
        if rows.isEmpty || columns.isEmpty { (rows, columns) = (0..<0, 0..<0) }

        let range = CellRange(rows: rows, columns: columns)
        guard range != visible else { return }
        let previous = visible
        visible = range
        if level.isOverview { return }   // drawn by the GPU base (GPUGrid)

        if let previous {
            for row in previous.rows {
                if range.rows.contains(row), previous.columns == range.columns { continue }
                for column in previous.columns where !range.contains(Cell(row: row, column: column)) {
                    recycle(Cell(row: row, column: column))
                }
            }
        }
        if let first = rows.first, abs(first - baseRow) > 400 { rebase(to: first) }
        for row in rows {
            if let previous, previous.rows.contains(row), previous.columns == columns { continue }
            for column in columns {
                let cell = Cell(row: row, column: column)
                if tiles[cell] == nil { add(cell) }
            }
        }
    }

    private func rebase(to row: Int) {
        baseRow = row
        for (cell, tile) in tiles { tile.layer.frame = frame(of: cell) }
    }

    private func frame(of cell: Cell) -> CGRect {
        GridCells.frame(row: cell.row - baseRow, column: cell.column, pitch: pitch, spacing: level.spacing, scale: displayScale)
    }

    // MARK: Tiles

    private func add(_ cell: Cell) {
        guard let index = layout.index(row: cell.row, column: cell.column, wrapping: wraps), let delegate else { return }
        let tile = pool.popLast() ?? Tile()
        tile.index = index
        tile.layer.frame = frame(of: cell)
        tile.layer.isHidden = index == hiddenIndex
        if tile.layer.superlayer == nil { layer.addSublayer(tile.layer) }
        tiles[cell] = tile

        let item = delegate.rendererItem(at: index)
        tile.setBadge(level.isOverview ? nil : item.duration, size: tile.layer.bounds.size, scale: displayScale)
        tile.setSymbol(level.isOverview ? nil : item.badgeSymbol, size: tile.layer.bounds.size, scale: displayScale)
        tile.setSelected(delegate.rendererIsSelected(at: index), size: tile.layer.bounds.size, scale: displayScale)
        tile.setHeart(!level.isOverview && item.isFavorite, size: tile.layer.bounds.size, scale: displayScale)
        let existing = delegate.rendererImage(for: item.id, tier: tier)
        // a stand-in smaller than a square (a blur) gives way to the photo's square
        let good = existing.flatMap { $0.isExact || min($0.image.width, $0.image.height) >= SquareStore.side ? $0.image : nil }
        tile.setImage(good ?? delegate.rendererSquare(for: item) { [weak tile] square in
            // only while the tile still shows this photo with no picture or a blur: a sharp one that came first stays
            guard let tile, tile.index == index, tile.image.map({ min($0.width, $0.height) < SquareStore.side }) ?? true else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tile.setImage(square)
            CATransaction.commit()
        } ?? existing?.image)
        if existing?.isExact != true {
            tile.request = delegate.rendererLoad(at: index, id: item.id, tier: tier) { [weak tile] image in
                guard let tile, tile.index == index else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tile.setImage(image)
                CATransaction.commit()
            }
        }
    }

    private func recycle(_ cell: Cell) {
        guard let tile = tiles.removeValue(forKey: cell) else { return }
        tile.reset()
        if pool.count < 160 {
            tile.layer.isHidden = true
            pool.append(tile)
        } else {
            tile.layer.removeFromSuperlayer()
        }
    }

    /// Reads the badges of these items again, for the tiles on screen. A change fades.
    func refreshBadges(_ indices: Set<Int>) {
        guard !level.isOverview, let delegate else { return }
        for tile in tiles.values where indices.contains(tile.index) {
            let item = delegate.rendererItem(at: tile.index)
            tile.setSymbol(item.badgeSymbol, size: tile.layer.bounds.size, scale: displayScale, animated: true)
            tile.setHeart(item.isFavorite, size: tile.layer.bounds.size, scale: displayScale)
        }
    }

    /// Reads every visible tile's selection again.
    func refreshSelection() {
        guard let delegate else { return }
        for tile in tiles.values where tile.index >= 0 {
            tile.setSelected(delegate.rendererIsSelected(at: tile.index), size: tile.layer.bounds.size, scale: displayScale)
        }
    }

    /// The image currently shown for an item.
    func image(forItemAt index: Int) -> CGImage? {
        tiles.values.first { $0.index == index }?.image
    }

    func tearDown() {
        for tile in tiles.values { tile.reset() }
        tiles.removeAll()
        pool.removeAll()
        visible = nil
        layer.removeFromSuperlayer()
    }

    /// The placement last applied (a level fading out keeps it).
    private(set) var lastPlacement: ZoomEngine.Placement?
}

/// A square picture and, for videos, its duration.
@MainActor
private final class Tile {
    let layer = CALayer()
    var index = -1
    var request: (any MediaRequest)?
    private(set) var image: CGImage?
    private var badge: CATextLayer?
    private var symbol: CALayer?
    private var symbolName: String?
    private var check: CALayer?
    private var heart: CALayer?

    init() {
        layer.contentsGravity = .resize
        layer.backgroundColor = Self.grey   // until a picture: the photo's square, then its sharp picture
    }
    private static let grey = UIColor(white: 0.5, alpha: 0.18).cgColor

    func setImage(_ image: CGImage?) {
        self.image = image
        layer.contents = image
        layer.backgroundColor = image == nil ? Self.grey : nil
        guard let image, image.width > 0, image.height > 0 else { return }
        // Crop to the middle square by sampling, which is free, rather than by masking.
        let side = CGFloat(min(image.width, image.height))
        let w = side / CGFloat(image.width), h = side / CGFloat(image.height)
        layer.contentsRect = CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    func setBadge(_ duration: TimeInterval?, size: CGSize, scale: CGFloat) {
        guard let duration else {
            badge?.removeFromSuperlayer()
            badge = nil
            return
        }
        let text = badge ?? CATextLayer()
        badge = text
        let fontSize = min(max(size.width * 0.105, 9), 14)
        text.font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        text.fontSize = fontSize
        text.alignmentMode = .right
        text.contentsScale = scale
        text.foregroundColor = UIColor.white.cgColor
        text.shadowColor = UIColor.black.cgColor
        text.shadowOpacity = 0.5
        text.shadowRadius = 2
        text.shadowOffset = .zero
        text.string = Self.format(duration)
        let height = (fontSize * 1.25).rounded(.up)
        text.frame = CGRect(x: 4, y: size.height - height - 4, width: size.width - 9, height: height)
        if text.superlayer == nil { layer.addSublayer(text) }
    }

    /// An SF Symbol in the top trailing corner, white with a soft shadow like the duration.
    func setSymbol(_ name: String?, size: CGSize, scale: CGFloat, animated: Bool = false) {
        guard name != symbolName || (name != nil && symbol?.superlayer == nil) else { return }
        symbolName = name
        guard let name else {
            if animated, let symbol {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.35)
                symbol.opacity = 0
                CATransaction.commit()
            } else {
                symbol?.removeFromSuperlayer()
                symbol = nil
            }
            return
        }
        // larger than Immich's 16 pt: the mark is wider than tall and was lost at 13 pt high (W14, operator)
        let side = min(max(size.width * 0.18, 14), 22)
        let layer = symbol ?? CALayer()
        symbol = layer
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.3)
        layer.contents = Self.symbolImage(name, side: side, scale: scale)
        layer.contentsGravity = .resizeAspect
        layer.contentsScale = scale
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 2
        layer.shadowOffset = .zero
        layer.opacity = 1
        layer.frame = CGRect(x: size.width - side - 6, y: 6, width: side, height: side)
        if layer.superlayer == nil { self.layer.addSublayer(layer) }
        CATransaction.commit()
    }

    /// Photos' selection: a blue check in the bottom corner over a light veil; a video's length makes room for it.
    func setSelected(_ on: Bool, size: CGSize, scale: CGFloat) {
        guard on != (check != nil) else { return }
        badge?.isHidden = on
        guard on else {
            check?.removeFromSuperlayer()
            check = nil
            layer.sublayers?.first { $0.name == "veil" }?.removeFromSuperlayer()
            return
        }
        let veil = CALayer()
        veil.name = "veil"
        veil.frame = CGRect(origin: .zero, size: size)
        veil.backgroundColor = UIColor.white.withAlphaComponent(0.18).cgColor
        layer.addSublayer(veil)
        let side = min(max(size.width * 0.2, 18), 24)
        let mark = CALayer()
        mark.contents = Self.checkImage(side: side, scale: scale)
        mark.contentsScale = scale
        mark.frame = CGRect(x: size.width - side - 5, y: size.height - side - 5, width: side, height: side)
        mark.shadowColor = UIColor.black.cgColor
        mark.shadowOpacity = 0.3
        mark.shadowRadius = 2
        mark.shadowOffset = .zero
        layer.addSublayer(mark)
        check = mark
    }

    /// Photos' favourite mark: a small white heart in the bottom leading corner.
    func setHeart(_ on: Bool, size: CGSize, scale: CGFloat) {
        guard on != (heart != nil) else { return }
        guard on else { heart?.removeFromSuperlayer(); heart = nil; return }
        let side = min(max(size.width * 0.12, 10), 15)
        let mark = CALayer()
        mark.contents = Self.symbolImage("heart.fill", side: side, scale: scale)
        mark.contentsScale = scale
        mark.contentsGravity = .resizeAspect
        mark.frame = CGRect(x: 5, y: size.height - side - 5, width: side, height: side)
        mark.shadowColor = UIColor.black.cgColor
        mark.shadowOpacity = 0.45
        mark.shadowRadius = 2
        mark.shadowOffset = .zero
        layer.addSublayer(mark)
        heart = mark
    }

    private static var checkCache: [Int: CGImage] = [:]

    private static func checkImage(side: CGFloat, scale: CGFloat) -> CGImage? {
        let key = Int(side * scale)
        if let cached = checkCache[key] { return cached }
        let configuration = UIImage.SymbolConfiguration(pointSize: side, weight: .semibold)
            .applying(UIImage.SymbolConfiguration(paletteColors: [.white, .systemBlue]))
        guard let image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: configuration) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: side, height: side)).fill()   // the white ring
            image.draw(in: CGRect(x: 1.5, y: 1.5, width: side - 3, height: side - 3))
        }.cgImage
        checkCache[key] = rendered
        return rendered
    }

    private static var symbolCache: [String: CGImage] = [:]

    private static func symbolImage(_ name: String, side: CGFloat, scale: CGFloat) -> CGImage? {
        let key = "\(name)/\(Int(side * scale))"
        if let cached = symbolCache[key] { return cached }
        let configuration = UIImage.SymbolConfiguration(pointSize: side * 0.82, weight: .semibold)
        guard let image = UIImage(systemName: name, withConfiguration: configuration)?
            .withTintColor(.white, renderingMode: .alwaysOriginal) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let fit = MotionMath.aspectFit(image.size.width / max(image.size.height, 1), in: CGRect(x: 0, y: 0, width: side, height: side))
            image.draw(in: fit)
        }.cgImage
        symbolCache[key] = rendered
        return rendered
    }

    func reset() {
        if check != nil { setSelected(false, size: .zero, scale: 1) }
        heart?.removeFromSuperlayer(); heart = nil
        request?.cancel()
        request = nil
        index = -1
        image = nil
        layer.contents = nil
        layer.backgroundColor = Self.grey
    }

    private static func format(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded()))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
#endif
