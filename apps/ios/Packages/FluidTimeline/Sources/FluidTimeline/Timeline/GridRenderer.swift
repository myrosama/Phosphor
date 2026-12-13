#if canImport(UIKit)
import UIKit

/// Everything a tile needs to fill itself in.
@MainActor
protocol GridRendererDelegate: AnyObject {
    func rendererItem(at index: Int) -> MediaItem
    func rendererImage(for id: String, tier: Int) -> (image: CGImage, isExact: Bool)?
    func rendererLoad(at index: Int, id: String, tier: Int, handler: @escaping @MainActor (CGImage) -> Void) -> any MediaRequest
    func rendererIsSelected(at index: Int) -> Bool
    /// A block got its drawing: a level held on screen for this one may go (`isReady`).
    func rendererDrew(_ renderer: GridRenderer)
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
        if level.isOverview { return updateMosaics(rows: rows) }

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
        for chunk in chunks.values { place(chunk) }
    }

    private func frame(of cell: Cell) -> CGRect {
        func snap(_ value: CGFloat) -> CGFloat { (value * displayScale).rounded() / displayScale }
        let x = snap(CGFloat(cell.column) * pitch), y = snap(CGFloat(cell.row - baseRow) * pitch)
        return CGRect(x: x, y: y,
                      width: snap(CGFloat(cell.column + 1) * pitch - level.spacing) - x,
                      height: snap(CGFloat(cell.row + 1 - baseRow) * pitch - level.spacing) - y)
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
        tile.setImage(existing?.image)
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
        if cacheHits + cacheMisses > 0 {
            TimelineView.log?("mosaic level \(layout.columns): \(cacheHits) of \(cacheHits + cacheMisses) blocks from the cache")
        }
        for tile in tiles.values { tile.reset() }
        tiles.removeAll()
        pool.removeAll()
        for chunk in chunks.values { chunk.cancel() }
        chunks.removeAll()
        visible = nil
        layer.removeFromSuperlayer()
    }

    // MARK: Mosaics (the overview levels)

    // The year and month levels put about 2,300 and 500 photos on a screen. As tiles that is a layer and a picture
    // request each, and the year level lagged (the operator, 2026-12-12). Here blocks of rows are drawn into one
    // bitmap each, off the main thread: a screen is a handful of layers. Pinching moves the container as before.

    private var chunks: [Int: Chunk] = [:]
    /// Rows per block: about 512 px tall (12 rows at 33 columns, 6 at 15 on a phone).
    private lazy var chunkRows = max(3, Int((512 / max(pitch * displayScale, 1)).rounded()))
    private nonisolated static let drawQueue = DispatchQueue(label: "FluidTimeline.Mosaic", qos: .userInitiated, attributes: .concurrent)
    private static let emptyCell = UIColor(white: 0.5, alpha: 0.18).cgColor   // a tile's own placeholder

    /// The placement last applied: a level held on screen keeps it.
    private(set) var lastPlacement: ZoomEngine.Placement?

    /// Every block on screen has a drawing. Tile levels count as drawn (their tiles have placeholders).
    var isReady: Bool { !level.isOverview || chunks.values.allSatisfy { $0.layer.contents != nil } }

    /// Finished block drawings, by level, place and the photos they hold. A level a zoom comes back to shows them in
    /// its first frame; drawn anew each time, its blocks were empty (the background) until drawn: the white or black
    /// flash between levels (the operator, 2026-12-13; recorded on the Simulator). About 2 MB a block at 3×.
    fileprivate struct BlockKey: Hashable { let columns: Int; let index: Int; let first: String; let last: String }
    private static var blockCache: [BlockKey: CGImage] = [:]
    private static var blockOrder: [BlockKey] = []
    private static let blockCacheSize = 24
    private var cacheHits = 0, cacheMisses = 0

    private func blockKey(_ index: Int) -> BlockKey? {
        guard let delegate else { return nil }
        let rows = chunkRowRange(index)
        guard let first = layout.index(row: rows.lowerBound, column: 0),
              let last = (rows.lowerBound..<rows.upperBound).reversed().lazy
                  .compactMap({ row in (0..<self.layout.columns).reversed().lazy.compactMap { self.layout.index(row: row, column: $0) }.first }).first
        else { return nil }
        return BlockKey(columns: layout.columns, index: index, first: delegate.rendererItem(at: first).id,
                        last: delegate.rendererItem(at: last).id)
    }

    /// Every kept drawing goes: the library changed (another account, a sign-out) or memory is short.
    static func forgetDrawings() {
        blockCache.removeAll()
        blockOrder.removeAll()
    }

    private static let memoryWatch: Void = {
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil,
                                                   queue: .main) { _ in MainActor.assumeIsolated { forgetDrawings() } }
    }()

    private static func keep(_ image: CGImage, for key: BlockKey) {
        _ = memoryWatch
        if blockCache.updateValue(image, forKey: key) == nil { blockOrder.append(key) }
        else if let i = blockOrder.firstIndex(of: key) { blockOrder.remove(at: i); blockOrder.append(key) }
        while blockOrder.count > blockCacheSize { blockCache[blockOrder.removeFirst()] = nil }
    }

    private func updateMosaics(rows: Range<Int>) {
        let wanted: Set<Int> = rows.isEmpty ? [] : Set((rows.lowerBound / chunkRows)...((rows.upperBound - 1) / chunkRows))
        for (index, chunk) in chunks where !wanted.contains(index) {
            chunk.report(left: true)
            chunk.cancel()
            chunks[index] = nil
        }
        if let first = rows.first, abs(first - baseRow) > 400 { rebase(to: first) }
        for index in wanted.sorted() where chunks[index] == nil { addChunk(index) }
        for chunk in chunks.values { chunk.setWrapped(wraps, width: CGFloat(layout.columns) * pitch) }
    }

    private func chunkRowRange(_ index: Int) -> Range<Int> {
        (index * chunkRows)..<((index + 1) * chunkRows)
    }

    private func place(_ chunk: Chunk) {
        func snap(_ value: CGFloat) -> CGFloat { (value * displayScale).rounded() / displayScale }
        let rows = chunkRowRange(chunk.index)
        let y = snap(CGFloat(rows.lowerBound - baseRow) * pitch)
        chunk.layer.frame = CGRect(x: 0, y: y, width: snap(CGFloat(layout.columns) * pitch),
                                   height: snap(CGFloat(rows.upperBound - baseRow) * pitch) - y)
        chunk.setWrapped(wraps, width: CGFloat(layout.columns) * pitch)
    }

    private func addChunk(_ index: Int) {
        guard let delegate else { return }
        let chunk = Chunk(index: index)
        chunks[index] = chunk
        layer.addSublayer(chunk.layer)
        place(chunk)
        chunk.key = blockKey(index)
        if let key = chunk.key, let drawn = Self.blockCache[key] {   // no empty first frame
            chunk.setContents(drawn); chunk.seed = drawn; cacheHits += 1
        } else { cacheMisses += 1 }
        // what is at hand first, the rest as it comes
        for row in chunkRowRange(index) {
            for column in 0..<layout.columns {
                guard let item = layout.index(row: row, column: column) else { continue }
                let id = delegate.rendererItem(at: item).id
                if let have = delegate.rendererImage(for: id, tier: tier) {
                    chunk.images[item] = have.image
                    if have.isExact { continue }
                }
                chunk.asked += 1
                chunk.requests.append(delegate.rendererLoad(at: item, id: id, tier: tier) { [weak self, weak chunk] image in
                    guard let self, let chunk, chunks[chunk.index] === chunk else { return }
                    chunk.images[item] = image
                    chunk.arrived.insert(item)
                    scheduleDraw(chunk)
                })
            }
        }
        draw(chunk)
    }

    private func scheduleDraw(_ chunk: Chunk) {
        guard !chunk.drawPending else { return }
        chunk.drawPending = true
        Task { @MainActor [weak self, weak chunk] in
            try? await Task.sleep(for: .milliseconds(60))   // a burst of arrivals is drawn once
            guard let self, let chunk, chunks[chunk.index] === chunk else { return }
            chunk.drawPending = false
            draw(chunk)
        }
    }

    /// The block in device pixels, each photo cropped to its square, off the main thread.
    private func draw(_ chunk: Chunk) {
        // one drawing at a time per block, and a finished one is always shown: dropping finished drawings for newer
        // ones kept a block black for as long as pictures kept arriving (the operator's year level, 2026-12-13)
        guard !chunk.rendering else { chunk.dirty = true; return }
        let scale = displayScale, step = pitch * scale, gap = level.spacing * scale
        let rows = chunkRowRange(chunk.index)
        let size = CGSize(width: (chunk.layer.bounds.width * scale).rounded(), height: (chunk.layer.bounds.height * scale).rounded())
        guard size.width >= 1, size.height >= 1 else { return }
        // Only what changed since the last drawing goes into the block's kept bitmap: redrawing all ~430 squares for
        // every few pictures that arrived took 0.7-1.7 s a time on a hot phone (2026-12-13). A new block starts from
        // its kept drawing when there is one, so squares without a picture yet keep theirs instead of turning grey.
        let whole = chunk.canvas?.size != size
        let seed = whole ? chunk.seed.flatMap { $0.width == Int(size.width) && $0.height == Int(size.height) ? $0 : nil } : nil
        var cells: [(CGRect, CGImage?)] = []
        var drawing: [Int: ObjectIdentifier] = [:]
        for row in rows {
            for column in 0..<layout.columns {
                guard let item = layout.index(row: row, column: column) else { continue }
                let image = chunk.images[item], id = image.map(ObjectIdentifier.init)
                if !whole, chunk.drawn[item] == id { continue }
                let x = (CGFloat(column) * step).rounded(), top = (CGFloat(row - rows.lowerBound) * step).rounded()
                let rect = CGRect(x: x, y: size.height - (CGFloat(row - rows.lowerBound + 1) * step - gap).rounded(),
                                  width: (CGFloat(column + 1) * step - gap).rounded() - x,
                                  height: (CGFloat(row - rows.lowerBound + 1) * step - gap).rounded() - top)
                cells.append((rect, image))
                if let id { drawing[item] = id }
            }
        }
        guard whole || !cells.isEmpty else { return }   // nothing new since the last drawing
        chunk.rendering = true
        let work = SendableBox(cells), empty = Self.emptyCell, started = CACurrentMediaTime(), gone = chunk.gone
        let canvas = whole ? nil : chunk.canvas, from = SendableBox(seed), drawnNow = drawing
        Self.drawQueue.async {
            guard !gone.value else { return }   // scrolled or zoomed away before its turn
            let result = Self.render(work.value, size: size, empty: empty, onto: canvas, seed: from.value)
            let image = SendableBox(result?.image)
            DispatchQueue.main.async { [weak self, weak chunk] in
                MainActor.assumeIsolated {
                    guard let self, let chunk, self.chunks[chunk.index] === chunk else { return }
                    chunk.rendering = false
                    if let result {
                        chunk.canvas = result.canvas
                        if whole { chunk.drawn = drawnNow } else { chunk.drawn.merge(drawnNow) { $1 } }
                        chunk.seed = nil
                    }
                    chunk.setContents(image.value)
                    if let drawn = image.value, let key = chunk.key { Self.keep(drawn, for: key) }
                    self.delegate?.rendererDrew(self)
                    chunk.longestDrawing = max(chunk.longestDrawing, CACurrentMediaTime() - started)
                    if chunk.dirty { chunk.dirty = false; self.draw(chunk) } else if chunk.arrived.count >= chunk.asked { chunk.report(left: false) }
                }
            }
        }
    }

    /// Draws `cells` onto the block's kept bitmap (`onto`), or a new one (from `seed` when given, else empty squares
    /// grey). Only on the drawing queue, one drawing per block at a time (`Chunk.rendering`).
    private nonisolated static func render(_ cells: [(CGRect, CGImage?)], size: CGSize, empty: CGColor, onto kept: Canvas?,
                                           seed: CGImage?) -> (canvas: Canvas, image: CGImage)? {
        let canvas: Canvas
        if let kept { canvas = kept } else {
            guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return nil }
            context.interpolationQuality = .medium
            if let seed { context.draw(seed, in: CGRect(origin: .zero, size: size)) }
            canvas = Canvas(context: context, size: size)
        }
        let context = canvas.context
        context.setFillColor(empty)
        for (rect, image) in cells {
            guard let image, image.width > 0, image.height > 0 else {
                if kept == nil, seed == nil { context.fill(rect) }
                continue
            }
            // the middle square, as a tile shows it; what the square held before goes first
            let side = min(image.width, image.height)
            let square = image.cropping(to: CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)) ?? image
            context.clear(rect)
            context.draw(square, in: rect)
        }
        guard let image = context.makeImage() else { return nil }
        return (canvas, image)
    }
}

