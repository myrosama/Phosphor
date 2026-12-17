import FluidTimeline
import SwiftUI

/// The library tab (K8): FluidTimeline's grid and viewer over the core's library, a glass header on top.
struct LibraryScreen: View {
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app
    @State private var confirmSignOut = false

    var body: some View {
        // the grid runs under the bars; it is told where they are (a hosted view under `ignoresSafeArea` is not)
        GeometryReader { g in
            FluidGrid(library: { CoreMediaLibrary(timeline: timeline) }, showsHeader: true, insets: g.safeAreaInsets)
                .ignoresSafeArea()
        }
            .overlay { emptyState }
            // signing out wipes the offline copies: a server out of reach for a moment must not cost that on one tap
            .confirmationDialog("Abmelden", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Abmelden", role: .destructive) { app.signOut(timeline) }
                Button("Abbrechen", role: .cancel) {}
            }
            .sheet(isPresented: Binding(get: { app.showBackup }, set: { app.showBackup = $0 })) { BackupView() }
    }
}

extension LibraryScreen {
    /// Nothing to show yet: why, and what to do about it.
    @ViewBuilder var emptyState: some View {
        if timeline.gridCells.isEmpty {
            if let error = timeline.error {
                ContentUnavailableView {
                    Label("Can't Load Your Library", systemImage: "wifi.exclamationmark")
                } description: { Text(error) } actions: {
                    Button("Erneut versuchen") { Task { await timeline.reload() } }.buttonStyle(.glassProminent)
                    Button("Abmelden / anderer Server", role: .destructive) { confirmSignOut = true }
                }
            } else if timeline.loading || timeline.restoring {
                ProgressView().controlSize(.large)
            } else {
                ContentUnavailableView("No Photos Yet", systemImage: "photo.on.rectangle.angled",
                                       description: Text("Photos you back up from this iPhone appear here."))
            }
        }
    }
}

/// The UIKit grid hosted in SwiftUI: the library, search results, an album.
struct FluidGrid: UIViewControllerRepresentable {
    @Environment(AppModel.self) private var app
    /// Inside a cloud album: its photos can be removed from it and made its key photo.
    var albumID: String?
    /// Made once, with the controller.
    let library: () -> CoreMediaLibrary
    /// The library's big header (title, dates, backup, Select, menu); off for a grid under a navigation bar.
    var showsHeader = false
    let insets: EdgeInsets

    func makeUIViewController(context: Context) -> PhotoGridController {
        let c = PhotoGridController(library: library(), showsHeader: showsHeader, app: app)
        c.albumID = albumID
        return c
    }
    func updateUIViewController(_ controller: PhotoGridController, context: Context) {
        controller.bars = UIEdgeInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing)
    }

    /// The grid goes (sign-out, a session that expired, Hidden locking again): its viewer goes with it.
    static func dismantleUIViewController(_ controller: PhotoGridController, coordinator: ()) {
        controller.closeViewer()
    }
}

/// The grid and the viewer it opens. The viewer is presented over everything (the tab bar too) without UIKit's own
/// animation: it flies out of its tile and back into it by itself.
final class PhotoGridController: UIViewController {
    /// The library's own grid (not an album's or search's): the level switch's flights land on its tiles.
    static weak var main: PhotoGridController?

    /// A photo's tile on screen, in window coordinates; nil when it isn't laid out there.
    func tileFrame(of id: String) -> CGRect? {
        guard let i = timelineView.library?.index(of: id), let frame = timelineView.frameForItem(at: i),
              let window = timelineView.window else { return nil }
        let r = timelineView.convert(frame, to: nil)
        return r.intersects(window.bounds) ? r : nil
    }

    /// Puts a photo in the middle of the grid now and returns its tile (a level switch's flight lands there at once).
    func revealNow(_ id: String) -> CGRect? {
        guard let i = timelineView.library?.index(of: id) else { return nil }
        restoreID = nil   // a launch's saved place never pulls the grid back from this jump
        timelineView.revealItem(at: i, centered: true)
        return tileFrame(of: id)
    }

    /// A photo's tile hidden while its picture flies onto it (nil: none hidden).
    func hideTile(_ id: String?) {
        timelineView.setHiddenItem(id.flatMap { timelineView.library?.index(of: $0) })
    }

