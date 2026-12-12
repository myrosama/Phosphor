import SwiftUI

/// Search (K8): places, months, years and kinds from the phone's index, no network; results in the same grid as the
/// library. Its tab has the search role, so the system puts Library and Collections on the left, as in Photos.
struct SearchScreen: View {
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app
    @State private var found: CoreMediaLibrary?
    @State private var count = 0
    @State private var places: [(name: String, count: Int)] = []

    var body: some View {
        NavigationStack {
            Group {
                if query.isEmpty { suggestions }
                else if count == 0 { ContentUnavailableView.search(text: query) }
                else if let found {
                    GeometryReader { g in FluidGrid(library: { found }, insets: g.safeAreaInsets).ignoresSafeArea() }
                }
            }
            .navigationTitle("Search")
            .toolbarTitleDisplayMode(.inlineLarge)   // the title on the buttons' line, as Photos (D7)
        }
        .onAppear { if found == nil { found = CoreMediaLibrary(timeline: timeline, assets: []) } }
        // again when the library changes: a photo hidden or deleted meanwhile leaves the results
        .task(id: "\(timeline.version)|\(app.searchText)") {
            try? await Task.sleep(for: .milliseconds(200))   // typing: search once it pauses
            guard !Task.isCancelled else { return }
            let all = timeline.gridCells, q = query
            let hits = await Task.detached(priority: .userInitiated) { PhotoSearch.matches(q, in: all) }.value
            guard !Task.isCancelled else { return }
            found?.show(hits); count = hits.count
        }
        .task(id: timeline.version) {
            let all = timeline.gridCells
            places = await Task.detached(priority: .utility) { PhotoSearch.places(in: all) }.value
        }
    }

    private var query: String { app.searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var suggestions: some View {
        List {
            if !places.isEmpty {
                Section("Places") {
                    ForEach(places.prefix(12), id: \.name) { p in
                        Button { app.searchText = p.name } label: {
                            LabeledContent { Text(p.count.formatted()) } label: { Label(p.name, systemImage: "mappin.and.ellipse") }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            Section("Kinds") {
                Button { app.searchText = String(localized: "Videos") } label: { Label("Videos", systemImage: "video") }
                Button { app.searchText = String(localized: "Favorites") } label: { Label("Favorites", systemImage: "heart") }
            }
            .foregroundStyle(.primary)
        }
    }
}

/// The search itself, apart from the screen so it can be tested.
enum PhotoSearch {
    /// Every word must match the photo's place, its month or year, or its kind. Oldest first, as the grid.
    static func matches(_ query: String, in cells: [GridItemRef]) -> [Asset] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        var months: [Int: String] = [:]   // year * 100 + month → its names, made once per month
        return cells.compactMap { c -> Asset? in
            guard case .asset(let a, _) = c else { return nil }
            let d = Calendar.wall.dateComponents([.year, .month], from: a.date)
            let key = (d.year ?? 0) * 100 + (d.month ?? 0)
            let when = months[key] ?? {
                let s = monthNames(a.date) + " \(d.year ?? 0)"
                months[key] = s
                return s
            }()
            let kind = a.isVideo ? "video videos видео" : "photo photos фото"
            let fav = a.isFavorite ? " favorite favorites favourite favourites избранное" : ""
            let text = [a.city, a.country, when, kind + fav].compactMap { $0?.lowercased() }.joined(separator: " ")
            return words.allSatisfy(text.contains) ? a : nil
        }
    }

    /// Places by how many photos they hold, most first.
    static func places(in cells: [GridItemRef]) -> [(name: String, count: Int)] {
        var n: [String: Int] = [:]
        for c in cells { if case .asset(let a, _) = c, let city = a.city, !city.isEmpty { n[city, default: 0] += 1 } }
        return n.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }

    /// The month's name in the phone's language, English and Russian (both Russian forms: "декабрь", "декабря").
    private static func monthNames(_ date: Date) -> String {
        formatters.map { $0.string(from: date).lowercased() }.joined(separator: " ")
    }

    private static let formatters: [DateFormatter] = {
        var out: [DateFormatter] = []
        for (locale, format) in [(Locale.current, "LLLL"), (Locale(identifier: "en"), "LLLL"),
                                 (Locale(identifier: "ru"), "LLLL"), (Locale(identifier: "ru"), "MMMM")] {
            let f = DateFormatter()
            f.locale = locale; f.dateFormat = format
            f.timeZone = TimeZone(identifier: "UTC")   // wall-clock dates (`Asset.date`)
            out.append(f)
        }
        return out
    }()
}
