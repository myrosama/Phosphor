import SwiftUI
import AVKit
import MapKit

struct ViewerView: View {
    @State var assets: [Asset]
    let start: Int
    @State private var selection: String = ""
    @State private var chrome = true
    @State private var showInfo = false
    @State private var sheet: ActionSheet?
    @State private var video = VideoState()
    @State private var analysis = PhotoAnalysis()
    /// Live-Photo-Effekt je Foto (gemerkt, siehe LiveMode)
    @State private var liveModes: [String: LiveMode] = [:]
    /// Wischen durch die Vorschau-Leiste: Fotos wechseln im Takt, Video und Analyse erst beim Loslassen
    @State private var stripScrubbing = false
    /// Wischen nach unten zum Schließen: Versatz des Fotos (eigene Geste, siehe ViewerDismissGesture)
    @State private var drag: CGSize = .zero
    private var dragProgress: CGFloat { min(1, max(0, drag.height / 400)) }
    /// The photo flying between its tile and the screen (opening, closing); nil = the pages show.
    /// Not the system zoom transition: that grew the whole black page out of the tile and cut back to the grid.
    @State private var flight: Flight?
    /// How black the background is: 0 = the library behind shows through (the cover is clear)
    @State private var backdrop: CGFloat = 0
    /// The photo is in place: the pages show (under a flight that is about to go, so the swap shows nothing)
    @State private var landed = false
    /// The bars may show: they fade in while the photo flies in (like Apple), out as soon as it flies back
    @State private var bars = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app

    /// `image` is fixed when the flight starts: a view that loads could swap it for a blur or a grey box mid-air
    private struct Flight { let image: UIImage?; var rect: CGRect; var opacity: CGFloat = 1 }

    /// The sharpest picture already in memory: the page's original, its preview, the grid's thumbnail, the blur.
    private func picture(_ id: String) -> UIImage? {
        let c = ImageCache.shared
        return OriginalImages.shared.cached(id) ?? c.get("\(id)-preview") ?? c.get("\(id)-thumbnail") ?? c.placeholder(id)
    }

    init(assets: [Asset], start: Int) {
        _assets = State(initialValue: assets)
        self.start = start
        _selection = State(initialValue: assets.indices.contains(start) ? assets[start].id : "")
    }

    private var current: Asset? { assets.first { $0.id == selection } }

