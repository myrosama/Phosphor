#if canImport(UIKit)
import UIKit

/// "Sep 2026" pills along the leading edge of the overview. The current month sticks to the
/// top and is pushed away by the next one.
@MainActor
final class MonthLabelsView: UIView {
    private var labels: [Int: PillLabel] = [:]
    private var pool: [PillLabel] = []
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMM")
        return formatter
    }()
    private let yearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("y")
        return formatter
    }()

    var sections: [MonthSection] = [] {
        didSet {
            for key in labels.keys { remove(key) }
            years = sections.enumerated().filter { i, s in
                i == 0 || Calendar.current.component(.year, from: sections[i - 1].date) != Calendar.current.component(.year, from: s.date)
            }.map(\.element)
            setNeedsLayout()
        }
    }
    /// The first month of each year: the year level's labels.
    private var years: [MonthSection] = []
    private var showingYears = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// `years`: label by year (Photos' densest level), else by month.
    func update(placement: ZoomEngine.Placement?, years: Bool, opacity: CGFloat, top: CGFloat) {
        guard let placement, opacity > 0.01, !sections.isEmpty else {
            isHidden = true
            return
        }
        isHidden = false
        alpha = opacity
        if years != showingYears {
            for key in labels.keys { remove(key) }
            showingYears = years
        }
        let sections = years ? self.years : self.sections

        // Months that begin in a row the overview hides have nothing to point at.
        let layout = placement.layout
        let end = sections.partitionPoint { layout.row(of: $0.firstIndex) < layout.rows.upperBound }
        func y(_ section: MonthSection) -> CGFloat {
            placement.origin.y + CGFloat(layout.row(of: section.firstIndex)) * placement.pitch + 3
        }
        // The last month that starts at or above the sticky line is the current one.
        let low = min(sections.partitionPoint { y($0) <= top }, end)
        var live: Set<Int> = []
        let height = PillLabel.height + 4
        var index = max(0, low - 1)
        while index < end {
            let position = y(sections[index])
            if position > bounds.height { break }
            var final = max(position, top)
            let next = index + 1 < end ? y(sections[index + 1]) : .infinity
            if position < top { final = min(top, next - height) }
            // Months shorter than a label would pile up; the later one wins.
            if next - max(position, top) >= height * 0.9 || index == low - 1 || next == .infinity {
                live.insert(index)
                let label = label(for: index)
                label.frame.origin = CGPoint(x: 14, y: final)
                label.alpha = position < top ? MotionMath.progress(next - top, from: 0, to: height) : 1
            }
            index += 1
        }
        for key in labels.keys where !live.contains(key) { remove(key) }
    }

    private func label(for index: Int) -> PillLabel {
        if let label = labels[index] { return label }
        let label = pool.popLast() ?? PillLabel()
        let date = (showingYears ? years : sections)[index].date
        if showingYears { label.set(month: yearFormatter.string(from: date), year: "") }
        else { label.set(month: formatter.string(from: date), year: yearFormatter.string(from: date)) }
        labels[index] = label
        addSubview(label)
        return label
    }

    private func remove(_ key: Int) {
        guard let label = labels.removeValue(forKey: key) else { return }
        label.removeFromSuperview()
        pool.append(label)
    }
}

private extension Array {
    /// Number of leading elements that satisfy a predicate true for a prefix of the array.
    func partitionPoint(_ isInPrefix: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if isInPrefix(self[mid]) { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

private final class PillLabel: UIView {
    static let height: CGFloat = 28
    private let label = UILabel()

    init() {
        super.init(frame: .zero)
        backgroundColor = UIColor(white: 0.04, alpha: 0.88)
        layer.cornerRadius = 7
        layer.cornerCurve = .continuous
        label.frame.origin = CGPoint(x: 8, y: 0)
        addSubview(label)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func set(month: String, year: String) {
        let font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        let text = NSMutableAttributedString(string: month, attributes: [.font: font, .foregroundColor: UIColor.white])
        if !year.isEmpty {
            text.append(NSAttributedString(string: " \(year)", attributes: [.font: font, .foregroundColor: UIColor(white: 1, alpha: 0.5)]))
        }
        label.attributedText = text
        label.sizeToFit()
        label.frame = CGRect(x: 8, y: 0, width: label.bounds.width, height: Self.height)
        bounds.size = CGSize(width: label.bounds.width + 16, height: Self.height)
    }
}
#endif
