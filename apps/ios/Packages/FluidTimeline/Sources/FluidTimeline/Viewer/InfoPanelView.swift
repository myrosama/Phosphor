#if canImport(UIKit)
import MapKit
import UIKit

/// Details about the current photo, shown by swiping up: Photos' cards (D6, measured on the Simulator 2026-12-13).
/// The date and file; the camera, format, lens, size and exposure; the place on a map.
@MainActor
final class InfoPanelView: UIView {
    /// "0 KB", never "Zero KB".
    private static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter(); f.countStyle = .file; f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let dateLabel = UILabel()
    private let fileLabel = UILabel()
    private let cameraLabel = UILabel()
    private let formatBadge = UILabel()
    private let lensLabel = UILabel()
    private let sizeLabel = UILabel()
    private let exposure = UIStackView()
    /// Made the first time a photo has a place: a map view is costly, and the viewer is built on every open.
    private lazy var map: MKMapView = {
        let map = MKMapView()
        map.isScrollEnabled = false
        map.isZoomEnabled = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.layer.cornerRadius = 12
        map.layer.cornerCurve = .continuous
        map.heightAnchor.constraint(equalToConstant: 150).isActive = true
        // one element, as Photos' map card: a live map lists every street and place to accessibility, and reading
        // them kept a UI test's snapshot on the main thread for 30 s (2026-12-13); for VoiceOver it is noise here
        map.isAccessibilityElement = true
        map.accessibilityTraits = .image
        map.accessibilityLabel = localized("Map")
        return map
    }()
    private let placeLabel = UILabel()
    private var mapCard: UIStackView!
    /// The place's name from Apple's geocoder when the library has none (D51: the operator's choice, 2026-12-13).
    private var geocode: MKReverseGeocodingRequest?

    override init(frame: CGRect) {
        super.init(frame: frame)
        dateLabel.font = .preferredFont(forTextStyle: .subheadline)
        for label in [fileLabel, lensLabel, sizeLabel, placeLabel] {
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .secondaryLabel
        }
        cameraLabel.font = .preferredFont(forTextStyle: .subheadline)
        for label in [dateLabel, fileLabel, cameraLabel, lensLabel, sizeLabel, placeLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
        }
        formatBadge.font = .systemFont(ofSize: 11, weight: .semibold)
        formatBadge.textColor = .secondaryLabel
        formatBadge.backgroundColor = .tertiarySystemFill
        formatBadge.layer.cornerRadius = 6
        formatBadge.layer.masksToBounds = true
        formatBadge.textAlignment = .center
        formatBadge.setContentHuggingPriority(.required, for: .horizontal)
        formatBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        let cameraRow = UIStackView(arrangedSubviews: [cameraLabel, formatBadge])
        cameraRow.alignment = .center
        cameraRow.spacing = 8
        exposure.distribution = .fillEqually

        stack.axis = .vertical
        stack.spacing = 12
        stack.insetsLayoutMarginsFromSafeArea = false
        scroll.contentInsetAdjustmentBehavior = .never   // the viewer places the panel; the safe area is not its business
        stack.addArrangedSubview(card([dateLabel, fileLabel]))
        stack.addArrangedSubview(card([cameraRow, line(), lensLabel, sizeLabel, line(), exposure]))
        mapCard = card([placeLabel])
        mapCard.isHidden = true
        stack.addArrangedSubview(mapCard)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInset.bottom = 96   // the last card scrolls clear of the viewer's bottom bar
        scroll.addSubview(stack)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func card(_ views: [UIView]) -> UIStackView {
        let content = UIStackView(arrangedSubviews: views)
        content.axis = .vertical
        content.spacing = 6
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = .init(top: 12, leading: 16, bottom: 12, trailing: 16)
        // margins without the safe area: a card reaching into the home indicator's area grew by its inset, which
        // moved it further in, a pixel a pass, forever (UIKit's layout-loop detector, 2026-12-13)
        content.insetsLayoutMarginsFromSafeArea = false
        content.backgroundColor = .secondarySystemBackground
        content.layer.cornerRadius = 20
        content.layer.cornerCurve = .continuous
        return content
    }

    private func line() -> UIView {
        let v = UIView()
        v.backgroundColor = .separator
        v.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)).isActive = true
        return v
    }

    /// What the item itself knows, at once; `details` when the library has found them.
    func update(with item: MediaItem, details: MediaDetails? = nil) {
        // Photos: "Saturday • 5 Dec 2026 • 12:02"
        dateLabel.text = item.creationDate.map {
            "\($0.formatted(.dateTime.weekday(.wide))) • \($0.formatted(.dateTime.day().month(.abbreviated).year())) • \($0.formatted(date: .omitted, time: .shortened))"
        } ?? localized("No date")
        fileLabel.text = details?.fileName ?? item.filename
        fileLabel.isHidden = fileLabel.text == nil

        cameraLabel.text = details?.camera ?? localized("No camera information")
        formatBadge.text = details?.format.map { " \($0) " }
        formatBadge.isHidden = details?.format == nil
        lensLabel.text = details?.lens ?? localized("No lens information")
        // the real pixels come with the details (the item may only carry the proportions): nothing rather than wrong
        var size: [String] = []
        if let px = details?.pixelSize, px.width > 0, px.height > 0 {
            size = [String(format: "%.0f MP", px.width * px.height / 1_000_000), String(format: "%.0f × %.0f", px.width, px.height)]
        }
        if let bytes = details?.fileSize { size.append(Self.bytes(bytes)) }
        sizeLabel.text = size.joined(separator: " • ")
        sizeLabel.isHidden = size.isEmpty

        func value(_ v: Double?, _ text: (Double) -> String) -> String { v.map(text) ?? "—" }
        let cells = [
            value(details?.iso) { "ISO \(Int($0))" },
            value(details?.focalLength) { "\(Int($0.rounded())) mm" },
            value(details?.exposureBias) { String(format: "%g ev", $0) },
            value(details?.aperture) { String(format: "ƒ%.1f", $0) },
            details?.shutter.map { "\($0) s" } ?? "—",
        ]
        exposure.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for text in cells {
            let label = UILabel()
            label.text = text
            // a fixed size: at ~74 pt a cell, "1/4000 s" fits at 12 pt
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            label.numberOfLines = 1
            exposure.addArrangedSubview(label)
        }

        geocode?.cancel()
        geocode = nil
        // only a real place: a file's coordinates can be anything, and MapKit traps on an invalid region
        if let lat = details?.latitude, let lon = details?.longitude, lat.isFinite, lon.isFinite,
           CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: lat, longitude: lon)) {
            let point = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            if map.superview == nil { mapCard.insertArrangedSubview(map, at: 0) }
            map.removeAnnotations(map.annotations)
            let pin = MKPointAnnotation()
            pin.coordinate = point
            map.addAnnotation(pin)
            map.setRegion(MKCoordinateRegion(center: point, latitudinalMeters: 3000, longitudinalMeters: 3000), animated: false)
            placeLabel.text = details?.place
            placeLabel.isHidden = details?.place == nil
            mapCard.isHidden = false
            if details?.place == nil, let request = MKReverseGeocodingRequest(location: CLLocation(latitude: lat, longitude: lon)) {
                geocode = request
                Task { [weak self] in
                    let name = try? await request.mapItems.first?.addressRepresentations?.cityWithContext
                    guard let self, geocode === request, let name else { return }
                    placeLabel.text = name
                    placeLabel.isHidden = false
                    map.accessibilityValue = name
                }
            }
        } else {
            mapCard.isHidden = true
        }
    }
}
#endif
