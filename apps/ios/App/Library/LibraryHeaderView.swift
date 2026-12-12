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
    /// Select mode's "…": the selection's actions (D3).
    let selectionMenuButton = UIButton(configuration: .glass())
    private(set) var selecting = false

    /// Height below the safe area's top: the title and the dates, and the backup line when it shows.
    var contentHeight: CGFloat { backupButton.isHidden ? 64 : 102 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.text = String(localized: "Library")
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.accessibilityTraits = .header
        subtitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        subtitleLabel.textColor = .label   // as Photos (D10)
        for b in [selectButton, menuButton, selectionMenuButton, backupButton] {
            b.configuration?.cornerStyle = .capsule
            b.configuration?.baseForegroundColor = .label
            b.preferredBehavioralStyle = .pad
        }
        selectButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        // Photos' header (D2): the view options behind a filter icon, left of Select
        menuButton.configuration?.image = UIImage(systemName: "line.3.horizontal.decrease")
        menuButton.accessibilityLabel = String(localized: "View Options")
        selectionMenuButton.configuration?.image = UIImage(systemName: "ellipsis")
        selectionMenuButton.accessibilityLabel = String(localized: "More")
        selectionMenuButton.isHidden = true
        for b in [menuButton, selectionMenuButton] {
            b.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .semibold)
            b.configuration?.contentInsets = .zero
            b.showsMenuAsPrimaryAction = true
        }
        selectButton.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .semibold)
        backupButton.configuration?.imagePadding = 7
        backupButton.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .semibold)
        backupButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        // one line, cut at the end: two lines spilled out of the pill over the subtitle (W2, W7)
        backupButton.configuration?.titleLineBreakMode = .byTruncatingTail
        selectButton.configuration?.titleLineBreakMode = .byTruncatingTail
        backupButton.isHidden = true
        [titleLabel, subtitleLabel, backupButton, selectButton, menuButton, selectionMenuButton].forEach(addSubview)
        setSelecting(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// "Select", or in select mode a ✕ (Cancel) with the selection's "…" beside it, as Photos (D3).
    func setSelecting(_ on: Bool) {
        selecting = on
        var c = selectButton.configuration
        c?.attributedTitle = on ? nil : AttributedString(String(localized: "Select"), attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 16, weight: .semibold)]))
        c?.image = on ? UIImage(systemName: "xmark") : nil
        c?.contentInsets = on ? .zero : NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        selectButton.configuration = c
        selectButton.accessibilityLabel = on ? String(localized: "Cancel") : nil
        selectionMenuButton.isHidden = !on
        superview?.setNeedsLayout()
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
        // Photos' margins (16) and order: [filter] [Select], or [filter] [… ] [✕] (measured on the Simulator, D2, D3)
        let margin: CGFloat = 16
        titleLabel.frame = CGRect(x: margin, y: top + 2, width: width - 2 * margin - 160, height: 41)
        subtitleLabel.frame = CGRect(x: margin, y: top + 43, width: width - 2 * margin, height: 19)
        let selectWidth = selecting ? 44 : max(80, selectButton.intrinsicContentSize.width)
        selectButton.frame = CGRect(x: width - margin - selectWidth, y: top + 4, width: selectWidth, height: 44)
        selectionMenuButton.frame = selectButton.frame.offsetBy(dx: -52, dy: 0)
        let left = selecting ? selectionMenuButton.frame.minX : selectButton.frame.minX
        menuButton.frame = CGRect(x: left - 8 - 44, y: top + 4, width: 44, height: 44)
        let backupSize = backupButton.intrinsicContentSize
        backupButton.frame = CGRect(x: margin, y: top + 68, width: min(backupSize.width, width - 2 * margin), height: 30)
    }

    /// Touches between the controls fall through to the grid.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}
