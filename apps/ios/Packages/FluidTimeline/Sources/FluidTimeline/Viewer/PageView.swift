#if canImport(UIKit)
import SwiftUI
import UIKit

/// One photo in the viewer, with pinch and double-tap zoom.
@MainActor
final class PageView: UIView {
    let scrollView = UIScrollView()
    let playButton = Glass.button(symbol: "play.fill", label: localized("Play"))
    private(set) var index = -1
    /// The item shown: a page keeps it when the library inserts items before it (`move(to:)`).
    private(set) var itemID: String?
    private(set) var aspect: CGFloat = 1
    private var isVideo = false
    var onZoom: (() -> Void)?

    private let imageView = UIImageView()
    private var request: (any MediaRequest)?
    private var detailRequest: (any MediaRequest)?
    private var dwellRequest: (any MediaRequest)?
    /// Shown while a picture is on its way for more than 2 s (the old app's ring).
    private let loading = LoadingMark()
    private var loadingDelay: Task<Void, Never>?
    /// The preview is in: the original may follow (`loadOriginal` waits for it, as the old app did).
    private var previewArrived = false
    private var wantsOriginal = false
    private var imagePixels = 0
    private weak var library: (any MediaLibrary)?

    /// 0 shows the photo full screen; 1 moves it to the top half, above the info panel.
    var infoProgress: CGFloat = 0 {
        didSet { if infoProgress != oldValue { applyInfoTransform() } }
    }
    /// Height of the area the photo occupies while info is showing.
    var infoTop: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        scrollView.delegate = self
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        scrollView.clipsToBounds = false
        addSubview(scrollView)
        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = true
        imageView.layer.cornerCurve = .continuous
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        scrollView.addSubview(imageView)
        playerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.addSubview(playerView)
        addSubview(playButton)
        addSubview(loading)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func configure(index: Int, item: MediaItem, placeholder: CGImage?, library: any MediaLibrary, maxPixels: Int) {
        self.index = index
        itemID = item.id
        self.library = library
        aspect = item.aspectRatio
        imagePixels = 0
        imageView.image = nil
        imageView.accessibilityLabel = item.isVideo ? localized("Video") : item.isLivePhoto ? localized("Live Photo") : localized("Photo")
        imageView.accessibilityCustomActions = item.isLivePhoto && !item.isVideo
            ? [UIAccessibilityCustomAction(name: localized("Play Live Photo")) { [weak self] _ in self?.onPlayLive?(); return true }]
            : nil
        isVideo = item.isVideo
        playButton.isHidden = !item.isVideo
        scrollView.zoomScale = 1
        if let placeholder { show(placeholder) }
        defer { imageView.layer.cornerRadius = cardCornerRadius }
        request?.cancel()
        detailRequest?.cancel()
        detailRequest = nil
        dwellRequest?.cancel()
        dwellRequest = nil
        previewArrived = false
        wantsOriginal = false
        let id = item.id
        request = library.requestImage(at: index, kind: .full(maxPixels: maxPixels)) { [weak self] image, final in
            guard let self, itemID == id else { return }
            show(image)
            guard final, !previewArrived else { return }
            previewArrived = true
            if dwellRequest == nil, detailRequest == nil { setLoading(false) }
            if wantsOriginal { loadOriginal() }
        }
        setLoading(request?.isPending == true)
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// The video, or a Live Photo's motion: inside the picture, so it fills the same frame and zooms with it.
    let playerView = PlayerView()
    private var liveAnimation: UIViewPropertyAnimator?
    private var liveGrowing = false
    /// VoiceOver's "Play Live Photo" (a hold is out of reach for it).
    var onPlayLive: (() -> Void)?

    /// A held Live Photo as Photos plays it (measured on the Simulator, 2026-12-17): the motion grows to ~107.5 % about
    /// the screen's centre in ~0.3 s, inside the photo's frame (the picture clips it), fading in over the first 0.1 s;
    /// let go, it shrinks back the same way, fading out over the last 0.1 s.
    /// `done`: once shrunk back (not when a new press cut it short).
    func showLive(_ held: Bool, done: (() -> Void)? = nil) {
        // let go while it grows: Photos lets the growth finish, then shrinks (measured, a 0.6 s press)
        if !held, liveGrowing, let growth = liveAnimation, growth.isRunning {
            liveGrowing = false
            growth.addCompletion { [weak self] position in if position == .end { self?.showLive(false, done: done) } }
            return
        }
        liveAnimation?.stopAnimation(true)   // a new press goes on from where it is (no completion runs)
        liveGrowing = held
        var target = CGAffineTransform.identity
        if held {
            let centre = imageView.convert(CGPoint(x: bounds.midX, y: bounds.midY), from: self)
            let d = CGPoint(x: centre.x - playerView.center.x, y: centre.y - playerView.center.y)
            target = CGAffineTransform(translationX: d.x, y: d.y).scaledBy(x: 1.075, y: 1.075).translatedBy(x: -d.x, y: -d.y)
            UIView.animate(withDuration: 0.1, delay: 0, options: .beginFromCurrentState) { self.playerView.alpha = 1 }
        }
        let animation = UIViewPropertyAnimator(duration: 0.32, curve: .easeInOut) { self.playerView.transform = target }
        if !held { animation.addAnimations({ self.playerView.alpha = 0 }, delayFactor: 0.7) }
        animation.addCompletion { [weak self] position in
            if held { self?.liveGrowing = false } else if position == .end { done?() }
        }
        animation.startAnimation()
        liveAnimation = animation
    }

    /// Shows the player's first frame over the picture once it is ready (no flash of black).
    func showPlayer(_ visible: Bool, duration: TimeInterval = 0.2) {
        liveAnimation?.stopAnimation(true)
        liveAnimation = nil
        liveGrowing = false
        playerView.transform = .identity
        UIView.animate(withDuration: duration) { self.playerView.alpha = visible ? 1 : 0 }
        playButton.isHidden = !isVideo || visible || playerView.player != nil
    }

    /// The same item at a new place in the library (items were inserted or removed before it).
    /// `id`: the item's id there (a phone photo whose upload landed is now its cloud copy).
    func move(to index: Int, id: String) { self.index = index; itemID = id }

    /// The ring shows when a load passes 2 s, fills when it ends (the old app's `withRing`).
    private func setLoading(_ on: Bool) {
        loadingDelay?.cancel()
        guard on else { return loading.finish() }
        loadingDelay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            loading.start()
            // a picture that never comes (the network went): the ring does not stay for ever
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            loading.hide()
        }
    }

