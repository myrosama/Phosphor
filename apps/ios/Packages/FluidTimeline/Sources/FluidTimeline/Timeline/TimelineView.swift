#if canImport(UIKit)
import UIKit

@MainActor
public protocol TimelineViewDelegate: AnyObject {
    /// A photo was tapped (taps on the overview zoom in instead).
    func timelineView(_ view: TimelineView, didSelectItemAt index: Int)
    /// The visible items or the zoom changed. Called up to once per frame.
    func timelineViewDidUpdate(_ view: TimelineView)
    /// The library's contents changed.
    func timelineViewDidReload(_ view: TimelineView)
    /// Whether a tile shows as selected (`isSelecting`).
    func timelineView(_ view: TimelineView, isItemSelectedAt index: Int) -> Bool
    /// A sideways drag across tiles while selecting: from the item it began on to the one under the finger now.
    func timelineView(_ view: TimelineView, didDragSelectFrom start: Int, to end: Int, ended: Bool)
    /// The long-press menu for a photo (its preview is the tile's picture). Nil: none.
    func timelineView(_ view: TimelineView, menuForItemAt index: Int) -> UIMenu?
}

public extension TimelineViewDelegate {
    func timelineViewDidUpdate(_ view: TimelineView) {}
    func timelineViewDidReload(_ view: TimelineView) {}
    func timelineView(_ view: TimelineView, isItemSelectedAt index: Int) -> Bool { false }
    func timelineView(_ view: TimelineView, didDragSelectFrom start: Int, to end: Int, ended: Bool) {}
    func timelineView(_ view: TimelineView, menuForItemAt index: Int) -> UIMenu? { nil }
}

/// A photo grid that zooms continuously between column counts.
///
/// A transparent scroll view on top supplies touch handling and scroll physics. The pictures
/// live in a stage behind it, positioned by ``ZoomEngine`` in viewport coordinates.
@MainActor
public final class TimelineView: UIView {
    public weak var delegate: TimelineViewDelegate?

    public var library: (any MediaLibrary)? {
        didSet { libraryChanged(from: oldValue) }
    }

    /// Space reserved for bars, like a scroll view's content inset.
    public var contentInsets: UIEdgeInsets = .zero {
        didSet { if contentInsets != oldValue { insetsChanged(from: oldValue) } }
    }

    /// Zoom stops for a given width, dense to sparse.
    /// The app's log, for what the grid measures (slow mosaic blocks).
    public static var log: ((String) -> Void)?
    /// A scroll or zoom starts ("Scrollen 15 Spalten") or ends (nil): the app's stutter meter, and its background
    /// work waits meanwhile (the old grid did both; this one had lost them, 2026-12-13).
    public static var motion: ((String?) -> Void)?
    /// Cells drawn without their square since the last call: 0 once the phone's packs hold the library (the log's "leer").
    public static func takeEmptyCells() -> Int { GPUGrid.takeEmptyCells() }
    /// The main thread's time per frame since the last call: the whole timeline frame, and the GPU base's part of it
    /// (the log's "Bild … · GPU …"), so a stutter on the phone says where it came from without a profiler.
    public static func takeFrameCosts() -> String {
        defer {
            frameCost = FrameCost(); GPUGrid.cost = FrameCost(); GPUGrid.drawableWait = FrameCost(); GPUGrid.scheduleWait = FrameCost()
        }
        let gpu = GPUGrid.cost
        return String(format: "Takt %d× Ø %.1f max %.1f ms · GPU %d× Ø %.1f max %.1f ms (Drawable max %.1f, Planung max %.1f)",
                      frameCost.count, frameCost.average * 1000, frameCost.longest * 1000, gpu.count, gpu.average * 1000,
                      gpu.longest * 1000, GPUGrid.drawableWait.longest * 1000, GPUGrid.scheduleWait.longest * 1000)
    }
    private static var frameCost = FrameCost()
    /// Sign-out or another account: every square goes, from disk and from GPU memory.
    public static func wipeSquares() {
        GPUGrid.wipe(squares)
        squareImages.removeAllObjects()   // the tiles' squares in memory: not the next account's to hold
    }
    /// A photo's picture changed (an edit, here or elsewhere): its square is made again.
    public static func pictureChanged(_ id: String) { GPUGrid.pictureChanged(id) }
    /// The library's own grid: the phone's packs are filled and tidied from it, never from an album, a search or
    /// Hidden (a tidy over a part of the library would drop the rest's squares).
    public var keepsPacks = false
    private static var packsLibrary: (any MediaLibrary)? { views.allObjects.first { $0.keepsPacks }?.library }
    private static let views = NSHashTable<TimelineView>.weakObjects()