    var body: some View {
        ZStack {
            Color.black.opacity(backdrop * (1 - dragProgress)).ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(assets) { a in
                    Page(asset: a, isCurrent: a.id == selection, chrome: $chrome, video: video,
                         live: liveModes[a.id] ?? LiveMode.get(a.id), analysis: analysis)
                        .tag(a.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            // wie in Fotos: nur das Foto folgt dem Finger und wird kleiner, Leisten und Hintergrund blenden aus
            .scaleEffect(1 - dragProgress * 0.3)
            .offset(drag)
            .opacity(landed ? 1 : 0)
            .background(ViewerDismissGesture(changed: { drag = $0 }, ended: { t, v in
                if t.height > 110 || (t.height > 40 && v.y > 900) { close(velocity: v) }
                else { withAnimation(.spring(duration: 0.3)) { drag = .zero } }
            }))

            if let f = flight {
                Group { if let img = f.image { Image(uiImage: img).resizable().scaledToFill() } }
                    .frame(width: f.rect.width, height: f.rect.height)
                    .clipped()
                    .position(x: f.rect.midX, y: f.rect.midY)
                    .opacity(f.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if chrome, drag == .zero, bars, let a = current {
                VStack {
                    topBar(a)
                    if a.isLivePhoto && a.isImage { liveMenu(a).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 18) }
                    Spacer()
                    if a.isVideo, !video.unplayable { VideoControls(video: video).padding(.bottom, 6) }
                    if assets.count > 1 || a.isVideo {
                        ScrubberStrip(assets: assets, selection: $selection, video: video) { on in
                            stripScrubbing = on
                            if !on { settled(selection) }
                        }
                        .frame(height: 30).padding(.bottom, 10)
                    }
                    bottomBar(a)
                }
                .transition(.opacity)
            }
        }
        .allowsHitTesting(landed && flight == nil)
        .statusBarHidden(!chrome)
        .onChange(of: selection, initial: true) { _, id in
            app.hideTile?(id)    // dragging down shows the gap where this photo goes, not the photo twice
            if stripScrubbing { video.stop(); return }
            settled(id)
        }
        // Während ein Video läuft, blenden sich die Leisten nach kurzer Zeit aus; angehalten kommen sie zurück
        .task(id: "\(video.rolling)\(chrome)") {
            // only once it really plays: a video stuck loading at 0:00 hid its bars and looked frozen
            if video.rolling, chrome {
                try? await Task.sleep(for: .seconds(2.5))
                if video.rolling, !Task.isCancelled { withAnimation(.easeInOut(duration: 0.25)) { chrome = false } }
            }
        }
        .onChange(of: video.playing) { _, p in if !p { withAnimation(.easeInOut(duration: 0.2)) { chrome = true } } }
        .onDisappear {
            video.stop(); Orientation.set(.portrait)
            app.hideTile?(nil); app.tileFrame = nil; app.hideTile = nil
            ThumbPrefetcher.shared.focus(on: [], size: .preview)   // nothing keeps loading for a closed viewer
        }
        // Quer drehen nur in der Einzelansicht selbst – Bearbeiten, Info und Teilen bleiben im Hochformat
        .onAppear { Orientation.set(.allButUpsideDown); ViewerZoom.zoomed = false; flyIn() }
        .onChange(of: showInfo || sheet != nil, initial: true) { _, busy in
            Orientation.set(busy ? .portrait : .allButUpsideDown)
        }
        // Text/Objekte im Foto erkennen, sobald es gezeigt wird (VisionKit, auf dem iPhone)
        .task(id: "\(selection)\(stripScrubbing)") {
            analysis.lookUp = false
            if !stripScrubbing, let a = current { await analysis.analyze(a) }
        }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($sheet)
        .sheet(isPresented: $showInfo) {
            if let a = current {
                InfoSheet(asset: a, lookUp: analysis.hasLookUp(a.id) ? { showInfo = false; analysis.lookUp = true } : nil)
                    .presentationDetents([.medium, .large])
                    .preferredColorScheme(.dark)   // wie die Fotos-Ansicht immer dunkel (Bögen erben das Fenster-Erscheinungsbild)
            }
        }
    }

    /// The window the cover fills; tile frames come in its coordinates.
    private var screen: CGRect {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.bounds ?? .zero
    }

    /// Where the photo sits unzoomed: fitted into the screen, centred (as `ZoomScrollView` lays it out).
    private func fitted(_ a: Asset) -> CGRect { screen.fitting(ratio: a.ratio) }

    /// Open: the photo grows out of its tile while the black fades in, then the pages take over.
    private func flyIn() {
        guard let a = current else { return }
        // reveal: false — the tapped tile is on screen; scrolling now would move it out from under the finger
        guard !reduceMotion, screen != .zero, let from = app.tileFrame?(a, false) else {
            withAnimation(.easeOut(duration: 0.2)) { backdrop = 1; landed = true; bars = true }
            return
        }
        flight = Flight(image: picture(a.id), rect: from)
        // one frame at the tile first, then the flight
        DispatchQueue.main.async {
            withAnimation(.spring(duration: 0.4, bounce: 0.1)) {
                flight?.rect = fitted(a); backdrop = 1; bars = true
            } completion: {
                // pages first (drawn under the photo), then the photo goes: same place, same picture
                landed = true
                DispatchQueue.main.async { flight = nil }
            }
        }
    }

    /// Close: the photo flies from where it is (dragged, shrunk) back into its tile, which the grid scrolls into view;
    /// with no tile it shrinks a little and fades. A flick's speed carries into the spring.
    private func close(velocity: CGPoint = .zero) {
        // a drag ending while the photo still flies: let it spring back, or the page stays offset and dimmed
        guard flight == nil else { withAnimation(.spring(duration: 0.3)) { drag = .zero }; return }
        guard let a = current, screen != .zero else { finish(); return }
        let s = 1 - dragProgress * 0.3
        let fit = fitted(a)
        let from = CGRect(x: screen.midX + drag.width - fit.width * s / 2, y: screen.midY + drag.height - fit.height * s / 2,
                          width: fit.width * s, height: fit.height * s)
        video.stop()
        flight = Flight(image: picture(a.id), rect: from); landed = false; bars = false
        guard !reduceMotion, let to = app.tileFrame?(a, true) else {
            withAnimation(.easeOut(duration: 0.22)) {
                flight?.rect = from.insetBy(dx: from.width * 0.06, dy: from.height * 0.06); flight?.opacity = 0; backdrop = 0
            } completion: { finish() }
            return
        }
        let dx = to.midX - from.midX, dy = to.midY - from.midY, d = max(1, hypot(dx, dy))
        let toward = (velocity.x * dx + velocity.y * dy) / d / d    // share of the way per second
        withAnimation(.interpolatingSpring(duration: 0.36, bounce: 0.08, initialVelocity: min(8, max(0, toward)))) {
            flight?.rect = to; backdrop = 0
        } completion: { finish() }
    }

    /// The cover goes without an animation of its own: the photo already sits on its tile.
    private func finish() {
        app.hideTile?(nil)        // same frame as the cover goes: the tile takes over from the landed photo
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { app.viewer = nil }
    }

    /// Foto steht (nicht nur vorbeigewischt): merken, Video starten (wie Apple sofort), sonst anhalten.
    private func settled(_ id: String) {
        guard !id.isEmpty else { return }
        RecentStore.add(id, to: .recentlyViewed)
        // the neighbours' previews before the swipe, not after it; focus drops what earlier swipes queued (this
        // photo stays in the list: its load may have only the page waiting on it)
        if let i = assets.firstIndex(where: { $0.id == id }) {
            ThumbPrefetcher.shared.focus(on: [i + 1, i - 1, i + 2].filter(assets.indices.contains).map { assets[$0].id },
                                         keeping: [id], size: .preview)
        }
        if let a = current, a.isVideo, !Connectivity.shared.serverOffline { video.attach(a); video.play() } else { video.stop() }
    }

    private func topBar(_ a: Asset) -> some View {
        HStack {
            Button { close() } label: {
                Image(systemName: "chevron.left").font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 46, height: 46).contentShape(.rect)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            Spacer()
            VStack(spacing: 1) {
                Text(Fmt.relativeDay(a.date)).font(.system(size: 16, weight: .semibold))
                Text(Fmt.time.string(from: a.date) + (a.city.map { " · \($0)" } ?? ""))
                    .font(.system(size: 12)).opacity(0.8)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            Spacer()
            if a.isVideo {
                Button { video.muted.toggle() } label: {
                    Image(systemName: video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white).frame(width: 46, height: 46).contentShape(.rect)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(video.muted ? String(localized: "Ton an") : String(localized: "Ton aus"))
                AirPlayButton().frame(width: 46, height: 46).glassEffect(.regular.interactive(), in: .circle)
            }
            if !a.isLocalOnly {
            Menu {
                AssetMenu(assets: [a], style: .viewer, present: { sheet = $0 }) { removeLocal(a) }
                if a.isVideo {
                    // Für Fehlerberichte (GitHub-Issue #1): was die App angefragt hat, Antworten, Codec, Zeiten
                    Button(String(localized: "Video-Diagnose kopieren"), systemImage: "stethoscope") {
                        Task {
                            UIPasteboard.general.string = await video.diagnostics(a)
                            app.toast(String(localized: "Diagnose kopiert"))
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 46, height: 46).contentShape(.rect)
            }
            .glassEffect(.regular.interactive(), in: .circle)
            }
        }
        .padding(.horizontal, 16)
    }

    /// „LIVE ⌄“ oben links wie bei Apple: Effekt wählen.
    private func liveMenu(_ a: Asset) -> some View {
        let mode = liveModes[a.id] ?? LiveMode.get(a.id)
        return Menu {
            Picker(String(localized: "Effekt"), selection: Binding(get: { mode }, set: { m in liveModes[a.id] = m; LiveMode.set(m, for: a.id) })) {
                ForEach(LiveMode.allCases) { m in Label(m.title, systemImage: m.icon).tag(m) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: mode.icon).font(.system(size: 13, weight: .semibold))
                Text(mode == .live ? "LIVE" : mode.title.uppercased()).font(.system(size: 12, weight: .bold))
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).frame(height: 30)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .padding(.top, 4)
    }

    @ViewBuilder private func bottomBar(_ a: Asset) -> some View {
        if a.isLocalOnly { localBar(a) } else { normalBar(a) }
    }

    /// Noch nicht gesichert: Bearbeiten, Favorit usw. gehen erst, wenn das Foto auf dem Server ist
    private func localBar(_ a: Asset) -> some View {
        HStack(spacing: 8) {
            if case .uploading(let p) = LocalPending.shared.badges[a.id] {
                ProgressView(value: p).progressViewStyle(.circular).controlSize(.small).tint(.white)
                Text(String(localized: "Wird gesichert …"))
            } else if LocalPending.shared.badges[a.id] == .processing {
                Image(systemName: "checkmark.icloud")
                Text(String(localized: "Gesichert, wird verarbeitet …"))
            } else {
                Image(systemName: "icloud.slash")
                Text(String(localized: "Noch nicht gesichert"))
            }
        }
        .font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
        .padding(.horizontal, 18).frame(height: 46)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, 6)
    }

    private func normalBar(_ a: Asset) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                // Tippen teilt die Datei wie in Fotos, langes Drücken bietet zusätzlich „Als Link teilen“
                Menu {
                    Button(String(localized: "Datei senden"), systemImage: "doc") { Task { await ShareService.share([a.id], app: app) } }
                    Button(String(localized: "Teilen-Optionen …"), systemImage: "slider.horizontal.3") { sheet = .shareOptions([a.id]) }
                } label: {
                    Image(systemName: "square.and.arrow.up").frame(width: 52, height: 52).contentShape(.rect)
                } primaryAction: { Task { await ShareService.share([a.id], app: app) } }
                .glassEffect(.regular.interactive(), in: .circle)
                Spacer()
                HStack(spacing: 2) {
                    // Tippfläche 44 × 52 (Apple: mindestens 44 pt), sonst traf man nur das 20-pt-Symbol
                    Button { toggleFavorite(a) } label: {
                        Image(systemName: a.isFavorite ? "heart.fill" : "heart").frame(width: 44, height: 52).contentShape(.rect)
                    }
                    Button { showInfo = true } label: {
                        // wie Apple: Sterne am „i“, wenn sich etwas im Foto nachschlagen lässt
                        Image(systemName: "info.circle")
                            .overlay(alignment: .topTrailing) {
                                if analysis.hasLookUp(a.id) {
                                    Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).offset(x: 5, y: -4)
                                }
                            }
                            .frame(width: 44, height: 52).contentShape(.rect)
                    }
                    .accessibilityLabel(analysis.hasLookUp(a.id) ? String(localized: "Info, Nachschlagen verfügbar") : String(localized: "Info"))
                }
                .padding(.horizontal, 12).frame(height: 52)
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer()
                Button(role: .destructive) { sheet = .confirmDeleteForever([a]) { removeLocal(a) } } label: {
                    Image(systemName: "trash").frame(width: 52, height: 52).contentShape(.rect)
                }
                .glassEffect(.regular.interactive(), in: .circle)
            }
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    private func toggleFavorite(_ a: Asset) {
        guard let i = assets.firstIndex(of: a) else { return }
        var b = a; b.isFavorite.toggle()
        assets[i] = b; timeline.update(b)
        Task { try? await ImmichClient.shared.setFavorite(a.id, b.isFavorite) }
    }

    /// Nach Löschen/Ausblenden zum nächsten Objekt springen.
    private func removeLocal(_ a: Asset) {
        guard let i = assets.firstIndex(where: { $0.id == a.id }) else { return }
        assets.remove(at: i)
        if assets.isEmpty { finish(); return }
        selection = assets[min(i, assets.count - 1)].id
    }
}

private struct Page: View {
    let asset: Asset
    let isCurrent: Bool
    @Binding var chrome: Bool
    let video: VideoState
    let live: LiveMode
    let analysis: PhotoAnalysis

    var body: some View {
        Group {
            if asset.isVideo {
                VideoPage(asset: asset, isCurrent: isCurrent, video: video, chrome: $chrome)
            } else {
                ZoomableImage(asset: asset, chrome: $chrome, live: isCurrent ? live : .live,
                              analysis: isCurrent ? analysis : nil)
            }
        }
    }
}

/// Originale der zuletzt angesehenen Fotos (HDR, bis 4096 px) – wenige im Speicher, sie sind groß.
@MainActor
final class OriginalImages {
    static let shared = OriginalImages()
    private var cache: [(String, UIImage)] = []
    private var running: [String: Task<UIImage?, Never>] = [:]
    /// Originaldaten von Fotos mit Tiefenkarte (für die räumliche Szene)

    func cached(_ id: String) -> UIImage? { cache.first { $0.0 == id }?.1 }

    /// Sign-out: the last account's originals leave memory.
    func clear() {
        running.values.forEach { $0.cancel() }
        running = [:]; cache = []
    }

    func load(_ id: String) async -> UIImage? {
        if let hit = cached(id) { return hit }
        if Connectivity.shared.serverOffline { return nil }
        let t = running[id] ?? Task {
            guard let url = ImmichClient.shared.originalURL(id), let data = try? await ImmichClient.shared.data(url) else { return nil }
            return await Task.detached(priority: .userInitiated) { () -> UIImage? in
                var c = UIImageReader.Configuration()
                #if targetEnvironment(simulator)
                c.prefersHighDynamicRange = false           // der Simulator zeichnet HDR-Bilder schwarz
                #else
                c.prefersHighDynamicRange = true            // Gain-Map/HDR erhalten
                #endif
                c.preparesImagesForDisplay = true
                c.preferredThumbnailSize = CGSize(width: 4096, height: 4096)
                return UIImageReader(configuration: c).image(data: data)
            }.value
        }
        running[id] = t
        let img = await t.value
        running[id] = nil
        if let img { cache.removeAll { $0.0 == id }; cache.append((id, img)); if cache.count > 3 { cache.removeFirst() } }
        return img
    }
}

/// Bild mit Pinch-Zoom, Doppeltipp und Verschieben.
private struct ZoomableImage: View {
    let asset: Asset
    @Binding var chrome: Bool
    var live: LiveMode = .live
    var analysis: PhotoAnalysis? = nil
    @State private var exposure: UIImage?
    @State private var scale: CGFloat = 1
    @State private var playLive = false
    @State private var full: UIImage?
    @Environment(AppModel.self) private var app
    /// Apples „Vitality“: beim Hinwischen bewegt sich ein Live Photo einmal kurz (stumm), dann steht das Foto
    /// Der Clip wird vorher geladen (sonst ist das feste Zeitfenster beim Streamen oft vorbei, bevor ein Bild kommt).
    @State private var vitality: URL?
    @State private var vitalityShown = false
    /// The sharp picture is still coming after 2 s: a ring at the photo's corner, so it doesn't look stuck
    @State private var slow = false
    /// The sharp picture arrived while the ring showed: it fills up before it goes
    @State private var arrived = false

    var body: some View {
        // Zoom wie in Fotos über eine UIScrollView (GitHub #52): Pinch am Fingerpunkt, gezoomt frei schieben mit
        // Schwung und Abfedern am Rand, Doppeltipp zoomt an die getippte Stelle. Ungezoomt ist das Schieben aus,
        // damit Blättern (TabView) und Wischen zum Schließen wie bisher gehen.
        ZoomScroll(ratio: asset.ratio, pixelWidth: full.map { $0.size.width * $0.scale } ?? 0, scale: $scale, active: analysis != nil,
                   onTap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } }) {
            layers.environment(app)
        }
        .ignoresSafeArea()
        .overlay(alignment: .bottom) {
            // ohne Server: gespeicherte Vorschau statt Original (wie Apple bei „Speicher optimieren“)
            if Connectivity.shared.serverOffline && chrome && scale <= 1.01 {
                OfflineBadge(text: String(localized: "Offline – Vorschau, Original nicht verfügbar")).padding(.bottom, 170)
            }
        }
        .task(id: asset.id) {
            // waits on the same download as the page (shared in ImageCache), not a second one
            let c = ImageCache.shared
            guard c.get("\(asset.id)-preview") == nil, c.canLoad(asset.id) else { return }
            _ = await withRing { await c.load(asset.id, .preview) }
        }
        .task(id: live) {
            guard live == .longExposure, exposure == nil, let v = asset.livePhotoVideoId else { return }
            exposure = await LiveClip.longExposure(v)
        }
        .task(id: analysis != nil) {
            guard analysis != nil, asset.isLivePhoto, live == .live, !vitalityShown, let v = asset.livePhotoVideoId else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let f = await LiveClip.file(v), !Task.isCancelled else { return }
            vitalityShown = true
            withAnimation(.easeIn(duration: 0.15)) { vitality = f }
            // falls das Ende-Signal ausbleibt
            try? await Task.sleep(for: .seconds(3))
            if vitality != nil { withAnimation(.easeOut(duration: 0.3)) { vitality = nil } }
        }
        // the offline flag in the id: back online, the original is asked for again
        .task(id: "\(analysis != nil)\(app.alwaysOriginal || scale > 1.01)\(Connectivity.shared.serverOffline)") {
            // nur das gerade gezeigte Foto, kurz verzögert (beim schnellen Wischen nichts laden);
            // „Original immer anzeigen“ aus → erst beim Hineinzoomen (Immichs Vorschau ist ohne HDR)
            guard analysis != nil, full == nil, app.alwaysOriginal || scale > 1.01 else { return }
            try? await Task.sleep(for: .milliseconds(app.alwaysOriginal ? 200 : 0))
            // the original is the long wait (several MB): the ring shows for it too, not only for the preview
            guard !Task.isCancelled, let img = await withRing({ await OriginalImages.shared.load(asset.id) }) else { return }
            withAnimation(.easeOut(duration: 0.2)) { full = img }
        }
    }

    /// Runs a load; past 2 s the ring shows, fills up when the load ends, then goes.
    private func withRing<T>(_ load: () async -> T) async -> T {
        let mark = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { arrived = false; withAnimation(.easeIn(duration: 0.2)) { slow = true } }
        }
        let result = await load()
        mark.cancel()
        if slow {
            withAnimation(.easeOut(duration: 0.25)) { arrived = true }
            try? await Task.sleep(for: .milliseconds(300))
            withAnimation(.easeOut(duration: 0.2)) { slow = false }
        }
        return result
    }

    /// Alle Ebenen eines Fotos in der Größe des eingepassten Bildes (Vorschau, Original, Live-Text, Live Photo)
    private var layers: some View {
        ZStack {
            AssetThumb(id: asset.id, size: .preview)
            // Original über der Vorschau: scharf beim Zoomen und mit HDR (Gain-Map) wie bei Apple
            if let full {
                Image(uiImage: full).resizable()
                    .allowedDynamicRange(.high)
                    .transition(.opacity)
            }
            if let analysis, PhotoAnalysis.supported, !playLive, live != .loop, live != .bounce {
                AnalysisOverlay(analysis: analysis.analysis(asset.id), chrome: chrome, lookUp: analysis.lookUp)
            }
            if let v = asset.livePhotoVideoId {
                switch live {
                case .loop, .bounce:
                    LiveEffectPlayer(videoID: v, bounce: live == .bounce).id("\(v)\(live.rawValue)")
                case .longExposure:
                    if let exposure { Image(uiImage: exposure).resizable() }
                    else { ProgressView().tint(.white) }
                case .live:
                    if playLive { LoopingVideo(id: v) }
                    else if let f = vitality {
                        VitalityVideo(url: f) { withAnimation(.easeOut(duration: 0.3)) { vitality = nil } }.transition(.opacity)
                    }
                case .off: EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .bottomTrailing) {
            if slow { LoadingMark(done: arrived).padding(10).transition(.opacity) }
        }
        .contentShape(.rect)
        .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: { p in
            if asset.isLivePhoto, live == .live, scale <= 1.01 { playLive = p }
        })
    }
}

private struct VideoPage: View {
    let asset: Asset
    let isCurrent: Bool
    let video: VideoState
    @Binding var chrome: Bool

    var body: some View {
        ZStack {
            AssetThumb(id: asset.id, size: .preview).aspectRatio(asset.ratio, contentMode: .fit)
            if video.id == asset.id, video.unplayable { UnplayableVideoNote() }
            else if video.id == asset.id, let p = video.player {
                PlayerSurface(player: p)
                if video.waiting { ProgressView().controlSize(.large).tint(.white) }
            }
            else if Connectivity.shared.serverOffline {
                VStack(spacing: 10) {
                    Image(systemName: "play.slash.fill").font(.system(size: 40))
                    Text(String(localized: "Video braucht Verbindung zum Server")).font(.headline)
                }
                .foregroundStyle(.white).shadow(radius: 6)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } }
        .onChange(of: Connectivity.shared.serverOffline) { _, off in
            // only the page on screen: a neighbouring video page started off-screen, with sound
            if !off, isCurrent, video.id.isEmpty || video.id == asset.id { video.attach(asset); video.play() }
        }
    }
}

/// Apple's "still loading" mark (Photos shows it while an original downloads): a white ring that fills up.
/// shortcut: the download reports no size, so the fill follows time — fast at first, slowing towards 90 % — and jumps
/// to full when the picture arrives; switch to the real byte count once the core's media server (I5) reports it.
struct LoadingMark: View {
    var done = false
    @State private var shown = Date()
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30)) { t in
            let p = done ? 1 : 0.9 * (1 - exp(-t.date.timeIntervalSince(shown) / 2.5))
            ZStack {
                Circle().stroke(.white, lineWidth: 2)
                Wedge(fraction: p).fill(.white).padding(4)
            }
        }
        .frame(width: 24, height: 24)
        .shadow(color: .black.opacity(0.4), radius: 2)
        .onAppear { shown = Date() }
        .accessibilityLabel(String(localized: "Wird geladen"))
    }
    private struct Wedge: Shape {
        var fraction: Double
        func path(in r: CGRect) -> Path {
            var p = Path()
            let c = CGPoint(x: r.midX, y: r.midY)
            p.move(to: c)
            p.addArc(center: c, radius: r.width / 2, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * fraction), clockwise: false)
            p.closeSubpath()
            return p
        }
    }
}

