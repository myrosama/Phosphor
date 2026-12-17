import SwiftUI
import UIKit

/// Photos' Years and Months (D8, measured 2026-12-13): a card per year or month, the newest at the bottom, from the
/// grid's own list (cloud and phone-only photos). A year opens its months; a month opens All at it.
struct ScalePage: View {
    /// Years or Months: one page each, both kept alive (RootView), so a switch only fades.
    let years: Bool
    /// Worked out off the main thread whenever the library changes (Gate 3: both kept pages did it on the main thread,
    /// a date for each photo, on every rebuild).
    @State private var groups: [Group] = []
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline

    struct Group: Identifiable, Sendable {
        let id: String   // "2020" or "2020-07"
        let date: Date
        let first: Asset
        var key: Asset
    }

    /// The grid's photos in groups, oldest first; the card shows the group's newest photo (a picture, not a video).
    nonisolated static func groups(_ cells: [GridItemRef], byYear: Bool) -> [Group] {
        var out: [Group] = []
        for case .asset(let a, _) in cells {
            let c = Calendar.wall.dateComponents([.year, .month], from: a.date)
            let id = byYear ? "\(c.year ?? 0)" : String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
            if out.last?.id == id {
                if a.isImage || !out[out.count - 1].key.isImage { out[out.count - 1].key = a }
            } else {
                out.append(Group(id: id, date: a.date, first: a, key: a))
            }
        }
        return out
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Color.clear.frame(height: 56).plainRow()
                ForEach(groups) { g in
                    card(g, years: years).id(g.id).plainRow()
                }
                Color.clear.frame(height: 90).id("end").plainRow()
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .ignoresSafeArea(edges: .top)
            .task(id: timeline.version) {
                let cells = timeline.gridCells, years = years, first = groups.isEmpty
                let made = await Task.detached(priority: .utility) { Self.groups(cells, byYear: years) }.value
                guard !Task.isCancelled else { return }   // a newer library's run follows
                groups = made
                // built hidden (RootView): at the newest end already, so its first showing builds no cards mid-fade
                // (after the list has its new rows: at once, the jump found none and the first switch built them, 75 ms/s);
                // a page shown before its first groups opens at the newest end too, as Photos does
                try? await Task.sleep(for: .milliseconds(50))
                if first || app.scale != (years ? .years : .months) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .task(id: app.scale) {
                guard app.scale == (years ? .years : .months) else { return }   // only the page coming into view
                // a page built already scrolls at once: a level switch's flight lands on the card it brings to the middle
                if groups.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
                // from a year: its first month; else the newest, as Photos
                if let year = app.scrollTarget, let m = groups.first(where: { $0.id.hasPrefix(year) }) {
                    app.scrollTarget = nil
                    proxy.scrollTo(m.id, anchor: .center)
                } else {
                    proxy.scrollTo("end", anchor: .bottom)
                }
            }
        }
        .background(Color.appBackground)
    }

    private func card(_ g: Group, years: Bool) -> some View {
        Button {
            if years {
                app.switchLevel(to: .months, card: "y" + g.id)   // its newest month, where the year card was
            } else {
                app.switchLevel(to: .all, card: "m" + g.id)   // All, at the month's photo
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                if !years {
                    Text(g.date.formatted(.dateTime.month(.abbreviated).year()))
                        .font(.system(size: 22, weight: .bold))
                }
                AssetThumb(id: g.key.id, size: .preview)
                    .frame(maxWidth: .infinity)
                    .frame(height: years ? 300 : 230)
                    .clipShape(RoundedRectangle(cornerRadius: ScaleCards.radius, style: .continuous))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                        ScaleCards.shown((years ? "y" : "m") + g.id, frame: frame, photo: g.key.id, month: ScaleCards.month(of: g.key.date))
                    }
                    .onDisappear { ScaleCards.gone((years ? "y" : "m") + g.id) }
                    .overlay(alignment: .topLeading) {
                        if years {
                            Text(g.id)
                                .font(.system(size: 30, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.5), radius: 8)
                                .padding(20)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, years ? 16 : 22)
        }
        .buttonStyle(.plain)
    }
}

private extension View {
    func plainRow() -> some View {
        listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
}

/// The Years and Months cards on screen ("y2021", "m2021-02"): where each is (global coordinates) and its photo. The
/// level switch's flights start or land there (plan `docs/mobile/plans/2026-12-18-level-transitions.md`).
@MainActor enum ScaleCards {
    static let radius: CGFloat = 28
    private static var frames: [String: CGRect] = [:]
    private static var photos: [String: String] = [:]
    private static var months: [String: String] = [:]

