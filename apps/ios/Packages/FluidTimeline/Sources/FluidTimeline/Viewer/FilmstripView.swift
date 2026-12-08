#if canImport(UIKit)
import UIKit

/// The row of tiny thumbnails under the photo.
///
/// The current photo is wide and set apart; its neighbours are slivers. Both are functions of
/// a fractional position, so paging the photo morphs the strip continuously, and dragging the
/// strip scrubs through the library.
@MainActor
final class FilmstripView: UIView, UIScrollViewDelegate {
    /// Called while the user scrubs.
    var onScrub: ((Int) -> Void)?
    var aspectOfItem: ((Int) -> CGFloat)?
    var loadThumbnail: ((Int, @escaping @MainActor (CGImage) -> Void) -> any MediaRequest)?
    var cachedThumbnail: ((Int) -> CGImage?)?
    private let tick = UISelectionFeedbackGenerator()

    static let height: CGFloat = 31
    private static let sliver: CGFloat = 20
    private static let gap: CGFloat = 3
    private static let margin: CGFloat = 9
    private static var stride: CGFloat { sliver + gap }

    private let stage = UIView()
    private let scrollView = UIScrollView()
    private let fadeMask = CAGradientLayer()
    private var cells: [Int: Cell] = [:]
    private var pool: [Cell] = []
    private lazy var driver = DisplayLinkDriver { [weak self] in self?.tick($0) }
    /// 1 when the current item is spread out, 0 while scrubbing.
    private var expansion = SpringValue(1)
    private var isSyncing = false
    private(set) var isScrubbing = false

    private final class Cell {
        let layer = CALayer()
        var request: (any MediaRequest)?
    }

    var count = 0 {
        didSet { setNeedsLayout() }
    }

    /// The photo in the middle, possibly between two.
    private(set) var position: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        stage.isUserInteractionEnabled = false
        addSubview(stage)
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.decelerationRate = .fast
        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        addSubview(scrollView)
        fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        fadeMask.colors = [UIColor.clear, .black, .black, .clear].map(\.cgColor)
        fadeMask.locations = [0, 0.07, 0.93, 1]
        layer.mask = fadeMask
        isAccessibilityElement = true
        accessibilityLabel = "Photo scrubber"
        accessibilityTraits = .adjustable
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func accessibilityIncrement() { onScrub?(min(Int(position.rounded()) + 1, count - 1)) }
    override func accessibilityDecrement() { onScrub?(max(Int(position.rounded()) - 1, 0)) }

    func setPosition(_ newValue: CGFloat) {
        guard !isScrubbing else { return }
        position = MotionMath.clamp(newValue, 0...CGFloat(max(count - 1, 0)))
        isSyncing = true
        scrollView.contentOffset.x = position * Self.stride
        isSyncing = false
        render()
    }

    func reload() {
        for cell in cells.values {
            cell.request?.cancel()
            cell.layer.removeFromSuperlayer()
        }
        cells.removeAll()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stage.frame = bounds
        scrollView.frame = bounds
        fadeMask.frame = bounds
        isSyncing = true
        scrollView.contentSize = CGSize(width: CGFloat(max(count - 1, 0)) * Self.stride + bounds.width, height: bounds.height)
        scrollView.contentOffset.x = position * Self.stride
        isSyncing = false
        render()
    }

    // MARK: Layout

    private func emphasis(_ index: Int) -> CGFloat {
        max(0, 1 - abs(CGFloat(index) - position)) * CGFloat(expansion.value)
    }

    private func metrics(_ index: Int) -> (width: CGFloat, margin: CGFloat) {
        let e = emphasis(index)
        guard e > 0 else { return (Self.sliver, 0) }
        let full = Self.height * MotionMath.clamp(aspectOfItem?(index) ?? 1, 0.75...1.8)
        return (MotionMath.lerp(Self.sliver, full, e), Self.margin * e)
    }

    private func render() {
        guard count > 0, bounds.width > 0 else { return }
        let base = min(Int(position), count - 1), fraction = position - CGFloat(base)
        let first = metrics(base)
        // Lay out from the leading edge of `base`, then shift so `position` is centred.
        var centre = first.margin + first.width / 2
        if base + 1 < count {
            let second = metrics(base + 1)
            let secondCentre = first.margin * 2 + first.width + Self.gap + second.margin + second.width / 2
            centre = MotionMath.lerp(centre, secondCentre, fraction)
        }
        let origin = bounds.midX - centre

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var live: Set<Int> = []
        func place(_ index: Int, at x: CGFloat, width: CGFloat) {
            live.insert(index)
            cell(index).layer.frame = CGRect(x: x, y: (bounds.height - Self.height) / 2, width: width, height: Self.height)
        }
        var x = origin
        var index = base
        while index < count, x < bounds.width {
            let m = metrics(index)
            place(index, at: x + m.margin, width: m.width)
            x += m.margin * 2 + m.width + Self.gap
            index += 1
        }
        x = origin
        index = base - 1
        while index >= 0, x > 0 {
            let m = metrics(index)
            x -= Self.gap + m.margin * 2 + m.width
            place(index, at: x + m.margin, width: m.width)
            index -= 1
        }
        for (index, cell) in cells where !live.contains(index) {
            cell.request?.cancel()
            cell.request = nil
            cell.layer.contents = nil
            cell.layer.removeFromSuperlayer()
            cells[index] = nil
            pool.append(cell)
        }
        CATransaction.commit()
    }

    private func cell(_ index: Int) -> Cell {
        if let cell = cells[index] { return cell }
        let cell = pool.popLast() ?? {
            let cell = Cell()
            cell.layer.contentsGravity = .resizeAspectFill
            cell.layer.masksToBounds = true
            cell.layer.cornerRadius = 4
            cell.layer.cornerCurve = .continuous
            cell.layer.backgroundColor = UIColor(white: 0.5, alpha: 0.2).cgColor
            return cell
        }()
        cells[index] = cell
        stage.layer.addSublayer(cell.layer)
        if let image = cachedThumbnail?(index) {
            cell.layer.contents = image
        } else {
            cell.request = loadThumbnail?(index) { [weak cell] image in
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cell?.layer.contents = image
                CATransaction.commit()
            }
        }
        return cell
    }

    // MARK: Scrubbing

    private func tick(_ elapsed: TimeInterval) {
        expansion.advance(by: elapsed, spring: Spring(response: 0.32, dampingRatio: 0.9))
        if expansion.isSettled(within: 0.002) {
            expansion = SpringValue(expansion.target)
            driver.stop()
        }
        render()
    }

    private func setExpanded(_ expanded: Bool) {
        expansion.target = expanded ? 1 : 0
        driver.start()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isScrubbing = true
        tick.prepare()
        setExpanded(false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isSyncing, isScrubbing else { return }
        let previous = Int(position.rounded())
        position = MotionMath.clamp(scrollView.contentOffset.x / Self.stride, 0...CGFloat(max(count - 1, 0)))
        render()
        let current = Int(position.rounded())
        guard current != previous else { return }
        tick.selectionChanged()   // a tick per photo, as the old app's strip (W13)
        onScrub?(current)
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        targetContentOffset.pointee.x = (targetContentOffset.pointee.x / Self.stride).rounded() * Self.stride
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishScrubbing() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScrubbing() }

    private func finishScrubbing() {
        isScrubbing = false
        setPosition(position.rounded())
        setExpanded(true)
    }
}
#endif