    /// The own date (`Asset.date`) of the photo in the middle of the grid, between the bars: not the item's
    /// `creationDate`, already moved into the phone's zone (Gate 3: east of UTC, Months opened a month early).
    var middleDate: Date? {
        let safe = timelineView.bounds.inset(by: timelineView.contentInsets)
        guard let i = timelineView.item(nearest: CGPoint(x: safe.midX, y: safe.midY)) else { return nil }
        return library.asset(at: i)?.date
    }

    private let timelineView = FluidTimeline.TimelineView()
    let library: CoreMediaLibrary
    private let header: LibraryHeaderView?
    private let app: AppModel
    var albumID: String?
    /// A drag-select's starting point: what was selected before it, and whether it adds or removes.
    private var drag: (before: Set<String>, adds: Bool)?
    private let tick = UISelectionFeedbackGenerator()
    /// A share started in the viewer: cancelled when the viewer goes (sign-out, Hidden locking again).
    private var shareTask: Task<Void, Never>?
    private weak var viewer: ViewerController?
    private var subtitleKey = ""
    /// The status bar above, the tab bar below (from SwiftUI).
    var bars = UIEdgeInsets.zero { didSet { if bars != oldValue { view.setNeedsLayout() } } }

    init(library: CoreMediaLibrary, showsHeader: Bool, app: AppModel) {
        self.library = library
        header = showsHeader ? LibraryHeaderView() : nil
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        timelineView.delegate = self
        timelineView.keepsPacks = header != nil   // the library itself, not an album or search results
        view.addSubview(timelineView)
        if let header { setUp(header) }
        library.onMarksChanged = { [weak self] in self?.timelineView.reloadItems($0) }
        if header != nil { restorePlace(); Self.main = self }
        // the stutter check (UI tests, `-DCSampleLibrary 40000`): a made-up library of that many photos
        #if DEBUG
        let sample = min(UserDefaults.standard.integer(forKey: "DCSampleLibrary"), 100_000)
        timelineView.library = sample > 0 ? SampleLibrary(count: sample) : library
        #else
        timelineView.library = library
        #endif
        followSelection()
        if header != nil {
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.savePlace() }
            }
            // the library itself: "Show in Library" from a collection, and the tab tapped again (the newest photos)
            followReveal()
            NotificationCenter.default.addObserver(forName: .scrollToNewest, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.timelineView.scrollToEnd() }
            }
        }
    }

    // MARK: The place (R11): the level and the photo at the centre, kept across launches as in Photos

    private static let placeKey = "library.place"
    private var loggedLevel = -1
    /// A saved photo still to come back to (its month may load a moment after launch); the first scroll forgets it.
    private var restoreID: String?
    private var restoreUntil = Date.distantPast

    private func savePlace() {
        let level = timelineView.engine.level
        guard timelineView.engine.levels.indices.contains(level) else { return }
        var place: [String: Any] = ["columns": timelineView.engine.levels[level].columns]
        // at the newest end nothing is kept: the next launch opens there anyway, with what is new since
        if !timelineView.isAtEnd, let id = timelineView.anchorItemID { place["id"] = id }
        UserDefaults.standard.set(place, forKey: Self.placeKey)
    }

    private func restorePlace() {
        guard let place = UserDefaults.standard.dictionary(forKey: Self.placeKey) else { return }
        timelineView.initialColumns = place["columns"] as? Int
        restoreID = place["id"] as? String
        restoreUntil = Date(timeIntervalSinceNow: 5)
    }

    private func goToSavedPhoto() {
        guard let id = restoreID else { return }
        guard Date() < restoreUntil else { restoreID = nil; return }
        guard let index = library.index(of: id) else { return }
        restoreID = nil
        timelineView.revealItem(at: index)
    }

    private func setUp(_ header: LibraryHeaderView) {
        view.addSubview(header)
        // iOS 26's soft edge: the tiles blur behind the header's labels and glass, as in Photos (no tint of ours)
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = timelineView.edgeEffectScrollView
        edge.edge = .top
        header.addInteraction(edge)
        timelineView.edgeEffectScrollView.topEdgeEffect.style = .soft
        header.selectButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if app.selecting { app.endSelection() } else { app.selecting = true; Insights.feature("select") }
        }, for: .primaryActionTriggered)
        header.backupButton.addAction(UIAction { [weak self] _ in self?.app.showBackup = true }, for: .primaryActionTriggered)
        header.menuButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { return done([]) }
            let zoomIn = UIAction(title: String(localized: "Zoom In"), image: UIImage(systemName: "plus.magnifyingglass"),
                                  attributes: timelineView.canZoomIn ? [] : .disabled) { [weak self] _ in self?.timelineView.zoomIn() }
            let zoomOut = UIAction(title: String(localized: "Zoom Out"), image: UIImage(systemName: "minus.magnifyingglass"),
                                   attributes: timelineView.canZoomOut ? [] : .disabled) { [weak self] _ in self?.timelineView.zoomOut() }
            let settings = UIAction(title: String(localized: "Einstellungen", table: "Theme"), image: UIImage(systemName: "gearshape")) { [weak self] _ in
                self?.app.showSettings = true
            }
            done([UIMenu(options: .displayInline, children: [zoomIn, zoomOut]), settings])
        }])
        header.selectionMenuButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { return done([]) }
            done(AssetMenuUIKit.selection(library.timeline.assets(app.selected), app: app, timeline: library.timeline))
        }])
        followHeaderState()
    }

    /// Select/Cancel, the selection count, and the backup line (D49) follow the app's state.
    private func followHeaderState() {
        guard let header else { return }
        withObservationTracking {
            // select mode keeps the dates under the title; the count is in the bar below (Photos, D3)
            if app.selecting != header.selecting {
                header.setSelecting(app.selecting)
                subtitleKey = ""
                updateHeader()
            }
            let engine = BackupEngine.shared
            let wasHidden = header.backupButton.isHidden
            switch engine.phase {
            case .scanning: header.setBackup(String(localized: "Looking for new photos…"), symbol: "magnifyingglass")
            case .uploading:
                // what it is doing now: preparing the next photos (iCloud downloads), or sending, and how fast
                let counts = String(localized: "Backing up \(engine.finished.formatted()) of \(engine.total.formatted())")
                let text = engine.sendingBytes == nil ? String(localized: "\(counts) · getting photos ready")
                    : engine.speed > 0 ? "\(counts) · \(Fmt.bytes(Int64(engine.speed)))/s"
                    : counts
                header.setBackup(text, symbol: "arrow.up.circle")
            case .failed(let m): header.setBackup(m, symbol: "exclamationmark.icloud")
            case .idle, .done:
                // D54: why it waits, as Photos says it; "Backed up" for a few seconds after a run, then nothing
                if let hold = engine.hold {
                    header.setBackup(hold.line, symbol: hold.symbol)
                } else if engine.paused, let until = engine.pausedUntil {
                    header.setBackup(String(localized: "Backup paused until \(until.formatted(date: .omitted, time: .shortened))"), symbol: "pause.circle")
                } else if engine.phase == .done, let last = engine.lastRun, Date().timeIntervalSince(last) < 4 {
                    header.setBackup(String(localized: "Backed up · Updated just now"), symbol: "checkmark.icloud")
                    Task { @MainActor [weak self, weak header] in
                        try? await Task.sleep(for: .seconds(4))
                        guard let header, engine.phase == .done, engine.hold == nil, !engine.paused else { return }
                        header.setBackup(nil, symbol: ""); self?.view.setNeedsLayout()
                    }
                } else {
                    header.setBackup(nil, symbol: "")
                }
            }
            if wasHidden != header.backupButton.isHidden { view.setNeedsLayout() }
        } onChange: { [weak self] in
            Task { @MainActor in self?.followHeaderState() }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let top = max(bars.top, 20)
        timelineView.frame = view.bounds
        header?.layout(top: top, width: view.bounds.width)
        let headerTop = header.map { top + $0.contentHeight } ?? bars.top
        timelineView.contentInsets = UIEdgeInsets(top: headerTop, left: 0, bottom: bars.bottom + 4, right: 0)
    }

    /// The app's selection (shared with the selection bar, which also ends it) drawn on the tiles.
    private func followSelection() {
        withObservationTracking {
            timelineView.isSelecting = app.selecting
            timelineView.reloadSelection()
        } onChange: { [weak self] in
            Task { @MainActor in self?.followSelection() }
        }
    }

    private func followReveal() {
        withObservationTracking {
            guard let id = app.revealID, let i = library.index(of: id) else { return }
            app.revealID = nil
            timelineView.revealItem(at: i, centered: true)   // in the middle, as Photos opens a month at its photo
        } onChange: { [weak self] in
            Task { @MainActor in self?.followReveal() }
        }
    }

    /// The dates on screen, or the count at the newest end (every scroll frame lands here: only changes are drawn).
    private func updateHeader() {
        // D8: away from the newest end the bar folds into Years · Months · All (back at the end, the tabs)
        if app.libraryAway == timelineView.isAtEnd { app.libraryAway = !timelineView.isAtEnd }   // the bar animates it
        guard let header, !app.selecting else { return }
        let visible = timelineView.visibleItems
        // the overview levels (years, months) carry their own labels: no dates under the title, as in Photos
        let overview = timelineView.engine.levels.indices.contains(timelineView.engine.level)
            && timelineView.engine.levels[timelineView.engine.level].isOverview
        let key = overview ? "overview" : timelineView.isAtEnd ? "end-\(library.count)" : visible.map { "\($0)" } ?? ""
        guard key != subtitleKey else { return }
        subtitleKey = key
        if overview {
            header.subtitleLabel.text = nil
        } else if timelineView.isAtEnd || visible == nil {
            header.subtitleLabel.text = String(localized: "\(library.count.formatted()) Items")
        } else if let visible, let a = library.item(at: visible.lowerBound).creationDate,
                  let b = library.item(at: visible.upperBound).creationDate {
            header.subtitleLabel.text = Self.range.string(from: a, to: max(a, b))
        }
    }

    private static let range: DateIntervalFormatter = {
        let f = DateIntervalFormatter()
        f.dateTemplate = "MMM d y"   // the items' dates are already in this phone's zone (`wallClockHere`)
        return f
    }()
}

