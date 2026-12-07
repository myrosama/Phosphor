import FluidTimeline
import SwiftUI

/// The library tab (K8): FluidTimeline's grid and viewer over the core's library, a glass header on top.
struct LibraryScreen: View {
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app
    @State private var header = LibraryTopBar.Model()
    @State private var confirmSignOut = false

    var body: some View {
        // the grid runs under the bars; it is told where they are (a hosted view under `ignoresSafeArea` is not)
        GeometryReader { g in
            FluidGrid(library: { CoreMediaLibrary(timeline: timeline) }, header: header, insets: g.safeAreaInsets)
                .ignoresSafeArea()
        }
            .overlay(alignment: .top) { LibraryTopBar(model: header) }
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

/// Title, the visible dates, the backup line (D49) and the grid's menu, in Liquid Glass.
struct LibraryTopBar: View {
    @Observable @MainActor final class Model {
        var subtitle = ""
        var canZoomIn = false
        var canZoomOut = false
        @ObservationIgnored var zoom: ((Bool) -> Void)?
    }

    let model: Model
    @Environment(AppModel.self) private var app

    private var selectedText: String {
        app.selected.isEmpty ? String(localized: "Select Items") : String(localized: "\(app.selected.count) Selected")
    }

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Library").font(.largeTitle.bold())
                Text(app.selecting ? selectedText : model.subtitle).font(.subheadline.weight(.semibold)).opacity(0.85)
                    .contentTransition(.numericText())
                BackupLine().padding(.top, 6)
            }
            Spacer()
            GlassEffectContainer {
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.snappy) { if app.selecting { app.endSelection() } else { app.selecting = true } }
                    } label: {
                        Text(app.selecting ? "Cancel" : "Select").font(.system(size: 16, weight: .semibold))
                            .padding(.horizontal, 16).frame(height: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    Menu {
                        Button("Zoom In", systemImage: "plus.magnifyingglass") { model.zoom?(true) }.disabled(!model.canZoomIn)
                        Button("Zoom Out", systemImage: "minus.magnifyingglass") { model.zoom?(false) }.disabled(!model.canZoomOut)
                        Divider()
                        Button(String(localized: "Einstellungen", table: "Theme"), systemImage: "gearshape") { app.showSettings = true }
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44)
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel(Text("View Options"))
                }
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 20)
        // over the dark fade at the top of the grid (EdgeBlurView), light mode too
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.25), radius: 6, y: 1)
        .environment(\.colorScheme, .dark)
    }
}

/// D49: the backup, always in sight while it runs or when something went wrong; a tap opens the backup screen.
private struct BackupLine: View {
    @Environment(AppModel.self) private var app
    private var engine: BackupEngine { .shared }