    /// Fills the phone's packs with every photo's square, newest first, from the library on screen, while `pause`
    /// holds it and until `stop` (or done). Writes files only, so it may run in the night task. Returns squares written.
    /// `skip`: photos not to fill this time (the app's cloud-only ones off Wi-Fi).
    public static func fillSquares(pause: @escaping @MainActor () -> Bool, stop: @escaping @MainActor () -> Bool,
                                   skip: @escaping @MainActor (String) -> Bool = { _ in false }) async -> Int {
        guard let library = packsLibrary else { return 0 }
        let tier = ThumbnailStore.tiers[0]
        return await SquareFill.run(count: library.count, store: squares, item: { i in
            guard i < library.count else { return nil }
            let item = library.item(at: i)
            // no version yet (a month not loaded, a hash not arrived, a phone photo before the scan): left for later
            guard let version = item.pictureVersion, !skip(item.id) else { return nil }
            return SquareFill.Item(index: i, id: item.id, version: version)
        }, picture: { item in
            // the library may have changed since: never one photo's picture under another's id
            guard item.index < library.count, library.item(at: item.index).id == item.id else { return nil }
            return await finalPicture(library, at: item.index, pixels: tier)
        }, pause: pause, stop: stop)
    }

    /// The nightly tidying of the phone's packs (`SquareStore.repack`), in the library's order, newest first. Files
    /// only. Returns whether it rewrote them.
    public static func repackSquares(stop: @escaping @Sendable () -> Bool) async -> Bool {
        guard let library = packsLibrary else { return false }
        var order: [(id: String, version: String)] = []
        order.reserveCapacity(library.count)
        for i in stride(from: library.count - 1, through: 0, by: -1) {
            if i % 2_000 == 0 { await Task.yield() }
            guard i < library.count else { continue }
            let item = library.item(at: i)
            if !item.id.isEmpty, let version = item.pictureVersion { order.append((item.id, version)) }
        }
        let store = squares, list = order
        return await Task.detached(priority: .utility) { (try? store.repack(order: list, shouldStop: stop)) ?? false }.value
    }

