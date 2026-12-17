#if canImport(UIKit)
import AVKit
import UIKit

/// What the viewer needs from whatever it was opened from.
@MainActor
public protocol ViewerControllerDelegate: AnyObject {
    /// Where the item's thumbnail is, in the viewer's coordinates. Nil if it is not on screen.
    func viewer(_ viewer: ViewerController, frameForItemAt index: Int) -> CGRect?
    func viewer(_ viewer: ViewerController, thumbnailForItemAt index: Int) -> CGImage?
    /// The viewer is now showing this item: bring its thumbnail on screen and hide it, so the
    /// photo has somewhere to land. Nil means nothing is being shown.
    func viewer(_ viewer: ViewerController, didShowItemAt index: Int?)
    /// The viewer is done and can be removed.
    func viewerDidClose(_ viewer: ViewerController)
    /// More actions for an item, behind the "…" button at the top. Nil: no button.
    func viewer(_ viewer: ViewerController, menuForItemAt index: Int) -> UIMenu?
    /// Shares the item (e.g. its original). False: the viewer shares the picture on screen.
    func viewer(_ viewer: ViewerController, shareItemAt index: Int, from source: UIView) -> Bool
    /// Whether this item has a trash button (checked on every page).
    func viewer(_ viewer: ViewerController, canDeleteItemAt index: Int) -> Bool
    /// The trash button was tapped: confirm and delete.
    func viewer(_ viewer: ViewerController, deleteItemAt index: Int, from source: UIView)
}

public extension ViewerControllerDelegate {
    func viewer(_ viewer: ViewerController, menuForItemAt index: Int) -> UIMenu? { nil }
    func viewer(_ viewer: ViewerController, shareItemAt index: Int, from source: UIView) -> Bool { false }
    func viewer(_ viewer: ViewerController, canDeleteItemAt index: Int) -> Bool { false }
    func viewer(_ viewer: ViewerController, deleteItemAt index: Int, from source: UIView) {}
}

/// A full-screen photo browser that opens out of, and closes back into, a thumbnail.
///
/// The transition is not a timeline but a spring that always knows its current frame and
/// velocity. The photo can be caught while it opens, thrown while it is dragged, and the list
/// underneath can be scrolled while it lands.
@MainActor
public final class ViewerController: UIViewController {
    public weak var delegate: ViewerControllerDelegate?
    public private(set) var currentIndex: Int { didSet { currentID = library.item(at: currentIndex).id } }
    private var currentID: String?

    private enum State { case opening, open, dragging, returning, closing }

    private let library: any MediaLibrary
    private var state = State.opening
    private let backdrop = UIView()
    private let pager = UIScrollView()
    private let hero = HeroView()
    private let infoPanel = InfoPanelView()
    private let topBar = UIView()
    private let bottomBar = UIView()
    private let titlePill = Glass.capsule()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let backButton = Glass.button(symbol: "chevron.backward", label: localized("Back"))
    private let shareButton = Glass.button(symbol: "square.and.arrow.up", label: localized("Share"))
    private let actionPill = Glass.capsule()
    private let favoriteButton = Glass.plainButton(symbol: "heart", label: localized("Favorite"))
    private let infoButton = Glass.plainButton(symbol: "info.circle", label: localized("Info"))
    private let filmstrip = FilmstripView()
    private let moreButton = Glass.button(symbol: "ellipsis", label: localized("More"))
    private let muteButton = Glass.button(symbol: "speaker.wave.2.fill", label: localized("Mute"))
    private let videoControls = VideoControlsView()
    private let liveBadge = Glass.button(symbol: "livephoto", title: "LIVE", label: localized("Live Photo"))
    private let livePress = UILongPressGestureRecognizer()
    private let deleteButton = Glass.button(symbol: "trash", label: localized("Delete"))

    private lazy var driver = DisplayLinkDriver { [weak self] in self?.tick($0) }
    private var heroRect = SpringRect(.zero)
    private var heroRequest: (any MediaRequest)?
    /// The photo's frame when the current transition began, and the backdrop's opacity then.
    private var transitionStart = CGRect.zero
    private var transitionStartAlpha: CGFloat = 0
    private var info = SpringValue(0)
    private var infoAtDragStart: CGFloat = 0
    private var isDraggingInfo = false
    private var chromeVisible = true
    /// Fades the bars while the photo is being dragged away.
    private var chromePresence: CGFloat = 0
    private var dragAnchor = CGPoint.zero

    private var pages: [Int: PageView] = [:]
    private var pagePool: [PageView] = []
    private let store = ThumbnailStore()
    private var isLayingOut = false

    private let dismissPan = UIPanGestureRecognizer()
    private let dismissPinch = UIPinchGestureRecognizer()
    private let singleTap = UITapGestureRecognizer()
    private let doubleTap = UITapGestureRecognizer()

    private static let pageGap: CGFloat = 40

    /// Waits a moment on a settled photo, then asks for its original (D44); swiping on cancels it.
    private var dwell: Task<Void, Never>?

