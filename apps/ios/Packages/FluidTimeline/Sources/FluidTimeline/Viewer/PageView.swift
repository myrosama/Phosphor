#if canImport(UIKit)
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
    /// Shown while an original is on its way (after a short wait, so a fast one never flashes it), as in Photos.
    private let loading = UIVisualEffectView(effect: UIGlassEffect())
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var loadingDelay: Task<Void, Never>?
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
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        scrollView.addSubview(imageView)
        addSubview(playButton)
        loading.cornerConfiguration = .capsule()
        loading.contentView.addSubview(spinner)
        loading.alpha = 0
        loading.isUserInteractionEnabled = false
        spinner.startAnimating()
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
        imageView.accessibilityLabel = item.isVideo ? localized("Video") : localized("Photo")
        isVideo = item.isVideo
        playButton.isHidden = !item.isVideo
        scrollView.zoomScale = 1
        if let placeholder { show(placeholder) }
        request?.cancel()
        detailRequest?.cancel()
        detailRequest = nil
        dwellRequest?.cancel()
        dwellRequest = nil
        let id = item.id
        request = library.requestImage(at: index, kind: .full(maxPixels: maxPixels)) { [weak self] image, _ in
            guard let self, itemID == id else { return }
            show(image)
        }
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// The native player's view, over the photo (its first frame), under the play button.
    func attachVideo(_ player: UIView) {
        player.frame = bounds.insetBy(dx: 0, dy: videoInset)
        player.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        insertSubview(player, aboveSubview: scrollView)
        playButton.isHidden = true
    }

    func videoDetached() { playButton.isHidden = !isVideo }

    /// The same item at a new place in the library (items were inserted or removed before it).
    /// `id`: the item's id there (a phone photo whose upload landed is now its cloud copy).
    func move(to index: Int, id: String) { self.index = index; itemID = id }

    private func setLoading(_ on: Bool) {
        loadingDelay?.cancel()
        guard on else {
            UIView.animate(withDuration: 0.2) { self.loading.alpha = 0 }
            return
        }
        loadingDelay = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            UIView.animate(withDuration: 0.2) { self.loading.alpha = 1 }
            // an original that never comes (the network went): the indicator does not stay for ever
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            UIView.animate(withDuration: 0.2) { self.loading.alpha = 0 }
        }
    }

    func prepareForReuse() {
        setLoading(false)
        request?.cancel()
        detailRequest?.cancel()
        dwellRequest?.cancel()
        request = nil
        detailRequest = nil
        dwellRequest = nil
        index = -1
        itemID = nil
        imageView.image = nil
    }

    private func show(_ image: CGImage) {
        guard image.width * image.height >= imagePixels else { return }
        imagePixels = image.width * image.height
        imageView.image = UIImage(cgImage: image)
    }

    var image: UIImage? { imageView.image }

    // MARK: Geometry

    /// A video sits between the bars (inset this much at the top and the bottom), so the native player's controls
    /// never cover the viewer's; a photo uses the whole page.
    var videoInset: CGFloat = 0 { didSet { if videoInset != oldValue, isVideo { setNeedsLayout() } } }
    var fitRect: CGRect { MotionMath.aspectFit(aspect, in: isVideo ? bounds.insetBy(dx: 0, dy: videoInset) : bounds) }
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
            scrollView.contentSize = fit
            scrollView.maximumZoomScale = max(4, fillScale * 1.6)
        }
        centerContent()
        playButton.bounds.size = CGSize(width: 64, height: 64)
        playButton.center = CGPoint(x: bounds.midX, y: bounds.midY)
        // the photo's bottom trailing corner, kept clear of the filmstrip and the toolbar (and on screen when zoomed)
        let r = imageRect.intersection(bounds), side: CGFloat = 34
        let floor = bounds.height - safeAreaInsets.bottom - 118
        loading.frame = CGRect(x: max(r.maxX, side + 16) - side - 12, y: min(max(r.maxY, side + 16), floor) - side - 8,
                               width: side, height: side)
        spinner.center = CGPoint(x: side / 2, y: side / 2)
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
        detailRequest = library.requestImage(at: index, kind: .original(zoomed: true)) { [weak self] image, _ in
            guard let self, itemID == id else { return }
            show(image)
            setLoading(false)
        }
        setLoading(detailRequest?.isPending == true)
    }

    /// After a moment on the photo: the original, swapped in without a jump (it fills the same frame).
    func loadOriginal() {
        guard dwellRequest == nil, detailRequest == nil, let library, index >= 0 else { return }
        let id = itemID
        dwellRequest = library.requestImage(at: index, kind: .original(zoomed: false)) { [weak self] image, _ in
            guard let self, itemID == id else { return }
            show(image)
            setLoading(false)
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
#endif
