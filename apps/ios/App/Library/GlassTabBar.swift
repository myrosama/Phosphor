import SwiftUI

/// The app's tab bar (K8), as in Photos on iOS 26: Library and Collections in a glass capsule on the left, search in its
/// own glass circle on the right. Tapping search morphs the circle into the search field and the capsule into one
/// circle that leads back. (The system bar on iOS 27 keeps a search tab inside the capsule.)
struct GlassTabBar: View {
    /// Photos' place (measured against it on the Simulator, 2026-12-13, D1): the bar reaches 15 pt into the home
    /// indicator's area. Without a home indicator it keeps 4 pt clear of the screen's edge.
    static var bottomPadding: CGFloat {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        return (window?.safeAreaInsets.bottom ?? 34) > 0 ? -15 : 4
    }
    /// What the bar takes above the home indicator: the search circle and its padding.
    static var height: CGFloat { 64 + bottomPadding }
    @Environment(AppModel.self) private var app
    @Namespace private var glass
    /// Where the finger is on the tabs while pressing (the lens follows it); nil when not pressed.
    @State private var lens: CGFloat?
    @State private var stretch: CGFloat = 0
    private let tick = UISelectionFeedbackGenerator()
    @FocusState private var typing: Bool

    var body: some View {
        @Bindable var app = app
        // below the bar's gaps (10–12 pt): at 14 the folding pieces melted into one blob mid-morph; Photos keeps them apart
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 12) {
                if app.tab == .search {
                    Button { leaveSearch() } label: {
                        Image(systemName: icon(app.lastTab)).font(.system(size: 19, weight: .semibold)).frame(width: 52, height: 52)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("tabs", in: glass)
                    .accessibilityLabel(Text(title(app.lastTab)))

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Places, months, years", text: $app.searchText)
                            .focused($typing).submitLabel(.search).autocorrectionDisabled()
                        if !app.searchText.isEmpty {
                            Button { app.searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain).accessibilityLabel(Text("Clear"))
                        }
                    }
                    .padding(.horizontal, 16).frame(height: 52)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("search", in: glass)
                } else {
                    // One set of views, folded or not, their sizes animated. Swapping views for others did not morph
                    // (the tabs vanished in one frame, recorded 2026-12-13). As Photos (D8): the tabs shrink into the
                    // Library circle, Years · Months · All fades in beside it, the search circle shrinks.
                    ZStack(alignment: .leading) {   // the glass stays; only what it holds crossfades
                        if folded {
                            Button { withAnimation(.snappy) { app.tabsExpanded = true } } label: {
                                Image(systemName: icon(.library)).font(.system(size: 19, weight: .semibold)).foregroundStyle(.blue)
                                    .frame(width: 48, height: 48).contentShape(.circle)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(title(.library)))
                            .transition(Self.swap)
                        } else {
                            tabs.transition(Self.swap)
                        }
                    }
                    .frame(width: folded ? 48 : Self.tabsWidth, height: folded ? 48 : 62, alignment: .leading)
                    .clipShape(.capsule)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("tabs", in: glass)

                    Spacer(minLength: 0)

                    searchButton(folded ? 48 : 62)
                }
            }
            // Years · Months · All sits where it will be, between the circle and search, and only fades in (Photos);
            // grown from zero width in the row, its words slid in from the right
            .overlay {
                // Always there, its glass switched on when folded: new glass inserted mid-fold made the container
                // redraw and the tabs' capsule snap. Its words come once the glass is in (they doubled while it
                // switched on), and a faded glass would still show (glass ignores opacity). Recorded 2026-12-13.
                if app.tab != .search {
                    ScaleSwitcher(height: 48)
                        .opacity(folded ? 1 : 0)
                        .animation(folded ? .easeIn(duration: 0.12).delay(0.08) : .easeOut(duration: 0.1), value: folded)
                        .glassEffect(folded ? .regular.interactive() : .identity, in: .capsule)
                        .padding(.horizontal, 48 + 10)
                        .allowsHitTesting(folded)
                        .accessibilityHidden(!folded)
                }
            }
        }
        .padding(.horizontal, folded ? 28 : 20)
        .padding(.bottom, folded ? 9 : 2)   // folded, it keeps the bar's centre (Photos: 48 pt, centred where the 62 pt circle is)
        // the bar animates its own fold: the grid changes `libraryAway` from UIKit, outside any SwiftUI transaction,
        // and the tabs vanished in one frame (recorded 2026-12-13)
        .animation(.smooth(duration: 0.3), value: folded)   // Photos' fold: ~0.3 s (recorded)
    }

    private var folded: Bool {
        app.tab == .library && !app.tabsExpanded && !app.selecting && (app.scale != .all || app.libraryAway)
    }

    private func searchButton(_ side: CGFloat) -> some View {
                    Button { enterSearch() } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: side > 50 ? 21 : 19, weight: .semibold)).frame(width: side, height: side)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("search", in: glass)
                    .accessibilityLabel(Text("Search"))
    }

    private static let tabs: [Tab] = [.library, .collections]
    private static let itemWidth: CGFloat = 96
    /// Folding and unfolding, the tabs and the circle swap inside one glass: what leaves goes at once, what comes waits
    /// until it has gone. With one timing both ways, the Library icon showed twice for a moment (the operator, at the
    /// bottom, 2026-12-13).
    private static let swap = AnyTransition.asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.15).delay(0.1)),
                                                       removal: .opacity.animation(.easeOut(duration: 0.08)))
    private static var tabsWidth: CGFloat { itemWidth * CGFloat(tabs.count) + 8 }

    /// As in Photos on iOS 26: the selected tab sits on a soft platter; pressing lifts it into a clear glass lens that
    /// follows the finger (stretching a little as it moves) and lands on the tab it is let go over.
    private var tabs: some View {
        let w = Self.itemWidth
        let selected = CGFloat(Self.tabs.firstIndex(of: app.tab) ?? 0)
        let lensX = lens.map { min(max($0 - w / 2, 0), w * CGFloat(Self.tabs.count - 1)) } ?? selected * w
        return HStack(spacing: 0) { ForEach(Self.tabs, id: \.self) { item($0) } }
            .background(alignment: .leading) {
                Capsule()
                    .fill(lens == nil ? Color.primary.opacity(0.12) : .clear)
                    .glassEffect(lens == nil ? .identity : .clear.interactive(), in: .capsule)
                    .frame(width: w, height: 54)
                    .scaleEffect(x: lens == nil ? 1 : 1.12 + stretch, y: lens == nil ? 1 : 1.12 - stretch / 2)
                    .offset(x: lensX)
                    .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.72), value: lensX)
                    .animation(.bouncy(duration: 0.35), value: lens == nil)
            }
            .padding(4)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let x = v.location.x - 4
                        stretch = min(abs(v.velocity.width) / 4000, 0.18)
                        if let i = index(at: x), i != index(at: lens ?? -1) { tick.selectionChanged() }
                        lens = x
                    }
                    .onEnded { v in
                        defer { lens = nil; stretch = 0 }
                        guard let i = index(at: v.location.x - 4) else { return }
                        select(Self.tabs[i])
                    }
            )
    }

    private func index(at x: CGFloat) -> Int? {
        let i = Int((x / Self.itemWidth).rounded(.down))
        return Self.tabs.indices.contains(i) ? i : (x < 0 ? 0 : Self.tabs.count - 1)
    }

    private func select(_ t: Tab) {
        // as in Photos: the library's tab tapped again goes to the newest photos
        if app.tab == t, t == .library { NotificationCenter.default.post(name: .scrollToNewest, object: nil) }
        withAnimation(.snappy) { app.tab = t }
    }

    private func item(_ t: Tab) -> some View {
        let on = app.tab == t
        return VStack(spacing: 2) {
            Image(systemName: icon(t)).font(.system(size: 20, weight: .medium))
            Text(title(t)).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(on ? Color.accentColor : Color.primary)
        .frame(width: Self.itemWidth, height: 54)
        .scaleEffect(lens != nil && index(at: lens!) == Self.tabs.firstIndex(of: t) ? 1.08 : 1)
        .animation(.bouncy(duration: 0.3), value: lens.flatMap { index(at: $0) })
        // the drag gesture above does the work; VoiceOver and tests still see buttons
        .accessibilityElement()
        .accessibilityLabel(Text(title(t)))
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select(t) }
    }

    private func enterSearch() {
        Insights.feature("search")
        app.lastTab = app.tab
        withAnimation(.bouncy(duration: 0.4)) { app.tab = .search }
        typing = true
    }

    private func leaveSearch() {
        typing = false
        withAnimation(.bouncy(duration: 0.4)) { app.tab = app.lastTab }
    }

    private func icon(_ t: Tab) -> String { t == .collections ? "rectangle.stack.fill" : "photo.on.rectangle.angled" }
    private func title(_ t: Tab) -> String { t == .collections ? String(localized: "Sammlungen") : String(localized: "Mediathek") }
}
