import SwiftUI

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
                try? await Task.sleep(for: .milliseconds(50))
                // from a year: its first month; else the newest, as Photos
                if let year = app.scrollTarget, let m = groups.first(where: { $0.id.hasPrefix(year) }) {
                    app.scrollTarget = nil
                    proxy.scrollTo(m.id, anchor: .top)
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
                app.scrollTarget = g.id
                withAnimation(.snappy) { app.scale = .months }
            } else {
                app.reveal(g.first.id)   // All, at the month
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
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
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
