#if canImport(UIKit)
import UIKit

/// Details about the current photo, shown by swiping up.
@MainActor
final class InfoPanelView: UIView {
    private let dateLabel = UILabel()
    private let fileLabel = UILabel()
    private let kindLabel = UILabel()
    private let sizeLabel = UILabel()
    private let stack = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        dateLabel.font = .preferredFont(forTextStyle: .headline)
        fileLabel.font = .preferredFont(forTextStyle: .subheadline)
        fileLabel.textColor = .secondaryLabel
        kindLabel.font = .preferredFont(forTextStyle: .headline)
        sizeLabel.font = .preferredFont(forTextStyle: .subheadline)
        sizeLabel.textColor = .secondaryLabel
        for label in [dateLabel, fileLabel, kindLabel, sizeLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
        }

        stack.axis = .vertical
        stack.spacing = 12
        stack.addArrangedSubview(card([dateLabel, fileLabel]))
        stack.addArrangedSubview(card([kindLabel, sizeLabel]))
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func card(_ labels: [UILabel]) -> UIView {
        let content = UIStackView(arrangedSubviews: labels)
        content.axis = .vertical
        content.spacing = 4
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = .init(top: 14, leading: 16, bottom: 14, trailing: 16)
        content.backgroundColor = .secondarySystemBackground
        content.layer.cornerRadius = 20
        content.layer.cornerCurve = .continuous
        return content
    }

    func update(with item: MediaItem) {
        dateLabel.text = item.creationDate.map {
            "\($0.formatted(.dateTime.weekday(.wide))) • \($0.formatted(date: .abbreviated, time: .shortened))"
        } ?? localized("No date")
        fileLabel.text = item.filename
        fileLabel.isHidden = item.filename == nil
        kindLabel.text = item.isVideo ? localized("Video") : localized("Photo")
        let megapixels = item.pixelSize.width * item.pixelSize.height / 1_000_000
        sizeLabel.text = String(format: "%.0f MP • %.0f × %.0f", megapixels, item.pixelSize.width, item.pixelSize.height)
    }
}
#endif