extension PhotoGridController: TimelineViewDelegate {
    func timelineViewDidUpdate(_ view: FluidTimeline.TimelineView) {
        if restoreID != nil, view.edgeEffectScrollView.isDragging { restoreID = nil }   // the person scrolls: no jump back
        // the performance log says which level a hang happened at (it said the old app's column setting)
        if header != nil, viewer == nil, view.engine.level != loggedLevel, view.engine.levels.indices.contains(view.engine.level) {
            loggedLevel = view.engine.level
            PerfLog.setScreen("Mediathek \(view.engine.levels[loggedLevel].columns) Spalten")
        }
        updateHeader()
    }

    func timelineViewDidReload(_ view: FluidTimeline.TimelineView) {
        subtitleKey = ""
        goToSavedPhoto()
        updateHeader()
        viewer?.libraryDidChange()
    }

    func timelineView(_ view: FluidTimeline.TimelineView, menuForItemAt index: Int) -> UIMenu? {
        guard let a = library.asset(at: index) else { return nil }
        if a.id.hasPrefix(LocalPending.prefix) { return phoneMenu(a, sharing: true) }
        let base = AssetMenuUIKit.context(a, app: app, timeline: library.timeline) { [weak self] in self?.library.remove([a.id]) }
        return albumItems(a).isEmpty ? base : UIMenu(children: base.children + [UIMenu(options: .displayInline, children: albumItems(a))])
    }