    /// The current page's player: its video, or a Live Photo's motion.
    private var video: VideoPlayback?
    @MainActor private final class VideoPlayback {
        var index: Int
        var id: String
        let isLive: Bool
        var player: AVPlayer?
        var task: Task<Void, Never>?
        var ready: NSKeyValueObservation?
        var timeObserver: Any?
        var endObserver: (any NSObjectProtocol)?
        var atEnd = false
        /// A Live Photo held (from the start, with sound, larger) rather than its hint on arrival.
        var held = false
        /// The clip's still-image time: the hint ends on it.
        var still = CMTime.zero
        /// Shown when its first frame is in (a Live Photo's: only while it plays: a paused frame never covers the photo).
        var showing = true
        /// Each start and end of a Live Photo's motion: a timer of an earlier one leaves a later one alone.
        var run = 0
        init(index: Int, id: String, isLive: Bool) { self.index = index; self.id = id; self.isLive = isLive }
    }
    /// The Live Photo whose hint played on arriving at it: never again until another photo was shown (Photos plays
    /// nothing on a bounce at the end of the library).
    private var hintedID: String?
    private static let relativeDay: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.doesRelativeDateFormatting = true
        f.timeZone = .autoupdatingCurrent   // as `isDateInToday`, after a trip across zones too
        f.locale = .autoupdatingCurrent
        return f
    }()
    /// Sound on or off for every video this visit, as in Photos.
    private var muted = false

    public init(library: any MediaLibrary, index: Int) {
        self.library = library
        currentIndex = index
        currentID = library.item(at: index).id
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// However the viewer goes (closed, or dismissed with its grid at sign-out), nothing keeps playing.
    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        detachVideo()
        driver.stop()
    }

    public override var prefersStatusBarHidden: Bool { !chromeVisible || info.target > 0.5 }
    public override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
    public override var prefersHomeIndicatorAutoHidden: Bool { !chromeVisible }

    // MARK: - View

    public override func loadView() { view = ViewerView() }

    public override func viewDidLoad() {
        super.viewDidLoad()
        backdrop.backgroundColor = .systemBackground
        backdrop.alpha = 0
        view.addSubview(backdrop)

        pager.isPagingEnabled = true
        pager.showsHorizontalScrollIndicator = false
        pager.contentInsetAdjustmentBehavior = .never
        pager.delegate = self
        pager.isHidden = true
        view.addSubview(pager)
        view.addSubview(hero)
        infoPanel.alpha = 0
        view.addSubview(infoPanel)
        buildChrome()
        buildGestures()
    }

    private func buildChrome() {
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        subtitleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        for label in [titleLabel, subtitleLabel] { label.textAlignment = .center }
        titlePill.isUserInteractionEnabled = false
        titlePill.contentView.addSubview(titleLabel)
        titlePill.contentView.addSubview(subtitleLabel)
        topBar.addSubview(titlePill)
        topBar.addSubview(backButton)
        topBar.addSubview(moreButton)
        topBar.addSubview(muteButton)
        muteButton.addAction(UIAction { [weak self] _ in self?.toggleMute() }, for: .primaryActionTriggered)
        liveBadge.isUserInteractionEnabled = false
        liveBadge.accessibilityTraits = .staticText   // a label here, not a button that does nothing
        liveBadge.configuration?.imagePadding = 4
        liveBadge.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: 11, weight: .bold)
        liveBadge.configuration?.attributedTitle = AttributedString("LIVE", attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 11, weight: .bold)]))
        topBar.addSubview(liveBadge)
        videoControls.onPlayPause = { [weak self] in self?.togglePlayback() }
        videoControls.onSeek = { [weak self] seconds, ended in self?.seek(to: seconds, ended: ended) }
        videoControls.alpha = 0
        view.addSubview(videoControls)
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { return done([]) }
            done(delegate?.viewer(self, menuForItemAt: currentIndex)?.children ?? [])
        }])
        bottomBar.addSubview(deleteButton)
        deleteButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            delegate?.viewer(self, deleteItemAt: currentIndex, from: deleteButton)
        }, for: .primaryActionTriggered)
        backButton.addAction(UIAction { [weak self] _ in self?.close() }, for: .primaryActionTriggered)

        actionPill.contentView.addSubview(favoriteButton)
        actionPill.contentView.addSubview(infoButton)
        bottomBar.addSubview(actionPill)
        bottomBar.addSubview(shareButton)
        favoriteButton.addAction(UIAction { [weak self] _ in self?.toggleFavorite() }, for: .primaryActionTriggered)
        infoButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            setInfo(open: info.target < 0.5)
        }, for: .primaryActionTriggered)
        shareButton.addAction(UIAction { [weak self] _ in self?.share() }, for: .primaryActionTriggered)

        filmstrip.count = library.count
        filmstrip.aspectOfItem = { [library] in library.item(at: $0).aspectRatio }
        filmstrip.cachedThumbnail = { [store, library] in store.bestImage(for: library.item(at: $0).id, tier: 96)?.image }
        filmstrip.loadThumbnail = { [store, library] index, handler in
            let id = library.item(at: index).id
            return library.requestImage(at: index, kind: .thumbnail(pixels: 96)) { image, isFinal in
                store.store(image, isFinal: isFinal, for: id, tier: 96)
                handler(image)
            }
        }
        filmstrip.onScrub = { [weak self] in self?.show(index: $0) }

        for bar in [topBar, filmstrip, bottomBar] as [UIView] {
            bar.alpha = 0
            view.addSubview(bar)
        }
    }

    private func buildGestures() {
        dismissPan.addTarget(self, action: #selector(handlePan))
        dismissPan.maximumNumberOfTouches = 1
        dismissPan.delegate = self
        view.addGestureRecognizer(dismissPan)
        pager.panGestureRecognizer.require(toFail: dismissPan)

        dismissPinch.addTarget(self, action: #selector(handlePinch))
        dismissPinch.delegate = self
        view.addGestureRecognizer(dismissPinch)

        livePress.minimumPressDuration = 0.25
        livePress.addTarget(self, action: #selector(handleLivePress))
        livePress.delegate = self
        view.addGestureRecognizer(livePress)

        doubleTap.numberOfTapsRequired = 2
        doubleTap.addTarget(self, action: #selector(handleDoubleTap))
        doubleTap.delegate = self
        view.addGestureRecognizer(doubleTap)
        singleTap.addTarget(self, action: #selector(handleSingleTap))
        singleTap.delegate = self
        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        isLayingOut = true
        defer { isLayingOut = false }
        let bounds = view.bounds, safe = view.safeAreaInsets
        backdrop.frame = bounds

        let top = max(safe.top, 12), bottom = max(safe.bottom - 6, 16)
        let wide = min(bounds.width, 700), x = (bounds.width - wide) / 2
        // Photos' place (measured on the Simulator, D5): the buttons centred 22 pt below the safe area, 16 pt in
        topBar.frame = CGRect(x: x, y: top, width: wide, height: 44)
        backButton.frame = CGRect(x: 16, y: 0, width: 44, height: 44)
        moreButton.frame = CGRect(x: wide - 16 - 44, y: 0, width: 44, height: 44)
        // beside the "…" menu, or in its place when the photo has none (a phone-only video)
        muteButton.frame = CGRect(x: wide - 16 - 44 - (moreButton.isHidden ? 0 : 54), y: 0, width: 44, height: 44)
        liveBadge.frame = CGRect(x: 16, y: 44 + 10, width: 64, height: 28)   // under the back button, as in Photos
        layoutTitle()
        bottomBar.frame = CGRect(x: x, y: bounds.height - bottom - 48, width: wide, height: 48)
        shareButton.frame = CGRect(x: 28, y: 0, width: 48, height: 48)
        deleteButton.frame = CGRect(x: wide - 28 - 48, y: 0, width: 48, height: 48)
        actionPill.frame = CGRect(x: wide / 2 - 58, y: 0, width: 116, height: 48)
        favoriteButton.frame = CGRect(x: 4, y: 0, width: 54, height: 48)
        infoButton.frame = CGRect(x: 58, y: 0, width: 54, height: 48)
        filmstrip.frame = CGRect(x: 20, y: bottomBar.frame.minY - 8 - 44, width: bounds.width - 40, height: 44)
        videoControls.frame = CGRect(x: 16, y: bottomBar.frame.minY - 10 - 52, width: bounds.width - 32, height: 52)

        let stride = bounds.width + Self.pageGap
        pager.frame = CGRect(x: 0, y: 0, width: stride, height: bounds.height)
        pager.contentSize = CGSize(width: stride * CGFloat(library.count), height: bounds.height)
        // never under the finger or mid-glide: setting it there stopped the pager halfway between two photos (C1)
        if !pager.isDragging, !pager.isDecelerating { pager.contentOffset.x = stride * CGFloat(currentIndex) }
        for (index, page) in pages {
            layout(page, at: index)
            page.setCardArea(cardArea, animated: false)
        }
        infoPanel.bounds.size = CGSize(width: bounds.width, height: bounds.height * 0.55)
        if state == .open { updatePages() }
        applyInfo()
    }

    /// Call after the library's contents change.
    public func libraryDidChange() {
        guard state != .closing else { return }
        guard library.count > 0 else { return finishClosing() }
        // the photo on screen is still there (a backup landing, say): move the pages, keep the video and the zoom
        if state == .open, let id = currentID, let now = library.index(of: id), pages[currentIndex]?.itemID == id {
            var moved: [Int: PageView] = [:]
            for (_, page) in pages {
                if let pid = page.itemID, let i = library.index(of: pid), moved[i] == nil {
                    page.move(to: i, id: library.item(at: i).id)
                    moved[i] = page
                } else {
                    page.prepareForReuse()
                    page.removeFromSuperview()
                    pagePool.append(page)
                }
            }
            pages = moved
            if let video {
                if let i = library.index(of: video.id) { video.index = i; video.id = library.item(at: i).id } else { detachVideo() }
            }
            currentIndex = now
            filmstrip.count = library.count
            filmstrip.reload()
            filmstrip.setPosition(CGFloat(currentIndex))
            updateItemDetails()
            view.setNeedsLayout()
            view.layoutIfNeeded()
            updatePages()
            delegate?.viewer(self, didShowItemAt: currentIndex)
            if video == nil { attachVideo() }   // a player still in place keeps its state (paused stays paused)
            return
        }
        for (_, page) in pages {
            page.prepareForReuse()
            page.removeFromSuperview()
            pagePool.append(page)
        }
        detachVideo()
        pages.removeAll()
        // the same photo if it is still there (items may have been inserted before it), else the nearest place
        currentIndex = currentID.flatMap { library.index(of: $0) } ?? min(currentIndex, library.count - 1)
        filmstrip.count = library.count
        filmstrip.reload()
        filmstrip.setPosition(CGFloat(currentIndex))
        updateItemDetails()
        view.setNeedsLayout()
        view.layoutIfNeeded()
        delegate?.viewer(self, didShowItemAt: currentIndex)
        attachVideo()
    }

    private func layoutTitle() {
        let width = max(titleLabel.intrinsicContentSize.width, subtitleLabel.intrinsicContentSize.width) + 44
        let available = max(topBar.bounds.width - 2 * 76, 0)
        titlePill.frame = CGRect(x: (topBar.bounds.width - min(width, available)) / 2, y: 0, width: min(width, available), height: 44)
        titleLabel.frame = CGRect(x: 8, y: 6, width: titlePill.bounds.width - 16, height: 19)
        subtitleLabel.frame = CGRect(x: 8, y: 25, width: titlePill.bounds.width - 16, height: 14)
    }

    // MARK: - Opening and closing

    /// Grows out of the thumbnail. Call once the view is in the hierarchy and laid out.
    public func open() {
        view.layoutIfNeeded()
        let item = library.item(at: currentIndex)
        let target = fit(item)
        let source = delegate?.viewer(self, frameForItemAt: currentIndex)
        let start = source ?? target.insetBy(dx: target.width * 0.1, dy: target.height * 0.1)

        loadHero()
        delegate?.viewer(self, didShowItemAt: currentIndex)
        updateItemDetails()
        filmstrip.setPosition(CGFloat(currentIndex))

        state = .opening
        hintedID = nil   // opened: its hint plays
        transitionStart = start
        transitionStartAlpha = 0
        heroRect = SpringRect(start)
        heroRect.target = target
        hero.frame = start
        hero.layoutIfNeeded()
        UIView.animate(withDuration: 0.2) {
            self.chromePresence = 1
            self.applyChrome()
        }
        if UIAccessibility.isReduceMotionEnabled {
            hero.frame = target
            hero.alpha = 0
            UIView.animate(withDuration: 0.25) {
                self.hero.alpha = 1
                self.backdrop.alpha = 1
            } completion: { _ in
                if self.state == .opening { self.finishOpening() }
            }
        } else {
            driver.start()
        }
    }

    private func loadHero() {
        let item = library.item(at: currentIndex), index = currentIndex
        hero.reset()
        hero.isHidden = false
        hero.alpha = 1
        hero.setImage(delegate?.viewer(self, thumbnailForItemAt: index), aspect: item.aspectRatio)
        heroRequest?.cancel()
        heroRequest = library.requestImage(at: index, kind: .full(maxPixels: fullPixels)) { [weak self] image, _ in
            guard let self, currentIndex == index else { return }
            hero.setImage(image, aspect: item.aspectRatio)
        }
    }

    private func finishOpening() {
        state = .open
        driver.stop()
        backdrop.alpha = 1
        pager.isHidden = false
        pager.isScrollEnabled = true
        updatePages()
        pages[currentIndex]?.layoutIfNeeded()
        hero.isHidden = true
        chromePresence = 1
        applyChrome()
        attachVideo()
    }

    /// Shrinks back into the thumbnail.
    public func close(velocity: CGPoint = .zero) {
        guard state != .closing else { return }
        if state == .open || state == .opening { beginTransitionFromPage() }
        state = .closing
        pager.isHidden = true
        info = SpringValue(0)
        infoPanel.alpha = 0
        view.isUserInteractionEnabled = false
        chromeVisible = true
        setNeedsStatusBarAppearanceUpdate()
        UIView.animate(withDuration: 0.15) {
            self.chromePresence = 0
            self.applyChrome()
        }

        transitionStart = heroRect.rect
        transitionStartAlpha = backdrop.alpha
        guard let target = delegate?.viewer(self, frameForItemAt: currentIndex), !UIAccessibility.isReduceMotionEnabled else {
            driver.stop()
            UIView.animate(withDuration: 0.25) {
                self.hero.alpha = 0
                self.backdrop.alpha = 0
            } completion: { _ in self.finishClosing() }
            return
        }
        heroRect.target = target
        heroRect.setCenterVelocity(CGPoint(x: MotionMath.clamp(velocity.x, -2500...2500), y: MotionMath.clamp(velocity.y, -2500...2500)))
        driver.start()
    }

    private func finishClosing() {
        detachVideo()
        driver.stop()
        heroRequest?.cancel()
        delegate?.viewer(self, didShowItemAt: nil)
        delegate?.viewerDidClose(self)
    }

    /// Swaps the page for the hero without anything appearing to happen.
    private func beginTransitionFromPage() {
        driver.stop()
        video?.player?.pause()   // the photo flies as the video's still; play resumes if it comes back
        if let page = pages[currentIndex], state == .open {
            let rect = page.convert(page.imageRect, to: view)
            heroRect = SpringRect(rect)
            hero.reset()
            hero.alpha = 1
            hero.isHidden = false
            hero.setImage(page.image?.cgImage ?? delegate?.viewer(self, thumbnailForItemAt: currentIndex), aspect: page.aspect)
            hero.frame = rect
            hero.layoutIfNeeded()
        } else {
            heroRect = SpringRect(hero.frame)
        }
        pager.isHidden = true
        transitionStart = heroRect.rect
        transitionStartAlpha = backdrop.alpha
    }

    private func tick(_ elapsed: TimeInterval) {
        switch state {
        case .opening, .returning:
            heroRect.advance(by: elapsed, spring: state == .opening ? .viewerOpen : .viewerCancel)
            hero.frame = heroRect.rect
            let progress = sizeProgress(from: transitionStart, to: heroRect.target)
            let eased = state == .opening ? MotionMath.smoothstep(progress, from: 0.15, to: 1) : progress
            backdrop.alpha = MotionMath.lerp(transitionStartAlpha, 1, eased)
            if heroRect.isSettled { finishOpening() }
        case .closing:
            // The list may be scrolling; keep aiming at wherever the thumbnail is now.
            if let target = delegate?.viewer(self, frameForItemAt: currentIndex) { heroRect.target = target }
            heroRect.advance(by: elapsed, spring: .viewerClose)
            hero.frame = heroRect.rect
            let progress = sizeProgress(from: transitionStart, to: heroRect.target)
            backdrop.alpha = transitionStartAlpha * (1 - MotionMath.smoothstep(progress, from: 0, to: 0.8))
            if heroRect.isSettled { finishClosing() }
        case .open:
            info.advance(by: elapsed, spring: .panel)
            if info.isSettled(within: 0.0008) {
                info = SpringValue(info.target)
                driver.stop()
            }
            applyInfo()
        case .dragging:
            driver.stop()
        }
    }

    /// How far the hero's size has got between two rects. Robust to either axis not changing.
    private func sizeProgress(from a: CGRect, to b: CGRect) -> CGFloat {
        let now = heroRect.rect
        return MotionMath.progress(now.width + now.height, from: a.width + a.height, to: b.width + b.height)
    }

    // MARK: - Dragging

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view), velocity = gesture.velocity(in: view)
        switch gesture.state {
        case .began:
            if state == .open, velocity.y < 0 || info.target > 0.5 || info.value > 0.01 {
                isDraggingInfo = true
                infoAtDragStart = CGFloat(info.value)
                driver.stop()
                updateInfoChrome(open: true)
            } else {
                isDraggingInfo = false
                beginDrag(at: gesture.location(in: view))
            }
        case .changed:
            if isDraggingInfo {
                let travel = max(infoTravel, 1)
                let raw = infoAtDragStart - translation.y / travel
                let resisted = raw > 1 ? 1 + MotionMath.rubberBand(raw - 1, limit: 0.12) : raw < 0 ? MotionMath.rubberBand(raw, limit: 0.06) : raw
                info = SpringValue(Double(resisted))
                applyInfo()
            } else {
                drag(translation: translation)
            }
        case .ended, .cancelled:
            if isDraggingInfo {
                isDraggingInfo = false
                let travel = max(infoTravel, 1)
                let projected = CGFloat(info.value) - MotionMath.projection(of: velocity.y, deceleration: 0.99) / travel
                setInfo(open: gesture.state == .ended ? projected > 0.5 : infoAtDragStart > 0.5, velocity: -velocity.y / travel)
            } else {
                endDrag(velocity: velocity, dismiss: gesture.state == .ended && velocity.y > -100
                    && translation.y + MotionMath.projection(of: velocity.y, deceleration: 0.99) > 110)
            }
        default: break
        }
    }

    func beginDrag(at point: CGPoint) {
        beginTransitionFromPage()
        state = .dragging
        dragAnchor = point
        transitionStartAlpha = 1
        if !chromeVisible { backdrop.backgroundColor = .black }
    }

    /// Curves fitted to a recording of Photos: the photo shrinks quickly, then resists.
    func drag(translation: CGPoint) {
        guard state == .dragging else { return }
        let down = max(translation.y, 0)
        let up = min(translation.y, 0)
        let scale = 1 - 0.32 * (1 - exp(-down / 250))
        let finger = CGPoint(x: dragAnchor.x + translation.x, y: dragAnchor.y + down + MotionMath.rubberBand(up, limit: 60))
        moveHero(scale: scale, about: dragAnchor, to: finger)
        backdrop.alpha = exp(-pow(down / 190, 1.5))
        chromePresence = 1 - MotionMath.progress(down, from: 0, to: 60)
        applyChrome()
    }

    private func moveHero(scale: CGFloat, about anchor: CGPoint, to point: CGPoint) {
        let start = transitionStart
        let size = CGSize(width: start.width * scale, height: start.height * scale)
        let center = CGPoint(x: point.x + (start.midX - anchor.x) * scale, y: point.y + (start.midY - anchor.y) * scale)
        let rect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
        heroRect = SpringRect(rect)
        hero.frame = rect
    }

    func endDrag(velocity: CGPoint, dismiss: Bool) {
        guard state == .dragging else { return }
        if dismiss {
            close(velocity: velocity)
            return
        }
        state = .returning
        transitionStart = heroRect.rect
        transitionStartAlpha = backdrop.alpha
        heroRect.target = fit(library.item(at: currentIndex))
        heroRect.setCenterVelocity(velocity)
        UIView.animate(withDuration: 0.25) {
            self.chromePresence = 1
            self.applyChrome()
        }
        driver.start()
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            gesture.scale = 1
            beginDrag(at: gesture.location(in: view))
        case .changed:
            guard state == .dragging else { return }
            if gesture.numberOfTouches == 1 {
                gesture.isEnabled = false
                gesture.isEnabled = true
                return
            }
            let scale = gesture.scale > 1 ? 1 + MotionMath.rubberBand(gesture.scale - 1, limit: 0.4) : gesture.scale
            moveHero(scale: scale, about: dragAnchor, to: gesture.location(in: view))
            let progress = MotionMath.progress(scale, from: 1, to: 0.45)
            backdrop.alpha = 1 - progress
            chromePresence = 1 - MotionMath.progress(scale, from: 1, to: 0.88)
            applyChrome()
        case .ended, .cancelled, .failed:
            let width = heroRect.rect.width / max(transitionStart.width, 1)
            endDrag(velocity: .zero, dismiss: width + gesture.velocity * 0.12 < 0.82)
        default: break
        }
    }

    // MARK: - Taps

    @objc private func handleSingleTap() {
        guard state == .open else { return }
        if info.target > 0.5 { return setInfo(open: false) }
        chromeVisible.toggle()
        UIView.animate(withDuration: 0.22) {
            self.backdrop.backgroundColor = self.chromeVisible ? .systemBackground : .black
            self.applyChrome()
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        for (_, page) in pages { page.setCardArea(cardArea, animated: true) }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard state == .open, info.target < 0.5, let page = pages[currentIndex] else { return }
        page.toggleZoom(at: gesture.location(in: page))
    }

    // MARK: - Info

    private var infoTop: CGFloat { view.bounds.height * 0.47 }

    /// How far the photo's bottom edge moves between the two states, so it tracks the finger.
    private var infoTravel: CGFloat {
        guard let page = pages[currentIndex] else { return view.bounds.height / 2 }
        return max(abs(page.fitRect.maxY - infoTop), 180)
    }

    func setInfo(open: Bool, velocity: CGFloat = 0) {
        guard state == .open else { return }
        if open, pages[currentIndex]?.isZoomed == true { pages[currentIndex]?.scrollView.setZoomScale(1, animated: true) }
        info.target = open ? 1 : 0
        info.velocity = Double(MotionMath.clamp(velocity, -12...12))
        updateInfoChrome(open: open)
        driver.start()
    }

    private func updateInfoChrome(open: Bool) {
        infoButton.configuration?.image = UIImage(systemName: open ? "info.circle.fill" : "info.circle")
        if open { showInfo(library.item(at: currentIndex)) }
        UIView.animate(withDuration: 0.25) { self.setNeedsStatusBarAppearanceUpdate() }
    }

    private func applyInfo() {
        let p = CGFloat(info.value), bounds = view.bounds
        for page in pages.values {
            page.infoTop = infoTop
            page.infoProgress = p
            page.scrollView.isScrollEnabled = p < 0.01
        }
        let y = MotionMath.lerp(bounds.height, infoTop, p)
        infoPanel.center = CGPoint(x: bounds.midX, y: y + infoPanel.bounds.height / 2)
        infoPanel.alpha = state == .open ? MotionMath.smoothstep(p, from: 0.25, to: 0.9) : 0
        infoPanel.isHidden = infoPanel.alpha == 0
        applyChrome()
    }

    private func applyChrome() {
        let base = chromeVisible ? chromePresence : 0
        let hiddenByInfo = 1 - MotionMath.progress(CGFloat(info.value), from: 0, to: 0.4)
        let isVideo = library.count > 0 && library.item(at: currentIndex).isVideo
        topBar.alpha = base * hiddenByInfo
        // a video's own bar (play, its frames) takes the filmstrip's place, as in Photos
        filmstrip.alpha = isVideo ? 0 : base * hiddenByInfo
        videoControls.alpha = isVideo ? base * hiddenByInfo : 0
        bottomBar.alpha = base
    }

    // MARK: - Pages

    private var fullPixels: Int {
        Int(max(view.bounds.width, view.bounds.height) * max(traitCollection.displayScale, 1))
    }

    /// Where an item rests on screen: photos and videos alike fill it.
    /// Where a photo rests: a screen-shaped one is a card between the bars while they show (R17).
    private func fit(_ item: MediaItem) -> CGRect {
        let bounds = view.bounds
        let screenShaped = bounds.height > 0 && abs(item.aspectRatio / (bounds.width / bounds.height) - 1) < 0.03
        return MotionMath.aspectFit(item.aspectRatio, in: screenShaped ? cardArea ?? bounds : bounds)
    }

    /// The area between the top bar and the filmstrip while the bars show; nil without them.
    private var cardArea: CGRect? {
        guard chromeVisible, topBar.frame.maxY > 0, filmstrip.frame.minY > topBar.frame.maxY + 100 else { return nil }
        let top = topBar.frame.maxY + 10, bottom = filmstrip.frame.minY - 10
        return CGRect(x: 0, y: top, width: view.bounds.width, height: bottom - top)
    }

    private func layout(_ page: PageView, at index: Int) {
        page.frame = CGRect(x: CGFloat(index) * (view.bounds.width + Self.pageGap), y: 0,
                            width: view.bounds.width, height: view.bounds.height)
    }

    private func updatePages() {
        guard library.count > 0 else { return }
        library.viewerFocusChanged(to: currentIndex)
        let wanted = max(0, currentIndex - 1)...min(library.count - 1, currentIndex + 1)
        for (index, page) in pages where !wanted.contains(index) {
            page.prepareForReuse()
            page.removeFromSuperview()
            pages[index] = nil
            pagePool.append(page)
        }
        for index in wanted where pages[index] == nil {
            let page = pagePool.popLast() ?? makePage()
            layout(page, at: index)
            page.infoTop = infoTop
            page.configure(index: index, item: library.item(at: index),
                           placeholder: index == currentIndex ? hero.image?.cgImage ?? placeholder(index) : placeholder(index),
                           library: library, maxPixels: fullPixels)
            page.setCardArea(cardArea, animated: false)
            page.infoProgress = CGFloat(info.value)
            pager.addSubview(page)
            pages[index] = page
        }
    }

    private func placeholder(_ index: Int) -> CGImage? {
        delegate?.viewer(self, thumbnailForItemAt: index) ?? store.bestImage(for: library.item(at: index).id, tier: 96)?.image
    }

    private func makePage() -> PageView {
        let page = PageView()
        page.onPlayLive = { [weak self] in self?.playLive(hint: false) }
        page.playButton.addAction(UIAction { [weak self] _ in self?.togglePlayback() }, for: .primaryActionTriggered)
        // A pinch that starts by closing the fingers belongs to dismissal, not to zoom.
        page.scrollView.pinchGestureRecognizer?.require(toFail: dismissPinch)
        page.scrollView.panGestureRecognizer.require(toFail: dismissPan)
        return page
    }

    /// Jumps to a photo without animation, as the filmstrip does.
    private func show(index: Int) {
        guard state == .open, (0..<library.count).contains(index), index != currentIndex else { return }
        isLayingOut = true
        pager.contentOffset.x = CGFloat(index) * (view.bounds.width + Self.pageGap)
        isLayingOut = false
        setCurrent(index)
        filmstrip.setPosition(CGFloat(index))
        attachVideo()
    }

    private func setCurrent(_ index: Int) {
        guard index != currentIndex else { return }
        hintedID = nil   // another photo: coming back is an arrival again (a bounce at the end is not)
        detachVideo()
        pages[currentIndex]?.scrollView.setZoomScale(1, animated: false)
        currentIndex = index
        hero.reset()
        updatePages()
        updateItemDetails()
        delegate?.viewer(self, didShowItemAt: index)
    }

    private func updateItemDetails() {
        let item = library.item(at: currentIndex)
        // per photo: a phone-only photo and a cloud photo can sit side by side
        moreButton.isHidden = delegate?.viewer(self, menuForItemAt: currentIndex) == nil
        muteButton.isHidden = !item.isVideo
        liveBadge.isHidden = !item.isLivePhoto
        view.setNeedsLayout()
        if !item.isVideo { videoControls.reset() }
        deleteButton.isHidden = delegate?.viewer(self, canDeleteItemAt: currentIndex) != true
        if let date = item.creationDate {
            let calendar = Calendar.current
            let isRecent = calendar.dateComponents([.day], from: date, to: Date()).day ?? 100 < 6
            // "Today" and "Yesterday" as Photos titles them (seen side by side, 2026-12-17), in the phone's language
            titleLabel.text = calendar.isDateInToday(date) || calendar.isDateInYesterday(date) ? Self.relativeDay.string(from: date)
                : isRecent ? date.formatted(.dateTime.weekday(.wide)) : date.formatted(.dateTime.month(.wide).day().year())
            subtitleLabel.text = date.formatted(date: .omitted, time: .shortened)
        } else {
            titleLabel.text = item.isVideo ? localized("Video") : localized("Photo")
            subtitleLabel.text = nil
        }
        layoutTitle()
        updateFavorite(item.isFavorite, animated: false)
        if info.value > 0 { showInfo(item) }
    }

    /// The photo the panel was filled for. Layout calls `updatePages`, which calls this: filling it again on every
    /// pass (placeholders, then the details) changed the panel's size, which laid the viewer out again, forever, and
    /// the app never went idle (caught 2026-12-13 by a UI walk; UIKit's layout-loop detector named the card).
    private var infoShownFor: String?

    /// The panel at once from the item; the file, camera and place as the library finds them (D6). Once per photo.
    private func showInfo(_ item: MediaItem) {
        guard infoShownFor != item.id else { return }
        infoShownFor = item.id
        infoPanel.update(with: item)
        let index = currentIndex
        Task { [weak self] in
            guard let self, let details = await library.details(at: index), library.item(at: currentIndex).id == item.id else { return }
            infoPanel.update(with: item, details: details)
        }
    }

    // MARK: - Actions

    private func updateFavorite(_ favorite: Bool, animated: Bool) {
        let image = UIImage(systemName: favorite ? "heart.fill" : "heart")
        favoriteButton.configuration?.image = image
        favoriteButton.accessibilityValue = favorite ? localized("On") : localized("Off")
        guard animated, favorite, !UIAccessibility.isReduceMotionEnabled else { return }
        favoriteButton.imageView?.addSymbolEffect(.bounce)
    }

    private func toggleFavorite() {
        let index = currentIndex, favorite = !library.item(at: index).isFavorite
        updateFavorite(favorite, animated: true)
        Task { [weak self, library] in
            do {
                try await library.setFavorite(favorite, at: index)
            } catch {
                guard let self, currentIndex == index else { return }
                updateFavorite(!favorite, animated: false)
            }
        }
    }

    private func share() {
        if delegate?.viewer(self, shareItemAt: currentIndex, from: shareButton) == true { return }
        guard let image = pages[currentIndex]?.image else { return }
        let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = shareButton
        controller.popoverPresentationController?.sourceRect = shareButton.bounds
        present(controller, animated: true)
    }
}

// MARK: - Video

extension ViewerController {
    /// The page came to rest: a video plays in it (as in Photos), a Live Photo plays its short hint, and a photo's
    /// original is asked for after a second.
    private func attachVideo() {
        settled()
        guard state == .open, library.count > 0 else { return }
        let item = library.item(at: currentIndex)
        if item.isLivePhoto, !item.isVideo {
            if hintedID != item.id { playLive(hint: true) }
            return
        }
        guard item.isVideo else { return }
        // back from a drag that did not close: the same player goes on (paused stays paused)
        if let video, video.id == currentID, let player = video.player, pages[currentIndex]?.playerView.player === player {
            if !video.atEnd, videoControls.isPlaying { player.play() }
            return
        }
        detachVideo()
        let index = currentIndex, playback = VideoPlayback(index: index, id: item.id, isLive: false)
        video = playback
        playback.task = Task { [weak self, library] in
            let playerItem = await library.playerItem(at: index)
            // the photo may have moved in the library meanwhile: follow it by id
            guard let self, let playerItem, video === playback, state == .open, currentID == playback.id,
                  let page = pages[currentIndex] else { return }
            let player = AVPlayer(playerItem: playerItem)
            player.isMuted = muted
            playback.player = player
            CATransaction.begin()
            CATransaction.setDisableActions(true)   // from a Live Photo's fill on a reused page: no animated change
            page.playerView.playerLayer.videoGravity = .resizeAspect
            CATransaction.commit()
            page.playerView.player = player
            observeReady(page, playback)
            playback.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                MainActor.assumeIsolated { self?.videoControls.setProgress(t.seconds) }
            }
            playback.endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                                          object: playerItem, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    playback.atEnd = true
                    self?.videoControls.setPlaying(false)
                }
            }
            var seconds = item.duration ?? 0
            if seconds <= 0 { seconds = (try? await playerItem.asset.load(.duration))?.seconds ?? 0 }
            guard video === playback else { return }
            videoControls.load(playerItem.asset, duration: seconds.isFinite ? seconds : 0)
            library.videoPlaybackChanged(true)
            player.play()
            videoControls.setPlaying(true)
        }
    }

    /// The player's first frame is there: it fades in over the picture (never a flash of black).
    private func observeReady(_ page: PageView, _ playback: VideoPlayback) {
        playback.ready = page.playerView.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak page] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // not one detached or ended meanwhile (Gate 3: a paused frame stayed over the photo)
                    guard let self, self.video === playback, playback.showing else { return }
                    if playback.held { page?.showLive(true) } else { page?.showPlayer(true, duration: playback.isLive ? 0.1 : 0.2) }
                }
            }
        }
    }

    private func togglePlayback() {
        guard let video, let player = video.player, !video.isLive else { return attachVideo() }
        if player.timeControlStatus == .playing {
            player.pause()
            videoControls.setPlaying(false)
        } else {
            if video.atEnd { player.seek(to: .zero); video.atEnd = false }
            player.play()
            videoControls.setPlaying(true)
        }
    }

    private func seek(to seconds: Double, ended: Bool) {
        guard let video, let player = video.player, !video.isLive else { return }
        if !ended { player.pause() }
        video.atEnd = false
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if ended, videoControls.isPlaying { player.play() }
    }

    private func toggleMute() {
        muted.toggle()
        video?.player?.isMuted = muted
        muteButton.configuration?.image = UIImage(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        muteButton.accessibilityLabel = muted ? localized("Unmute") : localized("Mute")
    }

    // MARK: Live Photos

    /// A Live Photo moves: briefly and silently on arriving (`hint`), as in Photos, or the whole clip with sound
    /// while it is held. Then it settles back on the still.
    private func playLive(hint: Bool) {
        guard state == .open, library.count > 0 else { return }
        let index = currentIndex, item = library.item(at: index)
        guard item.isLivePhoto else { return }
        if hint { hintedID = item.id }
        // Photos plays no hint with Reduce Motion on (measured) or Auto-Play Video Previews off; a hold still plays
        if hint, UIAccessibility.isReduceMotionEnabled || !UIAccessibility.isVideoAutoplayEnabled { return }
        if let video, video.isLive, video.id == item.id, let player = video.player, let page = pages[index] {
            // the clip is here already: play it again
            video.held = !hint
            startLive(video, player, page)
            return
        }
        detachVideo()
        let playback = VideoPlayback(index: index, id: item.id, isLive: true)
        playback.held = !hint
        video = playback
        playback.task = Task { [weak self, library] in
            guard let motion = await library.livePhotoMotion(at: index) else { return }
            // the still's moment for a hint only (a hold starts at once); no mark (a streamed cloud clip): the middle,
            // where the camera puts the still
            var still: CMTime?
            if !playback.held {
                let asset = motion.asset
                still = await LiveStill.time(of: asset)
                if still == nil, let duration = try? await asset.load(.duration) {
                    still = CMTimeMultiplyByRatio(duration, multiplier: 1, divisor: 2)
                }
            }
            guard let self, video === playback, state == .open, currentID == playback.id,
                  let page = pages[currentIndex] else { return }
            playback.still = still ?? .zero
            let player = AVPlayer(playerItem: motion)
            playback.player = player
            // the motion fills its photo's frame, as in Photos (a 16:9 photo's clip is 4:3). Not animated: a change of
            // gravity animates, and the clip grew from fitted to filled (the operator's "zoom out and in", 2026-12-17)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            page.playerView.playerLayer.videoGravity = .resizeAspectFill
            CATransaction.commit()
            page.playerView.clipsToBounds = true
            page.playerView.player = player
            observeReady(page, playback)
            playback.endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                                          object: motion, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.endLive(playback) }
            }
            startLive(playback, player, page)
        }
    }

    /// Held: from the clip's start, with sound, larger (`PageView.showLive`). The hint: muted, the 0.45 s before the
    /// still's own frame, ending on it, so the motion settles into the photo with no jump (Photos, measured).
    private func startLive(_ playback: VideoPlayback, _ player: AVPlayer, _ page: PageView) {
        if let t = playback.timeObserver { player.removeTimeObserver(t); playback.timeObserver = nil }
        playback.run += 1
        playback.showing = true
        let run = playback.run
        player.isMuted = !playback.held
        if playback.held {
            library.videoPlaybackChanged(true)
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
            if page.playerView.playerLayer.isReadyForDisplay { page.showLive(true) }   // else when its first frame is in
            return
        }
        let still = playback.still
        player.seek(to: CMTimeMaximum(.zero, CMTimeSubtract(still, CMTime(value: 45, timescale: 100))),
                     toleranceBefore: .zero, toleranceAfter: .zero)
        if still > .zero {
            playback.timeObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: still)], queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.endLive(playback) }
            }
        }
        player.play()
        if page.playerView.playerLayer.isReadyForDisplay { page.showPlayer(true, duration: 0.1) }
        // a clip that stalls (a slow cloud read) never holds the photo hidden
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, video === playback, playback.run == run else { return }
            endLive(playback)
        }
    }

    private func endLive(_ playback: VideoPlayback) {
        guard video === playback else { return }
        // let go before the clip came: nothing plays after the finger has lifted (Gate 3)
        guard playback.player != nil else { return detachVideo() }
        if let t = playback.timeObserver { playback.player?.removeTimeObserver(t); playback.timeObserver = nil }
        playback.run += 1
        playback.showing = false
        let page = pages[playback.index]
        if playback.held {
            playback.held = false
            let run = playback.run
            // the motion goes on while it shrinks back, then stops; the sound's session is given back after it stops
            // (Gate 3: given back while it still played)
            page?.showLive(false) { [weak self] in
                guard let self, video === playback, playback.run == run else { return }
                playback.player?.pause()
                library.videoPlaybackChanged(false)
            }
        } else {
            playback.player?.pause()
            page?.showPlayer(false, duration: 0.1)
        }
    }

    @objc private func handleLivePress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            playLive(hint: false)
        case .ended, .cancelled, .failed:
            if let video, video.isLive, video.held { endLive(video) }
        default: break
        }
    }

    /// The page came to rest: a moment later, its photo's original, once its preview is in (the old app's timing;
    /// fast swiping fetches nothing extra).
    private func settled() {
        dwell?.cancel()
        guard state == .open, library.count > 0, !library.item(at: currentIndex).isVideo else { return }
        let id = currentID
        dwell = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled, state == .open, currentID == id else { return }
            pages[currentIndex]?.loadOriginal()
        }
    }

    private func detachVideo() {
        dwell?.cancel()
        guard let playback = video else { return }
        video = nil
        playback.task?.cancel()
        playback.ready = nil
        if let t = playback.timeObserver { playback.player?.removeTimeObserver(t) }
        if let e = playback.endObserver { NotificationCenter.default.removeObserver(e) }
        guard let player = playback.player else { return }
        player.pause()
        if let page = pages[playback.index], page.playerView.player === player {
            page.playerView.player = nil
            page.showPlayer(false, duration: 0)
        }
        playback.player = nil
        library.videoPlaybackChanged(false)
    }
}