    static func shown(_ card: String, frame: CGRect, photo: String, month: String) {
        frames[card] = frame; photos[card] = photo; months[card] = month
    }
    static func gone(_ card: String) { frames[card] = nil; photos[card] = nil; months[card] = nil }
    static func frame(_ card: String) -> CGRect? { frames[card] }
    static func photo(_ card: String) -> String? { photos[card] }
    /// The month of a card's photo ("2021-02"): a year card turns into that month's card.
    static func month(_ card: String) -> String? { months[card] }
    static func month(of date: Date) -> String {
        let c = Calendar.wall.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// The card of a page ("y" or "m") nearest the screen's middle.
    static func middle(of page: String, in screen: CGRect) -> String? {
        frames.filter { $0.key.hasPrefix(page) && $0.value.intersects(screen) }
            .min { abs($0.value.midY - screen.midY) < abs($1.value.midY - screen.midY) }?.key
    }
}

/// Photos' zoom between Years, Months and All: a card's photo flies to where the next level shows it (measured on the
/// Simulator 2026-12-18: a month card shrinks into its photo's tile in 0.40 s, the pages crossfading).
@MainActor enum LevelFlight {
    static let duration: TimeInterval = 0.4

    /// `destination` is asked a few frames running, after `wait` (a page scrolls its card into place first); none: the
    /// picture fades where it is. `crossfade`: it lands on another picture (a month's onto its year's), fading on the way.
    static func fly(_ image: UIImage, from: CGRect, radius: CGFloat, to destination: @escaping @MainActor () -> CGRect?,
                    radius toRadius: CGFloat, wait: Duration = .zero, crossfade: Bool = false) {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return }
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.isUserInteractionEnabled = false
        view.layer.cornerCurve = .continuous
        view.layer.cornerRadius = radius
        view.frame = from
        window.addSubview(view)
        Task { @MainActor in
            if wait > .zero { try? await Task.sleep(for: wait) }
            var target: CGRect?
            for _ in 0..<8 {
                if let t = destination() { target = t; break }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard let target else {
                UIView.animate(withDuration: 0.2, animations: { view.alpha = 0 }, completion: { _ in view.removeFromSuperview() })
                return
            }
            let flight = UIViewPropertyAnimator(duration: duration, curve: .easeInOut) {
                view.frame = target
                view.layer.cornerRadius = toRadius
            }
            if crossfade { flight.addAnimations({ view.alpha = 0 }, delayFactor: 0.55) }
            // landed on the same picture: it gives way to it (no pop between two copies of one photo)
            flight.addCompletion { _ in
                UIView.animate(withDuration: 0.12, animations: { view.alpha = 0 }, completion: { _ in view.removeFromSuperview() })
            }
            flight.startAnimation()
        }
    }
}

extension AppModel {
    /// A switch between Years, Months and All, with Photos' zoom between them. `card`: the card tapped ("m2021-02"),
    /// else the one in the middle of the screen.
    func switchLevel(to new: LibraryScale, card: String? = nil) {
        let old = scale
        guard new != old else { return }
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.bounds ?? .zero
        let anchor = old == .all ? nil : card ?? ScaleCards.middle(of: old == .years ? "y" : "m", in: screen)
        let id = anchor.flatMap(ScaleCards.photo)
        let image = id.flatMap { ImageCache.shared.get("\($0)-preview") ?? ImageCache.shared.get("\($0)-thumbnail") }
        let motion = !UIAccessibility.isReduceMotionEnabled
        if new == .all, let id {
            // the grid puts that photo in the middle now; the card's photo shrinks into its tile
            let tile = PhotoGridController.main?.revealNow(id)
            if tile == nil, PhotoGridController.main == nil { revealID = id }
            if motion, let anchor, let from = ScaleCards.frame(anchor), let image {
                LevelFlight.fly(image, from: from, radius: ScaleCards.radius, to: { tile ?? PhotoGridController.main?.tileFrame(of: id) },
                                radius: 0)
            }
        } else if new != .all, let anchor {
            // a month card turns into its year's card, a year card into its newest month's, in the middle of the page
            let target = new == .years ? String(anchor.dropFirst().prefix(4)) : ScaleCards.month(anchor)
            scrollTarget = target
            if motion, let target, let from = ScaleCards.frame(anchor), let image {
                let card = (new == .years ? "y" : "m") + target
                LevelFlight.fly(image, from: from, radius: ScaleCards.radius, to: { ScaleCards.frame(card) },
                                radius: ScaleCards.radius, wait: .milliseconds(50), crossfade: true)
            }
        }
        // from All: the month (or year) of the grid's middle photo comes up in the middle, as Photos
        if old == .all, let date = PhotoGridController.main?.middleDate {
            let month = ScaleCards.month(of: date)
            scrollTarget = new == .years ? String(month.prefix(4)) : month
        }
        leavingScale = old
        withAnimation(.easeInOut(duration: LevelFlight.duration)) { scale = new }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(LevelFlight.duration))
            guard scale == new else { return }
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { leavingScale = nil }   // hidden by now: back to its waiting size unseen
        }
    }
}