    /// The library's final picture (never a stand-in), or nil after 10 s.
    private static func finalPicture(_ library: any MediaLibrary, at index: Int, pixels: Int) async -> CGImage? {
        final class Once { var done = false; var request: (any MediaRequest)? }
        let once = Once()
        return await withCheckedContinuation { (c: CheckedContinuation<CGImage?, Never>) in
            once.request = library.requestImage(at: index, kind: .thumbnail(pixels: pixels)) { image, isFinal in
                guard isFinal || min(image.width, image.height) >= SquareStore.side, !once.done else { return }
                once.done = true
                c.resume(returning: image)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(10))
                guard !once.done else { return }
                once.done = true
                once.request?.cancel()
                c.resume(returning: nil)
            }
        }
    }
    private var columnsNow: Int { engine.placements().last?.layout.columns ?? 0 }

    public var levelsProvider: (CGFloat) -> [GridLevel] = GridLevel.standard(forWidth:) {
        didSet { needsConfiguration = true; setNeedsLayout() }
    }

    /// The level shown first, counted from the sparsest: 1 is the one before it (3 columns on a phone, as in Photos).
    public var initialLevelFromEnd = 1
    /// The level to open at, by its columns (a saved place); else `initialLevelFromEnd`.
    public var initialColumns: Int?
    /// The photo at the centre of the grid at rest (to save the place and come back to it).
    public var anchorItemID: String? { anchorID }

    public private(set) var engine = ZoomEngine()

    private let stage = UIView()
    private let monthLabels = MonthLabelsView()
    private let scrollView = UIScrollView()
    private let pinch = UIPinchGestureRecognizer()
    private let tap = UITapGestureRecognizer()
    private let selectPan = UIPanGestureRecognizer()
    private lazy var menuInteraction = UIContextMenuInteraction(delegate: self)
    /// The tile lifted by a long press: a stand-in at its frame, gone when the menu ends.
    private var lifted: UIImageView?
    private var selectStart: Int?

    /// Taps select (the delegate decides) and a sideways drag selects a run of photos; vertical drags still scroll.
    public var isSelecting = false {
        didSet {
            guard isSelecting != oldValue else { return }
            selectPan.isEnabled = isSelecting
            reloadSelection()
        }
    }
    private lazy var driver = DisplayLinkDriver { [weak self] in self?.tick($0) }

    private let store = ThumbnailStore()
    /// The phone's packs (every photo's small square) and the GPU base drawn from them, under the tiles.
    static let squares = SquareStore(folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("packs", isDirectory: true))
    private lazy var gpu = GPUGrid(store: Self.squares, delegate: self)
    private var renderers: [GridRenderer] = []
    private var retiring: [Retiring] = []
    private var hiddenIndex: Int?
    private var needsConfiguration = true
    private var hasPositioned = false
    private var isSyncing = false
    private var pinchUsesTouches = true
    private var touchStoppedScroll = false
    private var lastFocus = CGPoint.zero
    private var focusVelocityY: CGFloat = 0
    private var lastFocusTime: CFTimeInterval = 0
    private var preparedCenter: Int?
    /// The photo at the centre of the screen, by id: a reload finds it again even when items were
    /// inserted before it (months arriving oldest last).
    private var anchorID: String?
    private var anchorIndex: Int?
    private var monthTask: Task<Void, Never>?

    /// A grid on its way out: no longer part of the zoom, but still fading.
    private struct Retiring {
        let renderer: GridRenderer
        var placement: ZoomEngine.Placement
        let offset: CGFloat
    }

    // MARK: - Setup

    public override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .systemBackground
        stage.isUserInteractionEnabled = false
        addSubview(stage)
        stage.layer.insertSublayer(gpu.layer, at: 0)
        Self.views.add(self)
        addSubview(monthLabels)

        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.delegate = self
        scrollView.scrollsToTop = true
        addSubview(scrollView)

        pinch.addTarget(self, action: #selector(handlePinch))
        pinch.delegate = self
        scrollView.addGestureRecognizer(pinch)
        tap.addTarget(self, action: #selector(handleTap))
        tap.delegate = self
        scrollView.addGestureRecognizer(tap)
        selectPan.addTarget(self, action: #selector(handleSelectPan))
        selectPan.maximumNumberOfTouches = 1
        selectPan.isEnabled = false   // only while selecting: otherwise scrolling never waits on it
        selectPan.delegate = self
        scrollView.addGestureRecognizer(selectPan)
        // scrolling waits for the select drag to decline (at once, unless selecting and moving sideways)
        scrollView.panGestureRecognizer.require(toFail: selectPan)
        scrollView.addInteraction(menuInteraction)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var displayScale: CGFloat { traitCollection.displayScale > 0 ? traitCollection.displayScale : 2 }

    private func libraryChanged(from old: (any MediaLibrary)?) {
        old?.onChange = nil
        library?.onChange = { [weak self] in
            guard let self else { return }
            // never under the fingers or mid-settle (it would reset the zoom): once the grid is at rest
            guard engine.phase == .resting else { pendingReload = true; return }
            libraryDidChange()
        }
        store.removeAll()
        hasPositioned = false
        preparedCenter = nil
        reloadData()
    }

    private var pendingReload = false
    /// The tiles' accessibility elements, made once per redraw (see `accessibilityElements`).
    private var accessibilityCache: [Any]?

    /// Leaving the screen (the app locking a private grid, say): an open long-press menu and its preview go too.
    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { menuInteraction.dismissMenu(); gpu.leftScreen() }
    }

    private func libraryDidChange() {
        reloadData()
        layoutIfNeeded()
        delegate?.timelineViewDidReload(self)
        // the tiles VoiceOver (and UI tests) know about are rebuilt only when told
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    /// Reads the library again, staying where we are if possible.
    public func reloadData() {
        gpu.libraryChanged()
        needsConfiguration = true
        anchorIndex = nil
        removeAllRenderers()
        setNeedsLayout()
        monthTask?.cancel()
        monthLabels.sections = []
        guard let library else { return }
        monthTask = Task { [weak self] in
            let sections = await library.monthSections()
            guard !Task.isCancelled, let self else { return }
            monthLabels.sections = sections
            refresh()
        }
    }

    private func removeAllRenderers() {
        for renderer in renderers { renderer.tearDown() }
        for item in retiring { item.renderer.tearDown() }
        renderers.removeAll()
        retiring.removeAll()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let reconfigure = needsConfiguration || engine.viewport != bounds.size
        // Resizing a scroll view can move its offset, so note where we are first.
        let wasAtEnd = reconfigure && hasPositioned && isAtEnd
        let anchor = reconfigure && hasPositioned
            ? engine.nearestItem(to: CGPoint(x: engine.viewport.width / 2, y: engine.viewport.height / 2)) : nil
        isSyncing = true
        stage.frame = bounds
        monthLabels.frame = bounds
        scrollView.frame = bounds
        isSyncing = false
        if reconfigure { configure(keeping: anchorID.flatMap { library?.index(of: $0) } ?? anchor, atEnd: wasAtEnd) }
    }

    private func configure(keeping anchor: Int?, atEnd wasAtEnd: Bool) {
        needsConfiguration = false
        pendingReload = false   // the library is read afresh here
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let oldColumns = engine.levels.isEmpty ? nil : engine.levels[engine.level].columns

        let levels = levelsProvider(bounds.width)
        var level = initialColumns.flatMap { c in levels.firstIndex { $0.columns == c } } ?? max(levels.count - 1 - initialLevelFromEnd, 0)
        if hasPositioned, let oldColumns {
            level = levels.indices.min { abs(levels[$0].columns - oldColumns) < abs(levels[$1].columns - oldColumns) } ?? level
        }
        driver.stop()
        removeAllRenderers()
        engine.configure(levels: levels, viewport: bounds.size, itemCount: library?.count ?? 0, level: level)
        engine.topInset = contentInsets.top
        engine.bottomInset = contentInsets.bottom

        if !hasPositioned || wasAtEnd {
            engine.contentOffsetY = engine.maximumOffsetY
            hasPositioned = (library?.count ?? 0) > 0
        } else if let anchor {
            let index = min(anchor, max(engine.itemCount - 1, 0))
            let y = engine.restingRowY(of: index) + engine.restingPitch / 2 - center.y
            engine.contentOffsetY = MotionMath.clamp(y, engine.minimumOffsetY...engine.maximumOffsetY)
        }
        syncScrollView()
        refresh()
    }

    private func insetsChanged(from old: UIEdgeInsets) {
        guard !engine.levels.isEmpty else { return }
        let wasAtEnd = engine.phase == .resting && scrollView.contentOffset.y >= engine.maximumOffsetY - 1
        engine.topInset = contentInsets.top
        engine.bottomInset = contentInsets.bottom
        if wasAtEnd { engine.contentOffsetY = engine.maximumOffsetY }
        syncScrollView()
        refresh()
    }

    /// Copies the engine's idea of the content into the scroll view.
    private func syncScrollView() {
        isSyncing = true
        defer { isSyncing = false }
        var insets = contentInsets
        insets.bottom = engine.restingBottomInset
        scrollView.contentInset = insets
        scrollView.verticalScrollIndicatorInsets = contentInsets
        scrollView.contentSize = CGSize(width: bounds.width, height: engine.contentHeight)
        scrollView.contentOffset = CGPoint(x: 0, y: engine.contentOffsetY)
    }

    // MARK: - Drawing

    private func refresh() {
        let started = CACurrentMediaTime()
        defer { Self.frameCost.add(CACurrentMediaTime() - started) }
        accessibilityCache = nil   // the tiles moved: their elements are made again when next asked
        guard !engine.levels.isEmpty else { return }
        engine.contentOffsetY = scrollView.contentOffset.y
        let placements = engine.placements()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        var kept: [GridRenderer] = []
        for placement in placements {
            let renderer = renderers.first { $0.matches(placement) } ?? makeRenderer(for: placement)
            renderer.apply(placement, viewport: bounds)
            kept.append(renderer)
        }
        for renderer in renderers where !kept.contains(where: { $0 === renderer }) { renderer.tearDown() }
        renderers = kept
        for (z, renderer) in kept.enumerated() { renderer.layer.zPosition = CGFloat(z) }

        for item in retiring {
            var placement = item.placement
            placement.origin.y -= engine.contentOffsetY - item.offset
            item.renderer.apply(placement, viewport: bounds)
        }

        if !needsConfiguration, engine.phase == .resting, let library,
           let index = engine.nearestItem(to: CGPoint(x: bounds.midX, y: bounds.midY)), index != anchorIndex, index < library.count {
            anchorIndex = index
            anchorID = library.item(at: index).id
        }

        // the overview on screen (years or months), its labels fading as the grid zooms in from it
        let overviews = placements.filter { engine.levels[$0.level].isOverview }
        let overview = overviews.last(where: { $0.opacity >= 0.5 }) ?? overviews.first
        let fromOverview = overview.map { engine.currentPitch / engine.pitches[$0.level] } ?? 1
        monthLabels.update(placement: overview, years: overview.map { engine.levels[$0.level].showsYears } ?? false,
                           opacity: 1 - MotionMath.smoothstep(fromOverview, from: 1.35, to: 1.95), top: contentInsets.top + 6)
        gpu.draw(placements, levels: engine.levels, pitches: engine.pitches, viewport: bounds, offset: engine.contentOffsetY,
                 scale: displayScale)
        CATransaction.commit()
        delegate?.timelineViewDidUpdate(self)
    }

    private func makeRenderer(for placement: ZoomEngine.Placement) -> GridRenderer {
        let renderer = GridRenderer(levelIndex: placement.level, level: engine.levels[placement.level], layout: placement.layout,
                                    pitch: engine.pitches[placement.level], displayScale: displayScale, delegate: self)
        renderer.hiddenIndex = hiddenIndex
        stage.layer.addSublayer(renderer.layer)
        return renderer
    }

    /// Fades a grid out instead of removing it abruptly.
    private func retire(_ renderer: GridRenderer, above: Bool, duration: TimeInterval) {
        renderers.removeAll { $0 === renderer }
        guard var placement = currentPlacement(of: renderer) else { return renderer.tearDown() }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = placement.opacity
        fade.toValue = 0
        fade.duration = duration
        gpu.fade(placement, offset: engine.contentOffsetY, above: above, duration: duration)
        placement.opacity = 0
        renderer.layer.add(fade, forKey: "retire")
        renderer.layer.zPosition = above ? 10 : -1
        retiring.append(Retiring(renderer: renderer, placement: placement, offset: engine.contentOffsetY))
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            self?.retiring.removeAll { $0.renderer === renderer }
            renderer.tearDown()
        }
    }

    private func currentPlacement(of renderer: GridRenderer) -> ZoomEngine.Placement? {
        engine.placements().first { renderer.matches($0) }
    }

    // MARK: - Zooming

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        let focus = gesture.location(in: self)
        switch gesture.state {
        case .began:
            // Trackpad pinches report no touches.
            pinchUsesTouches = gesture.numberOfTouches >= 2
            gesture.scale = 1
            beginZoom(at: focus)
        case .changed:
            if pinchUsesTouches, gesture.numberOfTouches < 2 {
                // One finger left: the centre is about to jump to the other one. Let go.
                gesture.isEnabled = false
                gesture.isEnabled = true
                return
            }
            updateZoom(scale: gesture.scale, at: focus)
        case .ended, .cancelled, .failed:
            endZoom(velocity: gesture.scale > 0 ? gesture.velocity / gesture.scale : 0)
        default: break
        }
    }

    /// Starts an interactive zoom. Public so other input (a game controller, a test) can drive it.
    public func beginZoom(at focus: CGPoint) {
        guard engine.itemCount > 0 else { return }
        // The pinch owns vertical movement from here; cancel scrolling and momentum.
        scrollView.panGestureRecognizer.isEnabled = false
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        driver.stop()
        engine.contentOffsetY = scrollView.contentOffset.y
        engine.begin(at: focus)
        Self.motion?("Zoomen ab \(columnsNow) Spalten")
        lastFocus = focus
        lastFocusTime = CACurrentMediaTime()
        focusVelocityY = 0
        refresh()
    }

    public func updateZoom(scale: CGFloat, at focus: CGPoint) {
        let now = CACurrentMediaTime()
        let elapsed = max(now - lastFocusTime, 1 / 240)
        focusVelocityY = MotionMath.lerp(focusVelocityY, (focus.y - lastFocus.y) / elapsed, 0.35)
        lastFocus = focus
        lastFocusTime = now
        engine.update(scale: scale, focus: focus)
        refresh()
    }

    /// - Parameter velocity: Rate of change of `log(scale)` per second.
    public func endZoom(velocity: CGFloat) {
        scrollView.panGestureRecognizer.isEnabled = true
        guard engine.phase == .tracking else { return }
        let isStale = CACurrentMediaTime() - lastFocusTime > 0.1
        engine.release(velocity: isStale ? 0 : velocity, panVelocity: isStale ? 0 : focusVelocityY)
        syncScrollView()
        refresh()
        driver.start()
    }

    /// Zooms to a level, keeping the photo at `point` (the centre by default) in place.
    public func setLevel(_ level: Int, at point: CGPoint? = nil) {
        guard engine.levels.indices.contains(level), level != engine.level, engine.phase != .tracking else { return }
        let focus = point ?? CGPoint(x: bounds.midX, y: (contentInsets.top + bounds.height - contentInsets.bottom) / 2)
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        engine.contentOffsetY = scrollView.contentOffset.y
        if UIAccessibility.isReduceMotionEnabled {
            for renderer in renderers { retire(renderer, above: true, duration: 0.25) }
            engine.zoom(to: level, at: focus)
            engine.finishSettling()
            syncScrollView()
            refresh()
            if pendingReload { pendingReload = false; libraryDidChange() }   // at rest without a settle
            return
        }
        Self.motion?("Zoomen ab \(columnsNow) Spalten")   // the bar's Years · Months · All too, not only pinches
        engine.zoom(to: level, at: focus)
        syncScrollView()
        refresh()
        driver.start()
    }

    public var canZoomIn: Bool { engine.level + 1 < engine.levels.count }
    public var canZoomOut: Bool { engine.level > 0 }
    public func zoomIn() { setLevel(engine.level + 1) }
    public func zoomOut() { setLevel(engine.level - 1) }

    private func tick(_ elapsed: TimeInterval) {
        engine.contentOffsetY = scrollView.contentOffset.y
        if engine.phase == .settling, !engine.advance(by: elapsed) {
            driver.stop()
            // The denser grid underneath can show through empty cells at the very start or
            // end of the library. Let it fade rather than vanish.
            let resting = engine.placements().first
            for renderer in renderers where resting.map({ !renderer.matches($0) }) ?? true {
                fadeOutBackdrop(renderer)
            }
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
        }
        refresh()
        if engine.phase == .resting {
            driver.stop()
            if !scrollView.isDragging, !scrollView.isDecelerating { Self.motion?(nil) }
            if pendingReload { pendingReload = false; libraryDidChange() }
        }
    }

    private func fadeOutBackdrop(_ renderer: GridRenderer) {
        renderers.removeAll { $0 === renderer }
        if let placement = renderer.lastPlacement { gpu.fade(placement, offset: engine.contentOffsetY, above: false, duration: 0.2) }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = renderer.layer.opacity
        fade.toValue = 0
        fade.duration = 0.2
        renderer.layer.opacity = 0
        renderer.layer.zPosition = -1
        renderer.layer.add(fade, forKey: "retire")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { renderer.tearDown() }
    }

    // MARK: - Taps

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard !touchStoppedScroll, engine.phase != .tracking else { return }
        let point = gesture.location(in: self)
        guard let index = engine.item(at: point), let placement = engine.dominantPlacement else { return }
        if engine.levels[placement.level].isOverview {
            // one level in, keeping the tapped photo under the finger (not straight to the start level)
            setLevel(min(placement.level + 1, engine.levels.count - 1), at: point)
        } else {
            delegate?.timelineView(self, didSelectItemAt: index)
        }
    }

    // MARK: - Items on screen

    /// Where an item is drawn, in this view's coordinates. Nil if its row is hidden.
    public func frameForItem(at index: Int) -> CGRect? { engine.frame(ofItemAt: index) }
    /// The item at (or nearest) a point of this view.
    public func item(nearest point: CGPoint) -> Int? { engine.nearestItem(to: point) }

    /// The picture on hand for an item, whatever its resolution.
    public func thumbnail(forItemAt index: Int) -> CGImage? {
        guard let library, (0..<library.count).contains(index) else { return nil }
        let tier = ThumbnailStore.tiers[ThumbnailStore.tiers.count - 1]
        return store.bestImage(for: library.item(at: index).id, tier: tier)?.image
            ?? renderers.last?.image(forItemAt: index)
    }

    /// The scroll view under the tiles, for iOS 26's scroll edge effects (a header registers itself with
    /// `UIScrollEdgeElementContainerInteraction`; the effect blurs the tiles behind it).
    public var edgeEffectScrollView: UIScrollView { scrollView }

    /// Reads every visible tile's selection again (`TimelineViewDelegate.timelineView(_:isItemSelectedAt:)`).
    public func reloadSelection() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for renderer in renderers { renderer.refreshSelection() }
        CATransaction.commit()
    }

    @objc private func handleSelectPan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            selectStart = engine.item(at: point)
            if let selectStart { delegate?.timelineView(self, didDragSelectFrom: selectStart, to: selectStart, ended: false) }
        case .changed:
            // shortcut: no scrolling at the screen's edges while dragging; select a longer run in steps (scroll, drag again)
            guard let selectStart, let index = engine.item(at: point) else { return }
            delegate?.timelineView(self, didDragSelectFrom: selectStart, to: index, ended: false)
        case .ended, .cancelled, .failed:
            if let selectStart {
                delegate?.timelineView(self, didDragSelectFrom: selectStart, to: engine.item(at: point) ?? selectStart, ended: true)
            }
            selectStart = nil
        default: break
        }
    }

    /// Reads these items' badges again (`MediaItem.badgeSymbol`) without reloading anything else.
    public func reloadItems(_ indices: some Sequence<Int>) {
        let set = Set(indices)
        guard !set.isEmpty else { return }
        for renderer in renderers { renderer.refreshBadges(set) }
    }

    /// Leaves a hole where an item is, while something else is drawing it.
    public func setHiddenItem(_ index: Int?) {
        hiddenIndex = index
        gpu.hiddenIndex = index
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for renderer in renderers { renderer.hiddenIndex = index }
        CATransaction.commit()
    }

    /// Indices inside the area not covered by bars.
    public var visibleItems: ClosedRange<Int>? {
        let safe = bounds.inset(by: contentInsets)
        guard safe.height > 0,
              let first = engine.nearestItem(to: CGPoint(x: 1, y: safe.minY + 1)),
              let last = engine.nearestItem(to: CGPoint(x: safe.maxX - 1, y: safe.maxY - 1)), first <= last else { return nil }
        return first...last
    }

    public var isAtEnd: Bool { scrollView.contentOffset.y >= engine.maximumOffsetY - 1 }

    /// Scrolls an item into the clear, without animation, if any of it is covered; `centered`: into the middle anyway.
    public func revealItem(at index: Int, centered: Bool = false) {
        guard engine.phase == .resting, (0..<engine.itemCount).contains(index) else { return }
        let safe = bounds.inset(by: contentInsets)
        if !centered, let frame = frameForItem(at: index), frame.minY >= safe.minY - 1, frame.maxY <= safe.maxY + 1 { return }
        let y = engine.restingRowY(of: index) + engine.restingPitch / 2 - safe.midY
        engine.contentOffsetY = MotionMath.clamp(y, engine.minimumOffsetY...engine.maximumOffsetY)
        syncScrollView()
        refresh()
    }

    public func scrollToEnd() {
        scrollView.setContentOffset(CGPoint(x: 0, y: engine.maximumOffsetY), animated: true)
    }

    private func prepareNeighbours() {
        guard let library, engine.phase == .resting, let visible = visibleItems else { return }
        let center = (visible.lowerBound + visible.upperBound) / 2
        let span = visible.count
        if let preparedCenter, abs(preparedCenter - center) < max(span / 3, 1) { return }
        preparedCenter = center
        let tier = ThumbnailStore.tier(forPixels: engine.restingPitch * displayScale)
        library.prepareThumbnails(for: max(0, visible.lowerBound - span)..<min(library.count, visible.upperBound + span + 1), pixels: tier)
    }

    /// Near the start of the library the first row may begin with empty cells, left over from
    /// anchoring a zoom further down. Dissolve into the gap-free arrangement before it shows.
    private func closeLeadingGapIfNeeded() {
        guard engine.phase == .resting, engine.levelPhase != 0,
              engine.contentOffsetY < engine.minimumOffsetY + bounds.height * 0.75 else { return }
        for renderer in renderers { retire(renderer, above: true, duration: 0.25) }
        engine.resetPhase()
        isSyncing = true
        scrollView.contentSize.height = engine.contentHeight
        isSyncing = false
    }
}