/// A block's kept bitmap. Drawn into only on the drawing queue, by one drawing at a time.
private final class Canvas: @unchecked Sendable {
    let context: CGContext
    let size: CGSize
    init(context: CGContext, size: CGSize) { self.context = context; self.size = size }
}

/// A flag set on the main thread and read on the drawing queue.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}

/// A block of rows of an overview level, drawn as one bitmap.
@MainActor
private final class Chunk {
    let index: Int
    let layer = CALayer()
    /// Copies one width to either side while the grid wraps (an over-zoomed grid repeats its rows).
    private var copies: [CALayer] = []
    var images: [Int: CGImage] = [:]
    var requests: [any MediaRequest] = []
    var drawPending = false
    var rendering = false
    /// The block's bitmap, kept between drawings, and which picture each square was drawn with.
    var canvas: Canvas?
    var drawn: [Int: ObjectIdentifier] = [:]
    /// A kept drawing it starts from (the cache), until its own first drawing.
    var seed: CGImage?
    /// Set when the block leaves: its drawing, not started yet, is skipped.
    let gone = Flag()
    /// Its place in the drawing cache (level, index, first and last photo).
    var key: GridRenderer.BlockKey?
    /// Pictures arrived while drawing: once more when it is done.
    var dirty = false
    // for the log: how long the block took to fill, and its slowest drawing
    let born = CACurrentMediaTime()
    var asked = 0
    var arrived: Set<Int> = []
    var longestDrawing: CFTimeInterval = 0
    private var reported = false

