import SwiftUI

/// The app's tab bar (K8), as in Photos on iOS 26: Library and Collections in a glass capsule on the left, search in its
/// own glass circle on the right. Tapping search morphs the circle into the search field and the capsule into one
/// circle that leads back. (The system bar on iOS 27 keeps a search tab inside the capsule.)
struct GlassTabBar: View {
    /// What the bar takes above the home indicator: the search circle and its padding.
    static let height: CGFloat = 68
    @Environment(AppModel.self) private var app
    @Namespace private var glass
    @Namespace private var selection
    @FocusState private var typing: Bool

    var body: some View {
        @Bindable var app = app
        GlassEffectContainer(spacing: 14) {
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
                    HStack(spacing: 0) {
                        item(.library)
                        item(.collections)
                    }
                    .padding(4)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("tabs", in: glass)

                    Spacer(minLength: 0)

                    Button { enterSearch() } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: 21, weight: .semibold)).frame(width: 62, height: 62)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("search", in: glass)
                    .accessibilityLabel(Text("Search"))
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 2)
    }

    private func item(_ t: Tab) -> some View {
        let on = app.tab == t
        return Button {
            // as in Photos: the library's tab tapped again goes to the newest photos
            if on, t == .library { NotificationCenter.default.post(name: .scrollToNewest, object: nil) }
            withAnimation(.snappy) { app.tab = t }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon(t)).font(.system(size: 20, weight: .medium))
                Text(title(t)).font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(on ? Color.accentColor : Color.primary)
            .frame(width: 96, height: 54)
            .background { if on { Capsule().fill(.primary.opacity(0.12)).matchedGeometryEffect(id: "on", in: selection) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func enterSearch() {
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