// MARK: - Scrolling

extension TimelineView: UIScrollViewDelegate {
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isSyncing, engine.phase != .tracking else { return }
        engine.contentOffsetY = scrollView.contentOffset.y
        closeLeadingGapIfNeeded()
        prepareNeighbours()
        // While settling, the display link is about to draw this offset anyway.
        if !driver.isRunning { refresh() }
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        Self.motion?("Scrollen \(columnsNow) Spalten")
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate, engine.phase == .resting { Self.motion?(nil) }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if engine.phase == .resting { Self.motion?(nil) }
    }
}

extension TimelineView: UIGestureRecognizerDelegate {
    public override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === selectPan else { return super.gestureRecognizerShouldBegin(gesture) }
        let v = selectPan.velocity(in: self)
        return isSelecting && engine.phase == .resting && abs(v.x) > abs(v.y) * 1.2
    }

    public func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture === pinch && other === scrollView.panGestureRecognizer
    }

    public func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // A touch that stops a moving list should not also open a photo.
        if gesture === tap { touchStoppedScroll = scrollView.isDecelerating }
        return true
    }
}

// MARK: - Tiles

extension TimelineView: GridRendererDelegate {
    func rendererItem(at index: Int) -> MediaItem {
        library?.item(at: index) ?? MediaItem(id: "", creationDate: nil, pixelSize: .zero)
    }

