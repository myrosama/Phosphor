// From FluidMechanics' demo (MIT, see Packages/FluidTimeline/LICENSE).
import UIKit

/// Softens content as it passes under the header: a blur that fades out towards the bottom.
final class EdgeBlurView: UIView {
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
    private let blurMask = GradientView()
    private let tint = GradientView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        blurMask.colors = [.black, .black.withAlphaComponent(0.85), .clear]
        blurMask.locations = [0, 0.5, 1]
        blur.mask = blurMask
        tint.colors = [.systemBackground.withAlphaComponent(0.6), .systemBackground.withAlphaComponent(0)]
        tint.locations = [0, 1]
        addSubview(blur)
        addSubview(tint)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        blur.frame = bounds
        blurMask.frame = blur.bounds
        tint.frame = bounds
    }

    private final class GradientView: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var locations: [NSNumber] = [] { didSet { (layer as? CAGradientLayer)?.locations = locations } }
        var colors: [UIColor] = [] { didSet { apply() } }

        override init(frame: CGRect) {
            super.init(frame: frame)
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: GradientView, _) in view.apply() }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        private func apply() {
            (layer as? CAGradientLayer)?.colors = colors.map { $0.resolvedColor(with: traitCollection).cgColor }
        }
    }
}