    /// A phone-only photo's menu (D50): what the cloud's has, through PhotoKit. Albums wait for its backup.
    private func phoneMenu(_ a: Asset, sharing: Bool) -> UIMenu {
        let lid = String(a.id.dropFirst(LocalPending.prefix.count))
        func img(_ n: String) -> UIImage? { UIImage(systemName: n) }
        // Photos' order (D4): Hide; Share, Favorite; Delete
        var list: [UIMenuElement] = [
            UIAction(title: a.isFavorite ? String(localized: "Kein Favorit") : String(localized: "Favorit"), image: img(a.isFavorite ? "heart.slash" : "heart")) { _ in
                Task { await PhoneActions.setFavorite([lid], !a.isFavorite) }
            },
        ]
        if sharing {
            list.insert(UIAction(title: String(localized: "Teilen"), image: img("square.and.arrow.up")) { [app] _ in
                Task { await ShareService.share([a.id], app: app) }
            }, at: 0)
        }
        return UIMenu(children: [
            UIAction(title: String(localized: "Ausblenden"), image: img("eye.slash")) { _ in Task { await PhoneActions.hide([lid]) } },
            UIMenu(options: .displayInline, children: list),
            UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Löschen"), image: img("trash"), attributes: .destructive) { [weak self] _ in self?.delete([a.id]) },
            ]),
        ])
    }

    /// D50: from the phone (iOS asks) and the cloud (asked here first, as it is for good until the worker has a Trash).
    private func delete(_ ids: [String], from source: UIView? = nil) {
        let run = { [app, library] in AssetActions.deleteEverywhere(ids, app: app, timeline: library.timeline) { library.remove(Set(ids)) } }
        guard ids.contains(where: { !$0.hasPrefix(LocalPending.prefix) }) else { return run() }   // phone only: iOS's own question
        confirm(on: (viewer as UIViewController?) ?? self,
                title: String(localized: "Dieses Objekt wird endgültig gelöscht. Dieser Vorgang kann nicht widerrufen werden."),
                action: String(localized: "\(AssetActions.noun(library.timeline.assets(ids))) löschen"), source: source, run)
    }

    /// In a cloud album: remove from it (the photo stays in the library), make it the album's key photo.
    private func albumItems(_ a: Asset) -> [UIMenuElement] {
        guard let albumID else { return [] }
        return [
            UIAction(title: String(localized: "Aus Album entfernen"), image: UIImage(systemName: "rectangle.stack.badge.minus")) { [weak self, app] _ in
                self?.library.remove([a.id])
                Task { await AlbumActions.remove(albumID, [a.id]) }
                app.toast(String(localized: "Aus Album entfernt"))
            },
            UIAction(title: String(localized: "Als Schlüsselfoto festlegen"), image: UIImage(systemName: "photo.badge.checkmark")) { _ in
                Task { await AlbumActions.setCover(albumID, a.id) }
            },
        ]
    }

    func timelineView(_ view: FluidTimeline.TimelineView, isItemSelectedAt index: Int) -> Bool {
        library.asset(at: index).map { app.selected.contains($0.id) } ?? false
    }

    func timelineView(_ view: FluidTimeline.TimelineView, didDragSelectFrom start: Int, to end: Int, ended: Bool) {
        guard app.selecting else { return }
        if drag == nil, let first = library.asset(at: start) {
            drag = (app.selected, !app.selected.contains(first.id))
            tick.prepare()
        }
        guard let drag else { return }
        let run = Set((min(start, end)...max(start, end)).compactMap { library.asset(at: $0)?.id })   // phone photos too (D50)
        let next = drag.adds ? drag.before.union(run) : drag.before.subtracting(run)
        if next != app.selected { app.selected = next; tick.selectionChanged() }
        if ended { self.drag = nil }
    }

    func timelineView(_ view: FluidTimeline.TimelineView, didSelectItemAt index: Int) {
        guard let a = library.asset(at: index) else { return }   // a month still loading
        if app.selecting { app.toggle(a.id); tick.selectionChanged(); return }
        viewer?.presentingViewController?.dismiss(animated: false)   // the viewer and whatever it shows (a share sheet, a question)
        let viewer = ViewerController(library: library, index: index)
        viewer.delegate = self
        viewer.modalPresentationStyle = .overFullScreen
        viewer.modalPresentationCapturesStatusBarAppearance = true
        self.viewer = viewer
        if header != nil { PerfLog.setScreen("Einzelansicht"); loggedLevel = -1 }
        present(viewer, animated: false) { viewer.open() }
        Orientation.set(.allButUpsideDown)   // the viewer turns, the grid stays upright (`Orientation`)
    }
}