    func rendererImage(for id: String, tier: Int) -> (image: CGImage, isExact: Bool)? {
        store.bestImage(for: id, tier: tier)
    }

    /// Read on the main thread per new tile, the squares cost 5-column frames up to 24–45 ms on the phone (2026-12-17).
    func rendererSquare(for item: MediaItem, handler: @escaping @MainActor (CGImage) -> Void) -> CGImage? {
        let id = item.id, version = item.pictureVersion ?? ""
        guard Self.squares.slot(id: id, version: version) != nil else { return nil }
        let key = "\(id)|\(version)|\(Self.squares.generation)"
        if let kept = Self.squareImages.object(forKey: key as NSString) { return kept }
        let store = Self.squares
        Self.squareQueue.async {
            guard let square = store.square(id: id, version: version) else { return }
            let box = SendableBox(square)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.squareImages.setObject(box.value, forKey: key as NSString, cost: SquareStore.squareBytes)
                    handler(box.value)
                }
            }
        }
        return nil
    }
    /// One queue: a zoom into 5 columns makes ~75 tiles at once, which must not start 75 threads (Gate 3).
    private static let squareQueue = DispatchQueue(label: "FluidTimeline.TileSquares", qos: .userInitiated)
    /// Squares shown lately (16 KiB each): a tile coming back takes its square in the first frame.
    private static let squareImages: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 24 << 20
        return cache
    }()

    func rendererIsSelected(at index: Int) -> Bool {
        isSelecting && delegate?.timelineView(self, isItemSelectedAt: index) == true
    }

    func rendererLoad(at index: Int, id: String, tier: Int, handler: @escaping @MainActor (CGImage) -> Void) -> any MediaRequest {
        guard let library else { return NoRequest() }
        return library.requestImage(at: index, kind: .thumbnail(pixels: tier)) { [store] image, isFinal in
            store.store(image, isFinal: isFinal, for: id, tier: tier)
            handler(image)
        }
    }

    private struct NoRequest: MediaRequest { func cancel() {} }
}

