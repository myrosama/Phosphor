#if canImport(UIKit)
import UIKit

/// Floating controls in Liquid Glass.
@MainActor
enum Glass {
    static var effect: UIVisualEffect {
        let effect = UIGlassEffect()
        effect.isInteractive = true
        return effect
    }

    /// A capsule to put controls in.
    static func capsule() -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: effect)
        view.cornerConfiguration = .capsule()
        return view
    }

    /// A standalone round (or, with a title, pill-shaped) button.
    static func button(symbol: String? = nil, title: String? = nil, label: String) -> UIButton {
        var configuration = UIButton.Configuration.glass()
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .label
        if let symbol {
            configuration.image = UIImage(systemName: symbol)
            configuration.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .medium)
            configuration.contentInsets = .zero
        }
        configuration.title = title
        let button = UIButton(configuration: configuration)
        button.preferredBehavioralStyle = .pad
        button.accessibilityLabel = label
        return button
    }

    /// A button without a background, for use inside a capsule.
    static func plainButton(symbol: String, label: String) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: symbol)
        configuration.preferredSymbolConfigurationForImage = .init(pointSize: 18, weight: .medium)
        configuration.baseForegroundColor = .label
        configuration.contentInsets = .zero
        let button = UIButton(configuration: configuration)
        button.preferredBehavioralStyle = .pad
        button.accessibilityLabel = label
        return button
    }
}

/// The package's strings, from its own catalogue (English and Russian).
func localized(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }
#endif