extension PhotoGridController: ViewerControllerDelegate {
    func viewer(_ viewer: ViewerController, frameForItemAt index: Int) -> CGRect? {
        guard let frame = timelineView.frameForItem(at: index) else { return nil }
        let converted = timelineView.convert(frame, to: viewer.view)
        return converted.intersects(viewer.view.bounds) ? converted : nil
    }

    func viewer(_ viewer: ViewerController, thumbnailForItemAt index: Int) -> CGImage? {
        timelineView.thumbnail(forItemAt: index)
    }

    func viewer(_ viewer: ViewerController, didShowItemAt index: Int?) {
        timelineView.setHiddenItem(index)
        if let index { timelineView.revealItem(at: index) }
    }

    // MARK: Actions (the original goes out, D44; confirmations in UIKit, over the viewer)

    func viewer(_ viewer: ViewerController, menuForItemAt index: Int) -> UIMenu? {
        guard let a = library.asset(at: index) else { return nil }
        if a.id.hasPrefix(LocalPending.prefix) { return phoneMenu(a, sharing: false) }   // share and delete are in the toolbar
        func img(_ n: String) -> UIImage? { UIImage(systemName: n) }
        // in Hidden: show it again (no question: nothing is lost)
        let hideItem: UIMenuElement = a.isHidden
            ? UIAction(title: String(localized: "Einblenden"), image: img("eye")) { [weak self, app] _ in
                guard let self else { return }
                library.remove([a.id])
                AssetActions.unhide([a.id], app: app, timeline: library.timeline)
            }
            : UIAction(title: String(localized: "Ausblenden"), image: img("eye.slash")) { [weak self, weak viewer] _ in
                guard let self, let viewer else { return }
                confirm(on: viewer, title: AssetActions.hideQuestion([a]), action: String(localized: "\(AssetActions.noun([a])) ausblenden"),
                        source: nil) { [app, library] in
                    library.remove([a.id])
                    AssetActions.hide([a.id], app: app, timeline: library.timeline)
                }
            }
        return UIMenu(children: [
            UIAction(title: String(localized: "Kopieren"), image: img("doc.on.doc")) { [app] _ in Task { await AssetActions.copy([a], app: app) } },
            UIAction(title: String(localized: "Zum Album hinzufügen"), image: img("rectangle.stack.badge.plus")) { [weak self, weak viewer] _ in
                guard let self, let viewer else { return }
                let sheet = UIHostingController(rootView: AddToAlbumSheet(ids: [a.id]).environment(app).environment(library.timeline))
                viewer.present(sheet, animated: true)
            },
            hideItem,
        ] + albumItems(a))
    }