extension TimelineView: GPUGridDelegate {
    func gridItem(at index: Int) -> MediaItem { rendererItem(at: index) }
    func gridIndex(of id: String) -> Int? { library?.index(of: id) }

    func gridSquare(at index: Int, handler: @escaping @MainActor (CGImage) -> Void) -> any MediaRequest {
        guard let library else { return NoRequest() }
        let tier = ThumbnailStore.tiers[0], id = library.item(at: index).id
        return library.requestImage(at: index, kind: .thumbnail(pixels: tier)) { [store] image, isFinal in
            store.store(image, isFinal: isFinal, for: id, tier: tier)
            // a blur stand-in (32 px) must never become the square; a 64 px picture is all a square needs, final or
            // not (PhotoKit may mark its one fast picture as degraded)
            if isFinal || min(image.width, image.height) >= SquareStore.side { handler(image) }
        }
    }
}

// MARK: - Long press

extension TimelineView: UIContextMenuInteractionDelegate {
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        let point = interaction.view.map { convert(location, from: $0) } ?? location
        guard engine.phase == .resting, !isSelecting, let placement = engine.dominantPlacement,
              !engine.levels[placement.level].isOverview, let index = engine.item(at: point),
              let menu = delegate?.timelineView(self, menuForItemAt: index) else { return nil }
        let item = library?.item(at: index)
        let image = thumbnail(forItemAt: index)
        let room = bounds.width
        return UIContextMenuConfiguration(identifier: NSNumber(value: index), previewProvider: {
            // the whole photo, at its own proportions (the tile shows a square crop)
            guard let image, let item else { return nil }
            let preview = UIViewController()
            let view = UIImageView(image: UIImage(cgImage: image))
            view.contentMode = .scaleAspectFill
            view.clipsToBounds = true
            preview.view = view
            let width = min(room - 40, 360)
            preview.preferredContentSize = CGSize(width: width, height: min(width / max(item.aspectRatio, 0.3), 520))
            return preview
        }, actionProvider: { _ in menu })
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        // lift the tile itself: a stand-in at its frame with its picture
        guard let index = (configuration.identifier as? NSNumber)?.intValue, let frame = frameForItem(at: index) else { return nil }
        let stand = UIImageView(frame: frame)
        stand.image = thumbnail(forItemAt: index).map { UIImage(cgImage: $0) }
        stand.contentMode = .scaleAspectFill
        stand.clipsToBounds = true
        addSubview(stand)
        lifted = stand
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: stand.bounds, cornerRadius: 6)
        return UITargetedPreview(view: stand, parameters: parameters)
    }

    /// The menu closing: it shrinks back into the stand-in, which then goes.
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        lifted.map { UITargetedPreview(view: $0) }
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                       animator: (any UIContextMenuInteractionAnimating)?) {
        let stand = lifted
        lifted = nil
        if let animator { animator.addCompletion { stand?.removeFromSuperview() } } else { stand?.removeFromSuperview() }
    }

    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                                       animator: any UIContextMenuInteractionCommitAnimating) {
        // tapping the preview opens the photo, as in Photos
        guard let index = (configuration.identifier as? NSNumber)?.intValue else { return }
        animator.preferredCommitStyle = .dismiss
        animator.addCompletion { [weak self] in
            guard let self else { return }
            delegate?.timelineView(self, didSelectItemAt: index)
        }
    }
}