// MARK: - Paging

extension ViewerController: UIScrollViewDelegate {
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isLayingOut, state == .open, library.count > 0 else { return }
        let stride = view.bounds.width + Self.pageGap
        let position = scrollView.contentOffset.x / stride
        filmstrip.setPosition(position)
        let before = currentIndex
        setCurrent(MotionMath.clamp(Int(position.rounded()), 0...(library.count - 1)))
        // the finger has let go onto a Live Photo: its hint plays as it slides in, as in Photos
        if currentIndex != before, scrollView.isDecelerating {
            let item = library.item(at: currentIndex)
            if item.isLivePhoto, !item.isVideo, hintedID != item.id { playLive(hint: true) }
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard state == .open else { return }
        attachVideo()
    }
}

// MARK: - Gestures

extension ViewerController: UIGestureRecognizerDelegate {
    public func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === dismissPan {
            guard state == .open || state == .opening || state == .returning else { return false }
            if pages[currentIndex]?.isZoomed == true { return false }
            let velocity = dismissPan.velocity(in: view)
            guard abs(velocity.y) > abs(velocity.x) else { return false }
            return state == .open || velocity.y > 0
        }
        if gesture === livePress {
            return state == .open && library.count > 0 && library.item(at: currentIndex).isLivePhoto && info.value < 0.01
        }
        if gesture === dismissPinch {
            guard state == .open, info.value < 0.01, pages[currentIndex]?.isZoomed == false else { return false }
            return dismissPinch.scale < 1 || dismissPinch.velocity < 0
        }
        return true
    }

    public func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let touched = touch.view else { return true }
        if touched is UIControl { return false }
        return ![topBar, bottomBar, filmstrip].contains { $0.alpha > 0.1 && touched.isDescendant(of: $0) }
    }
}

/// Lets touches through to the list underneath while the photo flies home.
private final class ViewerView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        isUserInteractionEnabled ? super.hitTest(point, with: event) : nil
    }
}
#endif
