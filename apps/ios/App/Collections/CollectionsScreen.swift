import Photos
import SwiftUI

/// Where a collection card leads.
enum CollectionPlace: Hashable {
    case category(Category)
    case album(AlbumRef)
    /// One of the iPhone's own albums (D48: shown whatever its photos' backup state).
    case phoneAlbum(id: String, title: String)
    case allAlbums
}

/// Collections (K8), as in Photos on iOS 26: pinned cards, the cloud's albums, the iPhone's albums, media types.
/// Every collection opens in the library's own grid (`CollectionGridScreen`). The data comes from the same loaders as
/// before (`CollectionsModel`, `CategoryLoader`).
struct CollectionsScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var model = CollectionsModel()
    @State private var phoneAlbums: [PhoneAlbum] = []
    @State private var covers: [Category: (id: String?, count: Int)] = [:]
    @State private var newAlbum = false
    @State private var confirmSignOut = false
    @State private var showBackup = false

    private static let pinned: [Category] = [.favorites, .videos, .recentlySaved, .hidden]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    pinnedSection
                    albumsSection
                    if !phoneAlbums.isEmpty { phoneSection }
                    mediaTypesSection
                }
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
            .navigationTitle("Sammlungen")
            .toolbarTitleDisplayMode(.inlineLarge)   // the title on the buttons' line, as Photos (D7)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { newAlbum = true } label: { Image(systemName: "plus") }.accessibilityLabel(Text("New Album"))
                }
                ToolbarItem(placement: .topBarTrailing) { profileMenu }
            }
            .navigationDestination(for: CollectionPlace.self) { place in
                if place == .allAlbums { AllAlbumsScreen(albums: model.albums) } else { CollectionGridScreen(place: place) }
            }
        }
        .task {
            if !model.loaded { await model.load() }
            await timeline.loadAll()   // every month's hidden photos known before the phone's albums are read
            phoneAlbums = await PhoneAlbum.all(without: PhoneAlbum.hiddenInCloud(timeline))
        }
        .task(id: timeline.version) {
            let all = timeline.allLoaded
            covers = await Task.detached(priority: .utility) { Self.covers(all) }.value
        }
        .sheet(isPresented: $newAlbum) { NewAlbumSheet() }
        .sheet(isPresented: $showBackup) { BackupView() }
        .onReceive(NotificationCenter.default.publisher(for: .albumsChanged)) { _ in Task { await model.reloadAlbums() } }
    }

    // MARK: Sections

    private var pinnedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: String(localized: "Angepinnt"))
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(Self.pinned, id: \.self) { c in
                        NavigationLink(value: CollectionPlace.category(c)) {
                            PinnedCard(cover: c == .hidden ? nil : covers[c]?.id, title: c.title, icon: c.icon,
                                    count: c == .hidden ? nil : covers[c]?.count, locked: c == .hidden)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
    }

    private var albumsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: String(localized: "Alben"), destination: model.albums.count > 4 ? .allAlbums : nil)
            if model.albums.isEmpty {
                Button { newAlbum = true } label: {
                    Label("New Album", systemImage: "plus.rectangle.on.rectangle").font(.body.weight(.semibold))
                        .padding(.horizontal, 18).frame(height: 48)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .padding(.horizontal, 20)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(model.albums) { a in
                            NavigationLink(value: CollectionPlace.album(AlbumRef(id: a.id, name: a.albumName))) {
                                AlbumCard(cover: a.albumThumbnailAssetId, title: a.albumName, count: a.assetCount)
                            }
                            .buttonStyle(.plain)
                            .albumContextMenu(a)   // share, add photos, rename, folders, delete (asked), pin
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 20)
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
            }
        }
    }

    private var phoneSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: String(localized: "On This iPhone"))
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(phoneAlbums) { a in
                        NavigationLink(value: CollectionPlace.phoneAlbum(id: a.id, title: a.title)) {
                            AlbumCard(cover: a.cover.map { LocalPending.prefix + $0 }, title: a.title, count: a.count)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
    }

    private var mediaTypesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: String(localized: "Medienarten"))
            VStack(spacing: 0) {
                ForEach(Category.mediaTypes, id: \.self) { c in
                    NavigationLink(value: CollectionPlace.category(c)) {
                        HStack(spacing: 14) {
                            Image(systemName: c.icon).font(.system(size: 19)).foregroundStyle(.tint).frame(width: 28)
                            Text(c.title)
                            Spacer()
                            if let n = covers[c]?.count { Text(n.formatted()).foregroundStyle(.secondary) }
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 18).frame(height: 52)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    if c != Category.mediaTypes.last { Divider().padding(.leading, 60) }
                }
            }
            .background(.background.secondary, in: .rect(cornerRadius: 22))
            .padding(.horizontal, 20)
        }
    }

    private var profileMenu: some View {
        Menu {
            Section(model.userName) {
                Button("Backup", systemImage: "arrow.triangle.2.circlepath.icloud") { showBackup = true }
                Button(String(localized: "Einstellungen", table: "Theme"), systemImage: "gearshape") { app.showSettings = true }
                Button("Abmelden", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmSignOut = true }
            }
            Section {
                Text("\(timeline.totalCount.formatted()) Objekte auf deinem Server")
                Text(verbatim: "Phosphor Photos \(AppInfo.version)")
            }
        } label: {
            Text(String(model.userName.prefix(1)).uppercased()).font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing), in: .circle)
                .foregroundStyle(.white)
        }
        .accessibilityLabel(Text("Account"))
        .confirmationDialog("Abmelden", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Abmelden", role: .destructive) { app.signOut(timeline) }
            Button("Abbrechen", role: .cancel) {}
        }
    }

    /// The newest photo of each pinned category and media type, and how many there are.
    nonisolated private static func covers(_ all: [Asset]) -> [Category: (id: String?, count: Int)] {
        let since = Date().addingTimeInterval(-30 * 86400)
        let sets: [Category: [Asset]] = [
            .favorites: all.filter(\.isFavorite), .videos: all.filter(\.isVideo), .livePhotos: all.filter(\.isLivePhoto),
            .recentlySaved: all.filter { ($0.addedAt ?? $0.date) >= since },
        ]
        return sets.mapValues { ($0.last?.id, $0.count) }
    }
}