    /// A slow block in the app's log, once: filled after more than a second, a drawing over 50 ms, or scrolled away
    /// unfilled after a second.
    func report(left: Bool) {
        guard !reported, asked > 0 else { return }
        reported = true
        let age = CACurrentMediaTime() - born, drawing = Int(longestDrawing * 1000)
        if left, arrived.count < asked, age > 1 {
            TimelineView.log?("mosaic block left unfilled: \(arrived.count) of \(asked) pictures after \(Int(age * 1000)) ms, slowest drawing \(drawing) ms")
        } else if !left, age > 1 || longestDrawing > 0.05 {
            TimelineView.log?("mosaic block: \(asked) pictures in \(Int(age * 1000)) ms, slowest drawing \(drawing) ms")
        }
    }

    init(index: Int) {
        self.index = index
        // not drawn yet: the grey a tile shows before its picture, never the screen's white or black behind
        layer.backgroundColor = UIColor(white: 0.5, alpha: 0.18).cgColor
        layer.anchorPoint = .zero
        layer.contentsGravity = .resize
        layer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
    }

    func setContents(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image
        // the grey stands in only until the first drawing (it showed in the gaps between squares, Gate 3)
        layer.backgroundColor = image == nil ? UIColor(white: 0.5, alpha: 0.18).cgColor : nil
        for copy in copies { copy.contents = image }
        CATransaction.commit()
    }

    func setWrapped(_ wraps: Bool, width: CGFloat) {
        if !wraps {
            copies.forEach { $0.removeFromSuperlayer() }
            copies = []
            return
        }
        if copies.isEmpty {
            copies = [CALayer(), CALayer()]
            for copy in copies {
                copy.anchorPoint = .zero
                copy.contentsGravity = .resize
                copy.actions = layer.actions
                copy.contents = layer.contents
            }
        }
        for (copy, side) in zip(copies, [-1.0, 1.0]) {
            if copy.superlayer == nil, let parent = layer.superlayer { parent.addSublayer(copy) }
            copy.frame = layer.frame.offsetBy(dx: CGFloat(side) * width, dy: 0)
        }
    }

    func cancel() {
        gone.set()
        requests.forEach { $0.cancel() }
        requests = []
        layer.removeFromSuperlayer()
        copies.forEach { $0.removeFromSuperlayer() }
        copies = []
    }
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
        layer.backgroundColor = UIColor(white: 0.5, alpha: 0.18).cgColor
    }

    func setImage(_ image: CGImage?) {
        self.image = image
        layer.contents = image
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
    }

    private static func format(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded()))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
#endif