    var body: some View {
        if let text {
            Button { app.showBackup = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon).symbolEffect(.pulse, isActive: engine.phase == .uploading)
                    Text(text).lineLimit(1).contentTransition(.numericText())
                    if engine.phase == .uploading, engine.total > 0 {
                        ProgressView(value: Double(engine.finished), total: Double(engine.total))
                            .frame(width: 44).tint(.accentColor)
                    }
                }
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .transition(.blurReplace)
        }
    }

    private var icon: String {
        switch engine.phase {
        case .failed: "exclamationmark.icloud"
        case .uploading, .scanning: "arrow.up.circle"
        default: "checkmark.icloud"
        }
    }

    private var text: String? {
        switch engine.phase {
        case .scanning: String(localized: "Looking for new photos…")
        case .uploading: String(localized: "Backing up \(engine.finished.formatted()) of \(engine.total.formatted())")
        case .failed(let m): m
        case .idle, .done: nil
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
    /// The library's big header (title, dates, menu), or nil for a plain grid under a navigation bar.
    var header: LibraryTopBar.Model?
    let insets: EdgeInsets

    func makeUIViewController(context: Context) -> PhotoGridController {
        let c = PhotoGridController(library: library(), header: header, app: app)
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
    private let timelineView = FluidTimeline.TimelineView()
    private let edge = EdgeBlurView()
    let library: CoreMediaLibrary
    private let header: LibraryTopBar.Model?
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

    init(library: CoreMediaLibrary, header: LibraryTopBar.Model?, app: AppModel) {
        self.library = library
        self.header = header
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        timelineView.delegate = self
        view.addSubview(timelineView)
        if header != nil { view.addSubview(edge) }
        library.onMarksChanged = { [weak self] in self?.timelineView.reloadItems($0) }
        timelineView.library = library
        followSelection()
        if header != nil {
            // the library itself: "Show in Library" from a collection, and the tab tapped again (the newest photos)
            followReveal()
            NotificationCenter.default.addObserver(forName: .scrollToNewest, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.timelineView.scrollToEnd() }
            }
        }
        header?.zoom = { [weak self] zoomIn in
            guard let self else { return }
            if zoomIn { timelineView.zoomIn() } else { timelineView.zoomOut() }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let top = max(bars.top, 20)
        timelineView.frame = view.bounds
        timelineView.contentInsets = UIEdgeInsets(top: header != nil ? top + 64 : bars.top, left: 0, bottom: bars.bottom + 4, right: 0)
        // solid under the title and the dates, fading out below them
        edge.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: top + 120)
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
            timelineView.revealItem(at: i)
        } onChange: { [weak self] in
            Task { @MainActor in self?.followReveal() }
        }
    }

    private func updateHeader() {
        guard let header else { return }
        // every scroll frame lands here: write only changes, or SwiftUI redraws the header each frame
        if header.canZoomIn != timelineView.canZoomIn { header.canZoomIn = timelineView.canZoomIn }
        if header.canZoomOut != timelineView.canZoomOut { header.canZoomOut = timelineView.canZoomOut }
        let visible = timelineView.visibleItems
        let key = timelineView.isAtEnd ? "end-\(library.count)" : visible.map { "\($0)" } ?? ""
        guard key != subtitleKey else { return }
        subtitleKey = key
        if timelineView.isAtEnd || visible == nil {
            header.subtitle = String(localized: "\(library.count.formatted()) Items")
        } else if let visible, let a = library.item(at: visible.lowerBound).creationDate,
                  let b = library.item(at: visible.upperBound).creationDate {
            header.subtitle = Self.range.string(from: a, to: max(a, b))
        }
    }

    private static let range: DateIntervalFormatter = {
        let f = DateIntervalFormatter()
        f.dateTemplate = "MMM d y"   // the items' dates are already in this phone's zone (`wallClockHere`)
        return f
    }()
}

extension PhotoGridController: TimelineViewDelegate {
    func timelineViewDidUpdate(_ view: FluidTimeline.TimelineView) { updateHeader() }

    func timelineViewDidReload(_ view: FluidTimeline.TimelineView) {
        subtitleKey = ""
        updateHeader()
        viewer?.libraryDidChange()
    }

    func timelineView(_ view: FluidTimeline.TimelineView, menuForItemAt index: Int) -> UIMenu? {
        guard let a = library.asset(at: index), !a.id.hasPrefix(LocalPending.prefix) else { return nil }
        let base = AssetMenuUIKit.context(a, app: app, timeline: library.timeline) { [weak self] in self?.library.remove([a.id]) }
        return albumItems(a).isEmpty ? base : UIMenu(children: base.children + [UIMenu(options: .displayInline, children: albumItems(a))])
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
        // phone-only photos are not in the cloud yet: the selection's actions are cloud actions
        let run = Set((min(start, end)...max(start, end)).compactMap { library.asset(at: $0)?.id }.filter { !$0.hasPrefix(LocalPending.prefix) })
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
        present(viewer, animated: false) { viewer.open() }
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
        guard let a = library.asset(at: index), !a.id.hasPrefix(LocalPending.prefix) else { return nil }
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

    func viewer(_ viewer: ViewerController, canDeleteItemAt index: Int) -> Bool {
        library.asset(at: index).map { !$0.id.hasPrefix(LocalPending.prefix) } ?? false
    }

    func viewer(_ viewer: ViewerController, shareItemAt index: Int, from source: UIView) -> Bool {
        guard let a = library.asset(at: index), !a.id.hasPrefix(LocalPending.prefix) else { return false }
        shareTask?.cancel()
        shareTask = Task { [app] in await ShareService.share([a.id], app: app) }
        return true
    }

    func viewer(_ viewer: ViewerController, deleteItemAt index: Int, from source: UIView) {
        guard let a = library.asset(at: index), !a.id.hasPrefix(LocalPending.prefix) else { return }
        // the worker keeps no trash (D30): say so, as the old question did
        confirm(on: viewer, title: String(localized: "Dieses Objekt wird endgültig gelöscht. Dieser Vorgang kann nicht widerrufen werden."),
                action: String(localized: "\(AssetActions.noun([a])) löschen"), source: source) { [app, library] in
            library.remove([a.id])
            AssetActions.deleteForever([a.id], app: app, timeline: library.timeline)
        }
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
    }

    func viewerDidClose(_ viewer: ViewerController) {
        timelineView.setHiddenItem(nil)
        viewer.presentingViewController?.dismiss(animated: false)   // the viewer and whatever it shows
    }
}