// MARK: - Accessibility and keyboard

extension TimelineView {
    public override var accessibilityElements: [Any]? {
        get {
            // Made once per redraw and kept: accessibility asks many times while it sorts, and making every tile's
            // element (a formatted date each) on every ask kept a UI test's snapshot on the main thread for 30 s
            // (sampled 2026-12-13). VoiceOver asks the same way.
            if let accessibilityCache { return accessibilityCache }
            let made = makeAccessibilityElements()
            accessibilityCache = made
            return made
        }
        set {}
    }

    private func makeAccessibilityElements() -> [Any] {
        do {
            guard let placement = engine.dominantPlacement, let visible = visibleItems else { return [] }
            return visible.compactMap { index -> UIAccessibilityElement? in
                guard let frame = engine.frame(ofItemAt: index) else { return nil }
                let item = rendererItem(at: index)
                let element = TileAccessibilityElement(accessibilityContainer: self)
                element.accessibilityFrameInContainerSpace = frame.intersection(bounds)
                element.accessibilityTraits = [.image, .button]
                let kind = item.isVideo ? localized("Video") : localized("Photo")
                element.accessibilityLabel = item.creationDate.map { "\(kind), \($0.formatted(date: .long, time: .shortened))" } ?? kind
                element.onActivate = { [weak self] in
                    guard let self else { return false }
                    if engine.levels[placement.level].isOverview {
                        setLevel(min(placement.level + 1, engine.levels.count - 1), at: CGPoint(x: frame.midX, y: frame.midY))
                    } else {
                        delegate?.timelineView(self, didSelectItemAt: index)
                    }
                    return true
                }
                element.accessibilityCustomActions = [
                    UIAccessibilityCustomAction(name: localized("Zoom In")) { [weak self] _ in self?.zoomIn(); return true },
                    UIAccessibilityCustomAction(name: localized("Zoom Out")) { [weak self] _ in self?.zoomOut(); return true },
                ]
                return element
            }
        }
    }

    public override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let page = bounds.inset(by: contentInsets).height
        let delta: CGFloat
        switch direction {
        case .up, .previous: delta = -page
        case .down, .next: delta = page
        default: return false
        }
        let y = MotionMath.clamp(scrollView.contentOffset.y + delta, engine.minimumOffsetY...engine.maximumOffsetY)
        guard y != scrollView.contentOffset.y else { return false }
        scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
        return true
    }

    private final class TileAccessibilityElement: UIAccessibilityElement {
        var onActivate: (() -> Bool)?
        override func accessibilityActivate() -> Bool { onActivate?() ?? false }
    }
}
#endif