    func prepareForReuse() {
        loadingDelay?.cancel()
        loading.hide()
        request?.cancel()
        detailRequest?.cancel()
        dwellRequest?.cancel()
        request = nil
        detailRequest = nil
        dwellRequest = nil
        index = -1
        itemID = nil
        imageView.image = nil
        playerView.player = nil
        liveAnimation?.stopAnimation(true)
        liveAnimation = nil
        liveGrowing = false
        playerView.transform = .identity
        playerView.alpha = 0
    }

    /// `fade`: the original replacing the preview, swapped in quietly as the old app did (0.2 s).
    private func show(_ image: CGImage, fade: Bool = false) {
        guard image.width * image.height >= imagePixels else { return }
        imagePixels = image.width * image.height
        let picture = UIImage(cgImage: image)
        guard fade, imageView.image != nil else { return imageView.image = picture }
        UIView.transition(with: imageView, duration: 0.2, options: [.transitionCrossDissolve, .curveEaseOut]) {
            self.imageView.image = picture
        }
    }

    var image: UIImage? { imageView.image }

    // MARK: Geometry

    var fitRect: CGRect { MotionMath.aspectFit(aspect, in: cardArea.flatMap { isScreenShaped ? $0 : nil } ?? bounds) }

    /// R17, as Photos: while the bars show, a photo or video the shape of the screen (a screenshot, a screen
    /// recording) is a card with rounded corners between them; without the bars it fills the screen edge to edge.
    /// The area between the bars, or nil.
    private(set) var cardArea: CGRect?
    /// Within 3 % of the screen's own shape.
    var isScreenShaped: Bool {
        guard bounds.height > 0, aspect > 0 else { return false }
        return abs(aspect / (bounds.width / bounds.height) - 1) < 0.03
    }

