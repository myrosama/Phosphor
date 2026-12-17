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
        /// The month of the card's photo ("2021-02"): a year card turns into that month's card. Its newest month with
        /// a picture: the card shows a picture, not a video.
        var keyMonth = ""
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
        for i in out.indices { out[i].keyMonth = ScaleCards.month(of: out[i].key.date) }   // once a library, here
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
                ScaleCards.set(years ? "y" : "m", made.map { ($0.id, $0.key.id, $0.keyMonth) })
                // built hidden (RootView): at the newest end already, so its first showing builds no cards mid-fade
                // (after the list has its new rows: at once, the jump found none and the first switch built them, 75 ms/s);
                // a page shown before its first groups opens at the newest end too, as Photos does
                try? await Task.sleep(for: .milliseconds(50))
                if first || app.scale != (years ? .years : .months) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .task(id: app.scale) {
                guard app.scale == (years ? .years : .months) else { return }   // only the page coming into view
                // not in the switch's own update: a List may drop a scroll asked for then (the operator's "bug while
                // scrolling", 2026-12-18: Months stayed where it was), and its rows' work stays off the switch's first
                // frame; soon enough for the flight, which looks for the card from 50 ms on
                try? await Task.sleep(for: .milliseconds(groups.isEmpty ? 50 : 20))
                guard !Task.isCancelled else { return }
                // the card a switch asked for, where it asked (`switchLevel`); else the newest, as Photos
                #if DEBUG
                PerfLog.mark("level page \(years ? "years" : "months"): target \(app.scrollTarget ?? "-"), found \(app.scrollTarget.flatMap { t in groups.first { $0.id.hasPrefix(t) }?.id } ?? "-") of \(groups.count)")
                #endif
                if let target = app.scrollTarget, let m = groups.first(where: { $0.id.hasPrefix(target) }) {
                    proxy.scrollTo(m.id, anchor: .center)
                } else {
                    proxy.scrollTo("end", anchor: .bottom)
                }
                app.scrollTarget = nil   // also when none matched: never used by a later switch
                #if DEBUG
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.bounds ?? .zero
                PerfLog.mark("level page \(years ? "years" : "months") now: middle \(ScaleCards.middle(of: years ? "y" : "m", in: screen) ?? "-")")
                #endif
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
                        ScaleCards.shown((years ? "y" : "m") + g.id, frame: frame)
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
    /// Every card's photo and its month, set with each library's groups (Gate 3: kept from the frames, a new cover
    /// that didn't move its card was never seen).
    private static var photos: [String: String] = [:]
    private static var months: [String: String] = [:]

    static func set(_ page: String, _ cards: [(id: String, photo: String, month: String)]) {
        photos = photos.filter { !$0.key.hasPrefix(page) }
        months = months.filter { !$0.key.hasPrefix(page) }
        for c in cards { photos[page + c.id] = c.photo; months[page + c.id] = c.month }
    }
    static func shown(_ card: String, frame: CGRect) { frames[card] = frame }
    static func gone(_ card: String) { frames[card] = nil }
    static func frame(_ card: String) -> CGRect? { frames[card] }
    static func photo(_ card: String) -> String? { photos[card] }
    /// The month of a card's photo ("2021-02"): a year card turns into that month's card.
    static func month(_ card: String) -> String? { months[card] }
    /// From a photo's own date (`Asset.date`, read in UTC as the cards are: `Calendar.wall`), never a date already moved
    /// into the phone's zone (Gate 3: east of UTC that named the month before).
    nonisolated static func month(of date: Date) -> String {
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
    /// The one in the air (a newer switch lands it at once) and what ends it (the tile it hid shows again).
    private static weak var current: UIImageView?
    private static var finish: (() -> Void)?

    private static func end(_ view: UIImageView) {
        if current === view { finish?(); finish = nil }
        view.removeFromSuperview()
    }

    /// `destination` is asked a few frames running, after `wait` (a page scrolls its card into place first); none: the
    /// picture fades where it is. `crossfade`: it lands on another picture (a month's onto its year's), fading on the way.
    static func fly(_ image: UIImage, from: CGRect, radius: CGFloat, to destination: @escaping @MainActor () -> CGRect?,
                    radius toRadius: CGFloat, duration: TimeInterval, wait: Duration = .zero, crossfade: Bool = false,
                    done: (() -> Void)? = nil) {
        if let current { end(current) }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { done?(); return }
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.isUserInteractionEnabled = false
        view.layer.cornerCurve = .continuous
        view.layer.cornerRadius = radius
        view.frame = from
        window.addSubview(view)
        current = view
        finish = done
        Task { @MainActor in
            if wait > .zero { try? await Task.sleep(for: wait) }
            var target: CGRect?
            for _ in 0..<8 where current === view {
                if let t = destination() { target = t; break }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard current === view else { return }   // a newer switch ended it
            guard let target else {
                if current === view { finish?(); finish = nil }
                UIView.animate(withDuration: 0.2, animations: { view.alpha = 0 }, completion: { _ in end(view) })
                return
            }
            let flight = UIViewPropertyAnimator(duration: duration, curve: .easeInOut) {
                view.frame = target
                view.layer.cornerRadius = toRadius
            }
            if crossfade { flight.addAnimations({ view.alpha = 0 }, delayFactor: 0.55) }
            // landed on the same picture: the tile shows again under it, and it gives way (no pop between two copies)
            flight.addCompletion { _ in
                if current === view { finish?(); finish = nil }
                UIView.animate(withDuration: 0.12, animations: { view.alpha = 0 }, completion: { _ in end(view) })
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
        levelSwitch += 1
        let mine = levelSwitch
        // Photos: a year card into its month 0.28 s, a month card into its year 0.33–0.35 s, to and from All 0.40 s
        let duration: TimeInterval = old == .years && new == .months ? 0.3 : old == .months && new == .years ? 0.35 : 0.4
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.bounds ?? .zero
        let anchor = old == .all ? nil : card ?? ScaleCards.middle(of: old == .years ? "y" : "m", in: screen)
        let id = anchor.flatMap(ScaleCards.photo)
        #if DEBUG
        PerfLog.mark("level switch \(old.rawValue) → \(new.rawValue): anchor \(anchor ?? "-") frame \(anchor.flatMap(ScaleCards.frame).map { "\(Int($0.minY))…\(Int($0.maxY))" } ?? "-") month \(anchor.flatMap(ScaleCards.month) ?? "-")")
        #endif
        let image = id.flatMap { ImageCache.shared.get("\($0)-preview") ?? ImageCache.shared.get("\($0)-thumbnail") }
        let motion = !UIAccessibility.isReduceMotionEnabled
        if new == .all, let id {
            // the grid puts that photo in the middle now; the card's photo shrinks into its tile, hidden till it lands
            // (Gate 3: the photo showed twice, the tile under the flying copy)
            let grid = PhotoGridController.main
            let tile = grid?.revealNow(id)
            if tile == nil { revealID = id }   // through the grid's own reveal (also when it isn't made yet)
            if motion, let anchor, let from = ScaleCards.frame(anchor), let image {
                grid?.hideTile(id)
                LevelFlight.fly(image, from: from, radius: ScaleCards.radius, to: { tile ?? grid?.tileFrame(of: id) }, radius: 0,
                                duration: duration, done: { grid?.hideTile(nil) })
            }
        } else if new != .all, let anchor {
            // a month card turns into its year's card, a year card into its newest month's, in the middle of the page.
            // Photos puts it where the card was; a List scrolls only to its top, middle or end (a point between them
            // was ignored: the page stayed where it was, the operator's "bug while scrolling", 2026-12-18)
            let target = new == .years ? String(anchor.dropFirst().prefix(4)) : ScaleCards.month(anchor)
            scrollTarget = target
            if motion, let target, let from = ScaleCards.frame(anchor), let image {
                let card = (new == .years ? "y" : "m") + target
                LevelFlight.fly(image, from: from, radius: ScaleCards.radius, to: { ScaleCards.frame(card) },
                                radius: ScaleCards.radius, duration: duration, wait: .milliseconds(50), crossfade: true)
            }
        }
        // from All: the month (or year) of the grid's middle photo comes up in the middle, as Photos
        if old == .all, let date = PhotoGridController.main?.middleDate {
            let month = ScaleCards.month(of: date)
            scrollTarget = new == .years ? String(month.prefix(4)) : month
        }
        leavingScale = old
        withAnimation(.easeInOut(duration: duration)) { scale = new }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration))
            guard levelSwitch == mine else { return }   // a newer switch owns the pages now (Gate 3)
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { leavingScale = nil }   // hidden by now: back to its waiting size unseen
        }
    }
}