    func viewer(_ viewer: ViewerController, canDeleteItemAt index: Int) -> Bool { library.asset(at: index) != nil }

    func viewer(_ viewer: ViewerController, shareItemAt index: Int, from source: UIView) -> Bool {
        guard let a = library.asset(at: index) else { return false }
        shareTask?.cancel()
        shareTask = Task { [app] in await ShareService.share([a.id], app: app) }
        return true
    }

    func viewer(_ viewer: ViewerController, deleteItemAt index: Int, from source: UIView) {
        guard let a = library.asset(at: index) else { return }
        delete([a.id], from: source)
    }

    /// A destructive action, asked first (as Photos does, from the button that asked).
    private func confirm(on presenter: UIViewController, title: String?, action: String, source: UIView?, _ run: @escaping () -> Void) {
        let sheet = UIAlertController(title: nil, message: title, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: action, style: .destructive) { _ in run() })
        sheet.addAction(UIAlertAction(title: String(localized: "Abbrechen"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = source ?? presenter.view
        presenter.present(sheet, animated: true)
    }

    func closeViewer() {
        shareTask?.cancel()
        guard let viewer else { return }
        self.viewer = nil
        timelineView.setHiddenItem(nil)
        viewer.presentingViewController?.dismiss(animated: false)   // the viewer and whatever it shows
        Orientation.set(.portrait)
    }

    func viewerDidClose(_ viewer: ViewerController) {
        if self.viewer === viewer { self.viewer = nil }
        timelineView.setHiddenItem(nil)
        viewer.presentingViewController?.dismiss(animated: false)   // the viewer and whatever it shows
        Orientation.set(.portrait)
    }
}
