import UIKit

/// The library's header in UIKit (K8): the title, the dates on screen, the backup status (D49), and Select and the
/// menu as system glass buttons. UIKit, so it can shape iOS 26's scroll edge effect: the grid's tiles blur softly
/// behind it, as in Photos (`UIScrollEdgeElementContainerInteraction`), with no tint of our own.
final class LibraryHeaderView: UIView {
    let titleLabel = UILabel()
    let subtitleLabel = UILabel()
    let backupButton = UIButton(configuration: .glass())
    let selectButton = UIButton(configuration: .glass())
    let menuButton = UIButton(configuration: .glass())

    /// Height below the safe area's top: the title and the dates, and the backup line when it shows.
    var contentHeight: CGFloat { backupButton.isHidden ? 64 : 102 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.text = String(localized: "Library")
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.accessibilityTraits = .header
        subtitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        subtitleLabel.textColor = .secondaryLabel
        for b in [selectButton, menuButton, backupButton] {
            b.configuration?.cornerStyle = .capsule
            b.configuration?.baseForegroundColor = .label
            b.preferredBehavioralStyle = .pad
        }
        selectButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        menuButton.configuration?.image = UIImage(systemName: "ellipsis")
        menuButton.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .semibold)
        menuButton.configuration?.contentInsets = .zero
        menuButton.accessibilityLabel = String(localized: "View Options")
        menuButton.showsMenuAsPrimaryAction = true
        backupButton.configuration?.imagePadding = 7
        backupButton.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .semibold)
        backupButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        // one line, cut at the end: two lines spilled out of the pill over the subtitle (W2, W7)
        backupButton.configuration?.titleLineBreakMode = .byTruncatingTail
        selectButton.configuration?.titleLineBreakMode = .byTruncatingTail
        backupButton.isHidden = true
        [titleLabel, subtitleLabel, backupButton, selectButton, menuButton].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setSelectTitle(_ title: String) {
        var c = selectButton.configuration
        c?.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 16, weight: .semibold)]))
        selectButton.configuration = c
        superview?.setNeedsLayout()   // "Cancel" is wider than "Select"
    }

    /// nil hides the line.
    func setBackup(_ text: String?, symbol: String) {
        backupButton.isHidden = text == nil
        guard let text else { return }
        var c = backupButton.configuration
        c?.image = UIImage(systemName: symbol)
        c?.attributedTitle = AttributedString(text, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 13, weight: .semibold)]))
        backupButton.configuration = c
        superview?.setNeedsLayout()   // the pill's width follows its text
    }

    /// `top`: the safe area's top (the status bar).
    func layout(top: CGFloat, width: CGFloat) {
        frame = CGRect(x: 0, y: 0, width: width, height: top + contentHeight)
        titleLabel.frame = CGRect(x: 20, y: top + 2, width: width - 190, height: 41)
        subtitleLabel.frame = CGRect(x: 20, y: top + 43, width: width - 40, height: 19)
        let menu = CGRect(x: width - 20 - 44, y: top + 4, width: 44, height: 44)
        menuButton.frame = menu
        let selectWidth = max(80, selectButton.intrinsicContentSize.width)
        selectButton.frame = CGRect(x: menu.minX - 10 - selectWidth, y: menu.minY, width: selectWidth, height: 44)
        let backupSize = backupButton.intrinsicContentSize
        backupButton.frame = CGRect(x: 20, y: top + 68, width: min(backupSize.width, width - 40), height: 30)
    }

    /// Touches between the controls fall through to the grid.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}