    func setCardArea(_ area: CGRect?, animated: Bool) {
        guard area != cardArea else { return }
        cardArea = area
        guard isScreenShaped, !isZoomed else { return }
        let apply = {
            self.setNeedsLayout()
            self.layoutIfNeeded()
            self.imageView.layer.cornerRadius = self.cardCornerRadius
        }
        if animated { UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0, animations: apply) }
        else { apply() }
    }

    /// The screen's own corner, scaled with the card; none at full screen (the display's corners do it there).
    private var cardCornerRadius: CGFloat {
        guard isScreenShaped, cardArea != nil, bounds.width > 0 else { return 0 }
        return 55 * fitRect.width / bounds.width
    }
    var isZoomed: Bool { scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 }

    /// Where the photo is right now, in this view's coordinates.
    var imageRect: CGRect { imageView.convert(imageView.bounds, to: self) }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Frames are undefined under a transform, so set bounds and centre instead.
        let sizeChanged = scrollView.bounds.size != bounds.size
        scrollView.bounds.size = bounds.size
        scrollView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        let fit = fitRect.size
        if sizeChanged || imageView.bounds.size != fit {
            scrollView.minimumZoomScale = 1
            scrollView.maximumZoomScale = 1
            scrollView.zoomScale = 1
            imageView.frame = CGRect(origin: .zero, size: fit)
            playerView.transform = .identity   // a frame under a transform is undefined
            playerView.frame = imageView.bounds
            scrollView.contentSize = fit
            scrollView.maximumZoomScale = max(4, fillScale * 1.6)
        }
        centerContent()
        playButton.bounds.size = CGSize(width: 64, height: 64)
        playButton.center = CGPoint(x: bounds.midX, y: bounds.midY)
        // the photo's bottom trailing corner, kept clear of the filmstrip and the toolbar (and on screen when zoomed)
        let r = imageRect.intersection(bounds), side: CGFloat = 24
        let floor = bounds.height - safeAreaInsets.bottom - 118
        loading.frame = CGRect(x: max(r.maxX, side + 20) - side - 10, y: min(max(r.maxY, side + 20), floor) - side - 10,
                               width: side, height: side)
        applyInfoTransform()
    }

    private var fillScale: CGFloat {
        let fit = fitRect
        guard fit.width > 0, fit.height > 0 else { return 1 }
        return max(bounds.width / fit.width, bounds.height / fit.height)
    }

    private func centerContent() {
        let x = max(0, (scrollView.bounds.width - scrollView.contentSize.width) / 2)
        let y = max(0, (scrollView.bounds.height - scrollView.contentSize.height) / 2)
        let insets = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if scrollView.contentInset != insets { scrollView.contentInset = insets }
        if scrollView.zoomScale <= 1.001, !scrollView.isZooming { scrollView.contentOffset = CGPoint(x: -x, y: -y) }
    }

    /// Where the photo sits while info is fully open.
    var infoRect: CGRect {
        let fit = fitRect
        guard fit.height > 0, infoTop > 0 else { return fit }
        let scale = max(1, infoTop / fit.height)
        let size = CGSize(width: fit.width * scale, height: fit.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: infoTop - size.height, width: size.width, height: size.height)
    }

    private func applyInfoTransform() {
        let fit = fitRect, target = MotionMath.lerp(fit, infoRect, infoProgress)
        guard fit.width > 0 else { return }
        let scale = target.width / fit.width
        scrollView.transform = infoProgress == 0 ? .identity
            : CGAffineTransform(translationX: target.midX - fit.midX, y: target.midY - fit.midY).scaledBy(x: scale, y: scale)
        playButton.alpha = 1 - infoProgress
    }

    // MARK: Zoom

    func toggleZoom(at point: CGPoint) {
        if isZoomed {
            scrollView.setZoomScale(1, animated: true)
            return
        }
        let scale = min(max(fillScale, 2.2), scrollView.maximumZoomScale)
        let center = convert(point, to: imageView)
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        scrollView.zoom(to: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }

    private func loadDetailIfNeeded() {
        guard detailRequest == nil, scrollView.zoomScale > 1.3, let library, index >= 0 else { return }
        let id = itemID
        detailRequest = library.requestImage(at: index, kind: .original(zoomed: true)) { [weak self] image, final in
            guard let self, itemID == id else { return }
            show(image, fade: final)
            if final { setLoading(false) }   // a phone photo's quick first picture comes before the sharp one
        }
        setLoading(detailRequest?.isPending == true)
    }

    /// After a moment on the photo: the original, swapped in without a jump (it fills the same frame). It waits for the
    /// preview, so the two never compete for the connection.
    func loadOriginal() {
        guard previewArrived else { wantsOriginal = true; return }
        guard dwellRequest == nil, detailRequest == nil, let library, index >= 0 else { return }
        let id = itemID
        dwellRequest = library.requestImage(at: index, kind: .original(zoomed: false)) { [weak self] image, final in
            guard let self, itemID == id else { return }
            show(image, fade: final)
            if final { setLoading(false) }   // a phone photo's quick first picture comes before the sharp one
        }
        setLoading(dwellRequest?.isPending == true)
    }
}

