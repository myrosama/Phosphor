// From FluidMechanics' demo (MIT, see Packages/FluidTimeline/LICENSE).
import UIKit

/// Darkens and softens photos as they pass under the header, fading out towards the bottom, so white text reads on
/// any photo (K8: the operator found the light version "foggy").
final class EdgeBlurView: UIView {
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let blurMask = GradientView()
    private let tint = GradientView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        blurMask.colors = [.black, .black.withAlphaComponent(0.6), .clear]
        blurMask.locations = [0, 0.45, 1]
        blur.mask = blurMask
        tint.colors = [.black.withAlphaComponent(0.5), .black.withAlphaComponent(0.28), .clear]
        tint.locations = [0, 0.55, 1]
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
