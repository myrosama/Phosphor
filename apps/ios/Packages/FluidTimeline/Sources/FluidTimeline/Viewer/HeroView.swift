#if canImport(UIKit)
import UIKit

/// The picture in flight between its thumbnail and full screen.
///
/// Its frame is animated freely while the image inside always covers it at the right
/// proportions, so a square crop opens up into the whole photo as it grows.
@MainActor
final class HeroView: UIView {
    private let imageView = UIImageView()
    private var quality = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        imageView.contentMode = .scaleToFill
        addSubview(imageView)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Shows an image unless a sharper one is already showing.
    func setImage(_ image: CGImage?, aspect: CGFloat) {
        guard let image, image.width * image.height >= quality else { return }
        quality = image.width * image.height
        imageView.image = UIImage(cgImage: image)
        self.aspect = aspect
        setNeedsLayout()
    }

    func reset() {
        quality = 0
        imageView.image = nil
    }

    var image: UIImage? { imageView.image }
    private var aspect: CGFloat = 1

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.bounds.size = MotionMath.aspectFill(aspect, covering: bounds.size)
        imageView.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

/// A rectangle on four springs, so position and size can carry momentum independently.
struct SpringRect {
    private(set) var midX: SpringValue
    private(set) var midY: SpringValue
    private(set) var width: SpringValue
    private(set) var height: SpringValue

    init(_ rect: CGRect) {
        midX = SpringValue(rect.midX)
        midY = SpringValue(rect.midY)
        width = SpringValue(rect.width)
        height = SpringValue(rect.height)
    }

    var rect: CGRect {
        CGRect(x: midX.value - width.value / 2, y: midY.value - height.value / 2,
               width: max(width.value, 1), height: max(height.value, 1))
    }

    var target: CGRect {
        get { CGRect(x: midX.target - width.target / 2, y: midY.target - height.target / 2, width: width.target, height: height.target) }
        set {
            midX.target = newValue.midX
            midY.target = newValue.midY
            width.target = newValue.width
            height.target = newValue.height
        }
    }

    mutating func setCenterVelocity(_ velocity: CGPoint) {
        midX.velocity = velocity.x
        midY.velocity = velocity.y
    }

    mutating func advance(by time: TimeInterval, spring: Spring) {
        midX.advance(by: time, spring: spring)
        midY.advance(by: time, spring: spring)
        width.advance(by: time, spring: spring)
        height.advance(by: time, spring: spring)
    }

    var isSettled: Bool {
        [midX, midY, width, height].allSatisfy { $0.isSettled(within: 0.75, velocityEpsilon: 40) }
    }
}
#endif