extension PageView: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        playButton.alpha = isZoomed ? 0 : 1 - infoProgress
        loadDetailIfNeeded()
        onZoom?()
    }
}
/// The old app's loading mark, its own SwiftUI code (the operator wanted it back as it was, 2026-12-08): a ring whose
/// pie creeps towards 90 % while waiting (the real share is unknown) and fills when the picture arrives.
struct LoadingRing: View {
    var done = false
    @State private var shown = Date()
    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 1.0 / 30)) { t in   // the package has a TimelineView of its own
            let p = done ? 1 : 0.9 * (1 - exp(-t.date.timeIntervalSince(shown) / 2.5))
            ZStack {
                Circle().stroke(.white, lineWidth: 2)
                Wedge(fraction: p).fill(.white).padding(4)
            }
        }
        .frame(width: 24, height: 24)
        .shadow(color: .black.opacity(0.4), radius: 2)
        .onAppear { shown = Date() }
        .accessibilityLabel(localized("Loading"))
    }
    private struct Wedge: Shape {
        var fraction: Double
        func path(in r: CGRect) -> Path {
            var p = Path()
            let c = CGPoint(x: r.midX, y: r.midY)
            p.move(to: c)
            p.addArc(center: c, radius: r.width / 2, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * fraction), clockwise: false)
            p.closeSubpath()
            return p
        }
    }
}

/// Holds the old ring in the page: a fresh one each time it shows (its creep starts then), filled when done.
@MainActor
final class LoadingMark: UIView {
    private var host: UIHostingController<LoadingRing>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        alpha = 0
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func start() {
        host?.view.removeFromSuperview()
        let ring = UIHostingController(rootView: LoadingRing())
        ring.view.backgroundColor = .clear
        ring.view.frame = bounds
        ring.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(ring.view)
        host = ring
        UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseIn) { self.alpha = 1 }
    }

    /// The picture arrived: the pie fills, and the mark goes 0.3 s later. Not shown: nothing to do.
    func finish() {
        guard alpha > 0, let host else { return }
        host.rootView = LoadingRing(done: true)
        UIView.animate(withDuration: 0.2, delay: 0.3, options: .curveEaseOut) { self.alpha = 0 }
    }

    func hide() {
        alpha = 0
        host?.view.removeFromSuperview()
        host = nil
    }
}
#endif