struct OfflineBadge: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "wifi.slash")
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
    }
}

/// Statt schwarzem Bild: Video ist auf dem iPhone nicht abspielbar – und wie der Server-Admin es lösen kann.
private struct UnplayableVideoNote: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "play.slash.fill").font(.system(size: 40))
            Text(String(localized: "Dieses Video kann das iPhone nicht abspielen")).font(.headline)
            Text(String(localized: "This video's format can't be played on iPhone (for example HEVC tagged “hev1”, VP9 or AV1)."))
                .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
        }
        .foregroundStyle(.white).shadow(radius: 6)
        .padding(24)
        .frame(maxWidth: 420)
        .background(.black.opacity(0.55), in: .rect(cornerRadius: 22))
        .padding(20)
    }
}

/// Live-Photo-Video stumm in Schleife (beim Gedrückthalten).
private struct LoopingVideo: UIViewRepresentable {
    let id: String
    var muted = false
    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        if let url = ImmichClient.shared.videoURL(id) {
            let item = AVPlayerItem(asset: ImmichClient.shared.avAsset(url))
            let p = AVQueuePlayer(); p.isMuted = muted
            context.coordinator.looper = AVPlayerLooper(player: p, templateItem: item)
            v.layer0.player = p; v.layer0.videoGravity = .resizeAspect
            p.play()
        }
        return v
    }
    func updateUIView(_ uiView: PlayerView, context: Context) {}
    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var looper: AVPlayerLooper? }
    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var layer0: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// Apples „Vitality“: einmal die Bewegung bis zum Foto-Zeitpunkt (Mitte des Live-Clips), stumm, dann `done`.