// MARK: - Pieces

private struct SectionTitle: View {
    let text: String
    var destination: CollectionPlace?
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.title2.bold())
            Spacer()
            if let destination {
                NavigationLink(value: destination) { Text("See All").font(.body.weight(.medium)) }
            }
        }
        .padding(.horizontal, 20)
    }
}

/// A pinned collection: its newest photo filling a tall card, the name over a soft shade.
private struct PinnedCard: View {
    let cover: String?
    let title: String
    let icon: String
    let count: Int?
    var locked = false

    var body: some View {
        // the photo fills the card in an overlay, so its size never moves the title
        Color.clear
            .frame(width: 176, height: 220)
            .overlay {
                if let cover {
                    AssetThumb(id: cover).scaledToFill()
                } else {
                    LinearGradient(colors: [.gray.opacity(0.35), .gray.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                        .overlay {
                            Image(systemName: locked ? "lock.fill" : icon).font(.system(size: 34, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                }
            }
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom) }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if let count { Text(count.formatted()).font(.subheadline.weight(.medium)).opacity(0.85) }
                }
                .foregroundStyle(.white)
                .padding(14)
            }
        .clipShape(.rect(cornerRadius: 26, style: .continuous))
        .contentShape(.rect(cornerRadius: 26))
    }
}

/// An album: a square cover, the name and the count below it.
struct AlbumCard: View {
    let cover: String?
    let title: String
    let count: Int
    var side: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .frame(width: side, height: side)
                .overlay {
                    if let cover { AssetThumb(id: cover).scaledToFill() }
                    else { Rectangle().fill(.gray.opacity(0.25)).overlay { Image(systemName: "photo.on.rectangle").foregroundStyle(.secondary) } }
                }
            .clipShape(.rect(cornerRadius: 18, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(count.formatted()).font(.footnote).foregroundStyle(.secondary)
            }
            .frame(width: side, alignment: .leading)
        }
        .contentShape(.rect)
    }
}

/// Every cloud album, two to a row.
private struct AllAlbumsScreen: View {
    let albums: [AlbumDTO]
    var body: some View {
        GeometryReader { g in
            let side = (g.size.width - 20 * 2 - 16) / 2
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 20) {
                    ForEach(albums) { a in
                        NavigationLink(value: CollectionPlace.album(AlbumRef(id: a.id, name: a.albumName))) {
                            AlbumCard(cover: a.albumThumbnailAssetId, title: a.albumName, count: a.assetCount, side: side)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
            }
        }
        .navigationTitle("Alben")
    }
}

/// A collection in the library's grid, under its title.
struct CollectionGridScreen: View {
    let place: CollectionPlace
    @Environment(TimelineStore.self) private var timeline
    @State private var library: CoreMediaLibrary?
    @State private var loaded: [Asset] = []
    @State private var empty = false