private struct VitalityVideo: UIViewRepresentable {
    let url: URL
    // @MainActor: der Beobachter läuft auf der Hauptwarteschlange; so gilt der Abschluss als sicher weitergebbar (Swift 6 / neues SDK)
    let done: @MainActor () -> Void
    func makeUIView(context: Context) -> LoopingVideo.PlayerView {
        let v = LoopingVideo.PlayerView()
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item); p.isMuted = true
        v.layer0.player = p; v.layer0.videoGravity = .resizeAspect
        let c = context.coordinator, done = done
        c.player = p
        c.end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
            MainActor.assumeIsolated { done() }
        }
        Task { @MainActor in
            let d = (try? await item.asset.load(.duration).seconds) ?? 0
            let mid = d > 0.5 ? d / 2 : max(d, 0.1)
            item.forwardPlaybackEndTime = CMTime(seconds: mid, preferredTimescale: 600)
            await p.seek(to: CMTime(seconds: max(0, mid - 1.3), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            p.play()
        }
        return v
    }
    func updateUIView(_ uiView: LoopingVideo.PlayerView, context: Context) {}
    static func dismantleUIView(_ uiView: LoopingVideo.PlayerView, coordinator: Coord) {
        coordinator.player?.pause()
        if let e = coordinator.end { NotificationCenter.default.removeObserver(e) }
    }
    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var player: AVPlayer?; var end: NSObjectProtocol? }
}

/// Info wie in Fotos: Untertitel, Datum + Dateiname, Kamera-Karte, Karte mit „Anpassen“.
private struct InfoSheet: View {
    let asset: Asset
    /// nil = nichts zum Nachschlagen im Foto
    var lookUp: (() -> Void)? = nil
    @Environment(AppModel.self) private var app
    @State private var dto: AssetDTO?
    @State private var nearby: [MapMarkerDTO] = []
    @State private var nearbyChecked = false
    @State private var albums: [AlbumDTO] = []
    @State private var caption = ""
    @State private var sheet: ActionSheet?
    @FocusState private var editingCaption: Bool

    var body: some View {
        NavigationStack {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let lookUp {
                    Button(action: lookUp) {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkle.magnifyingglass").font(.system(size: 20)).foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "Nachschlagen")).font(.system(size: 16, weight: .semibold))
                                Text(String(localized: "Pflanze, Tier, Sehenswürdigkeit oder Kunstwerk im Foto")).font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .padding(14)
                        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                }
                TextField(String(localized: "Untertitel hinzufügen"), text: $caption, axis: .vertical)
                    .font(.system(size: 17))
                    .focused($editingCaption)
                    .submitLabel(.done)
                    .onChange(of: editingCaption) { _, f in if !f { saveCaption() } }
                    .padding(.top, lookUp == nil ? 16 : 6)   // mittig zwischen Blattkante und Trennlinie
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Fmt.fullDateTime.string(from: asset.date))
                            .font(.system(size: 16, weight: .semibold))
                        Text(fileName).font(.system(size: 15)).foregroundStyle(.secondary)
                    }
                }
                if let src = Provenance.source(dto?.originalFileName, make: dto?.exifInfo?.make) {
                    Label(src, systemImage: Provenance.isScreen(src) ? "camera.viewfinder" : "square.and.arrow.down")
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                }
                albumsRow
                cameraCard
                mapCard
            }
            .padding(.horizontal, 20).padding(.bottom, 30)
        }
        .scrollDismissesKeyboard(.immediately)
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(for: CollectionRoute.self) { r in CollectionDetail(route: r, model: CollectionsModel()) }
        }
        .task {
            dto = try? await ImmichClient.shared.asset(asset.id)
            caption = dto?.exifInfo?.description ?? ""
            albums = (try? await ImmichClient.shared.albums(containing: asset.id)) ?? []
        }
        .actionSheets($sheet)
    }

    /// In welchen Alben das Foto liegt (Apple: „In Alben“).
    @ViewBuilder private var albumsRow: some View {
        if !albums.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(albums.count == 1 ? String(localized: "In Album") : String(localized: "In \(albums.count) Alben")).font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(albums) { al in
                            NavigationLink(value: CollectionRoute.album(AlbumRef(id: al.id, name: al.albumName))) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Group { if let t = al.albumThumbnailAssetId { AssetThumb(id: t) } else { Color(white: 0.16) } }
                                        .frame(width: 86, height: 86).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Text(al.albumName).font(.system(size: 12, weight: .medium)).lineLimit(1).frame(width: 86, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private var fileName: String { ((dto?.originalFileName ?? "") as NSString).deletingPathExtension }

    private var cameraCard: some View {
        let e = dto?.exifInfo
        let ext = ((dto?.originalFileName ?? "") as NSString).pathExtension.uppercased()
        let format = ["HEIC": "HEIF", "JPG": "JPEG", "JPEG": "JPEG", "PNG": "PNG", "MOV": "MOV", "MP4": "MP4", "DNG": "RAW"][ext] ?? ext
        let w = e?.exifImageWidth ?? 0, h = e?.exifImageHeight ?? 0
        let mp = Int((w * h / 1_000_000).rounded())
        let size = e?.fileSizeInByte.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
        let line = [mp > 0 ? "\(mp) MP" : nil, w > 0 ? "\(Int(w)) × \(Int(h))" : nil, size.isEmpty ? nil : size].compactMap { $0 }.joined(separator: " • ")
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text([e?.make, e?.model].compactMap { $0 }.joined(separator: " ").nonEmpty ?? String(localized: "Unbekannte Kamera"))
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                if !format.isEmpty {
                    Text(format).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color(white: 0.3)))
                }
            }
            .padding(14)
            .background(Color(white: 0.2))
            VStack(alignment: .leading, spacing: 4) {
                Text(e?.lensModel ?? String(localized: "Keine Objektivinformationen")).font(.system(size: 15))
                    .foregroundStyle(e?.lensModel == nil ? .secondary : .primary)
                Text(line).font(.system(size: 15)).foregroundStyle(.secondary)
            }
            .padding(14)
            Divider()
            HStack(spacing: 0) {
                exif(e?.iso.map { "ISO \(Int($0))" })
                exif(e?.focalLength.map { "\(Int($0)) mm" })
                exif(nil)
                exif(e?.fNumber.map { String(format: "ƒ%.1f", $0) })
                exif(e?.exposureTime.map { "\($0) s" })
            }
            .padding(.vertical, 12)
        }
        .background(Color(white: 0.14))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func exif(_ v: String?) -> some View {
        Text(v ?? "–").font(.system(size: 13)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) { Rectangle().fill(Color(white: 0.3)).frame(width: 1, height: 16) }
    }

    /// Fotos im Umkreis von ~1 km (Immich-Kartenpunkte), ohne dieses Foto
    private func loadNearby(_ lat: Double, _ lon: Double) async {
        let all = (try? await ImmichClient.shared.mapMarkers()) ?? []
        let here = CLLocation(latitude: lat, longitude: lon)
        nearby = all.filter { $0.id != asset.id && here.distance(from: CLLocation(latitude: $0.lat, longitude: $0.lon)) < 1000 }
        nearbyChecked = true
        if nearby.isEmpty { app.toast(String(localized: "Keine anderen Fotos in der Nähe")) }
    }

    @ViewBuilder private var mapCard: some View {
        if let lat = dto?.exifInfo?.latitude, let lon = dto?.exifInfo?.longitude, !(lat == 0 && lon == 0) {
            VStack(spacing: 0) {
                Map(initialPosition: .region(MKCoordinateRegion(center: .init(latitude: lat, longitude: lon),
                                                                latitudinalMeters: 1500, longitudinalMeters: 1500)),
                    interactionModes: []) {
                    // „Fotos in der Nähe zeigen“: andere Fotos im Umkreis von ~1 km als kleine Vorschauen
                    ForEach(nearby.prefix(25)) { m in
                        Annotation("", coordinate: .init(latitude: m.lat, longitude: m.lon), anchor: .bottom) {
                            AssetThumb(id: m.id).frame(width: 30, height: 30)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white, lineWidth: 2))
                        }
                    }
                    Annotation("", coordinate: .init(latitude: lat, longitude: lon), anchor: .bottom) {
                        AssetThumb(id: asset.id).frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 3))
                    }
                }
                .frame(height: 170)
                HStack {
                    Text([dto?.exifInfo?.city, dto?.exifInfo?.country].compactMap { $0 }.joined(separator: ", "))
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                }
                .padding(14)
                if !nearby.isEmpty {
                    NavigationLink(value: CollectionRoute.assets(title: String(localized: "In der Nähe"), ids: nearby.map(\.id))) {
                        HStack {
                            Label(String(localized: "\(nearby.count) Fotos in der Nähe"), systemImage: "mappin.and.ellipse")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 15)).padding(.horizontal, 14).padding(.bottom, 14)
                    }
                    .buttonStyle(.plain)
                } else if !nearbyChecked {
                    Button(String(localized: "Fotos in der Nähe zeigen")) { Task { await loadNearby(lat, lon) } }
                        .font(.system(size: 15)).padding(.horizontal, 14).padding(.bottom, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(Color(white: 0.14))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func saveCaption() {
        let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != (dto?.exifInfo?.description ?? "") else { return }
        Task { try? await ImmichClient.shared.raw("assets/\(asset.id)", method: "PUT", body: ImmichClient.shared.json(["description": text])) }
    }
}

extension String { var nonEmpty: String? { isEmpty ? nil : self } }

extension CGRect {
    /// The largest rect of this width/height `ratio` inside this one, centred.
    func fitting(ratio: CGFloat) -> CGRect {
        let r = max(0.05, ratio)
        let size = width / max(1, height) > r ? CGSize(width: height * r, height: height) : CGSize(width: width, height: width / r)
        return CGRect(x: midX - size.width / 2, y: midY - size.height / 2, width: size.width, height: size.height)
    }
}

/// Woher ein Foto stammt – aus dem Dateinamen, wie ihn Apps beim Speichern vergeben (Apple: „Gespeichert aus …“).
enum Provenance {
    /// Bildschirmfoto/-aufnahme statt gespeicherter Datei (Symbol)
    static func isScreen(_ s: String) -> Bool { s == String(localized: "Bildschirmfoto") || s == String(localized: "Bildschirmaufnahme") }
    static func source(_ fileName: String?, make: String?) -> String? {
        guard let n = fileName?.lowercased(), !n.isEmpty else { return nil }
        let app: String?
        if n.contains("-wa") || n.hasPrefix("whatsapp") { app = "WhatsApp" }
        else if n.hasPrefix("screenshot") || n.hasPrefix("bildschirmfoto") || n.hasPrefix("simulator screenshot") { return String(localized: "Bildschirmfoto") }
        else if n.hasPrefix("rpreplay") || n.hasPrefix("screenrecording") || n.hasPrefix("bildschirmaufnahme") { return String(localized: "Bildschirmaufnahme") }
        else if n.hasPrefix("fb_img") || n.hasPrefix("fb_vid") { app = "Facebook" }
        else if n.hasPrefix("received_") { app = "Messenger" }
        else if n.hasPrefix("snapchat-") { app = "Snapchat" }
        else if n.hasPrefix("signal-") { app = "Signal" }
        else if n.hasPrefix("telegram") || (n.hasPrefix("photo_") && n.contains("_20")) { app = "Telegram" }
        else if n.contains("instagram") { app = "Instagram" }
        else if n.contains("tiktok") || n.hasPrefix("snaptik") || n.hasPrefix("ssstik") { app = "TikTok" }
        else if n.hasPrefix("threema") { app = "Threema" }
        else if make == nil, n.hasSuffix(".png"), n.hasPrefix("img_") { return String(localized: "Bildschirmfoto") }
        else { app = nil }
        return app.map { String(localized: "Gespeichert aus \($0)") }
    }
}