    var body: some View {
        Group {
            if case .category(.hidden) = place { LockGate(title: title) { grid } } else { grid }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        // hidden or deleted meanwhile (here, in the viewer, a long press or the selection bar): out of this grid too
        .task(id: timeline.version) { library?.show(visible(loaded)) }
    }

    /// What may still show: the Hidden grid keeps what is still hidden; elsewhere a cloud photo must still be in the
    /// library (every month is loaded before a collection is read) and not hidden. Phone photos stay (their own rule).
    private func visible(_ assets: [Asset]) -> [Asset] {
        let hidden = timeline.hiddenIDs, removed = timeline.removedIDs
        if case .category(.hidden) = place { return assets.filter { hidden.contains($0.id) && !removed.contains($0.id) } }
        return assets.filter { $0.id.hasPrefix(LocalPending.prefix) || (timeline.gridIndex[$0.id] != nil && !hidden.contains($0.id)) }
    }

    @ViewBuilder private var grid: some View {
        if empty {
            ContentUnavailableView(title, systemImage: "photo.on.rectangle", description: Text("Dieses Album ist leer."))
        } else if let library {
            // full screen like the library, told where the navigation bar and the tab bar are
            GeometryReader { g in
                FluidGrid(albumID: albumID, library: { library }, insets: g.safeAreaInsets).ignoresSafeArea()
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                .task { await load() }
        }
    }

    private var albumID: String? { if case .album(let a) = place { a.id } else { nil } }

    private var title: String {
        switch place {
        case .category(let c): c.title
        case .album(let a): a.name
        case .phoneAlbum(_, let t): t
        case .allAlbums: String(localized: "Alben")
        }
    }

    private func load() async {
        await timeline.loadAll()   // `visible` reads the whole library
        let assets: [Asset] = switch place {
        case .category(let c): await CategoryLoader.load(c, timeline: timeline)
        case .album(let a): (try? await ImmichClient.shared.albumAssets(a.id)) ?? []
        case .phoneAlbum(let id, _): await PhoneAlbum.assets(id, without: PhoneAlbum.hiddenInCloud(timeline))
        case .allAlbums: []
        }
        // oldest first, the newest at the bottom, as the library
        loaded = assets.sorted { $0.date < $1.date }
        let shown = place == .category(.hidden) ? loaded : visible(loaded)
        empty = shown.isEmpty
        library = CoreMediaLibrary(timeline: timeline, assets: shown)
    }
}

/// One of the iPhone's own albums (PhotoKit), read once per visit; nothing leaves the phone from here.
struct PhoneAlbum: Identifiable, Sendable {
    let id: String
    let title: String
    let count: Int
    /// The newest photo's PhotoKit id.
    let cover: String?

    /// Phone photos whose cloud copy is hidden: never shown outside Hidden's lock, not even as a cover (D48 fails closed).
    @MainActor static func hiddenInCloud(_ timeline: TimelineStore) -> Set<String> {
        let hidden = timeline.hiddenIDs
        // the edited version is the one the library shows: hidden either way counts
        return Set(BackupEngine.shared.backedUp.compactMap {
            hidden.contains($0.value.remote) || $0.value.edited.map(hidden.contains) == true ? $0.key : nil
        })
    }

    static func all(without hidden: Set<String>) async -> [PhoneAlbum] {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard s == .authorized || s == .limited else { return [] }
        return await Task.detached(priority: .utility) {
            var out: [PhoneAlbum] = []
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            albums.enumerateObjects { c, _, _ in
                let assets = PHAsset.fetchAssets(in: c, options: media(ascending: true))
                var count = assets.count, cover: String?
                if hidden.isEmpty { cover = assets.lastObject?.localIdentifier } else {
                    assets.enumerateObjects(options: .reverse) { a, _, _ in
                        if hidden.contains(a.localIdentifier) { count -= 1 } else if cover == nil { cover = a.localIdentifier }
                    }
                }
                guard count > 0 else { return }
                out.append(PhoneAlbum(id: c.localIdentifier, title: c.localizedTitle ?? "", count: count, cover: cover))
            }
            return out
        }.value
    }

    /// The album's photos as phone photos (`local:` ids), oldest first; their marks say what is backed up.
    static func assets(_ id: String, without hidden: Set<String>) async -> [Asset] {
        await Task.detached(priority: .userInitiated) {
            guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return [] }
            var out: [Asset] = []
            PHAsset.fetchAssets(in: c, options: media(ascending: true)).enumerateObjects { a, _, _ in
                if !hidden.contains(a.localIdentifier) { out.append(LocalPending.asset(a)) }
            }
            return out
        }.value
    }

    private static func media(ascending: Bool) -> PHFetchOptions {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: ascending)]
        return o
    }
}
