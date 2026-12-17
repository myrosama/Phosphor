import SwiftUI

struct RootView: View {
    @State private var backupConsent = false
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.scenePhase) private var phase
    /// No zoom between the levels then, a crossfade (the flights check it too).
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var app = app
        // K8: the tabs keep their state in a TabView; its bar is hidden for ours (tabs left, search apart on the right)
        TabView(selection: $app.tab) {
            SwiftUI.Tab(value: Tab.library) {
                // Years and Months over the grid underneath (D8); a switch to All moves it to the card's photo (Photos)
                // the Years and Months page, once shown, is kept and faded: tearing it down and building it again in
                // each switch's animation stalled the main thread 33–58 ms (phone profile 2026-12-17)
                ZStack {
                    LibraryScreen().accessibilityHidden(app.scale != .all)
                    // over the grid while neither side of a switch is All: it showed through Months ⇄ Years' crossfade.
                    // A plain fill fades, not the grid (its hundreds of tiles faded as a group cost frames)
                    Color.appBackground.ignoresSafeArea()
                        .opacity(app.scale == .all || app.leavingScale == .all ? 0 : 1)
                        .allowsHitTesting(false)
                    if app.scaleSeen {
                        ForEach([LibraryScale.years, .months], id: \.self) { s in
                            ScalePage(years: s == .years).opacity(app.scale == s ? 1 : 0)
                                // in from slightly larger, as Photos zooms out; the page leaving fades at its size
                                .scaleEffect(reduceMotion || app.scale == s || app.leavingScale == s ? 1 : 1.08)
                                .allowsHitTesting(app.scale == s).accessibilityHidden(app.scale != s)
                        }
                    }
                }.tabContent()
            }
            SwiftUI.Tab(value: Tab.collections) { CollectionsScreen().tabContent() }
            SwiftUI.Tab(value: Tab.search) { SearchScreen().tabContent() }
        }
        // in a safe-area inset the bar rides on the keyboard (the tabs don't inherit it: see `tabContent`)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if app.selecting { SelectionBar().frame(maxWidth: 600).padding(.horizontal, 22) } else { GlassTabBar() }
            }
            .padding(.bottom, GlassTabBar.bottomPadding)
        }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($app.sheet)
        .sheet(isPresented: $app.showSettings) { SettingsScreen() }
        .sheet(isPresented: Binding(get: { backupConsent }, set: { if !$0 { backupConsent = false } })) { BackupConsentView() }
        .task {
            // pictures and video from the core (I5); until its addresses are in, the worker's routes serve
            Task { await CoreBridge.refreshMedia() }
            #if DEBUG
            // before anything else reads pictures, so the timings are its own
            if let spec = ProcessInfo.processInfo.environment["FOTOS_TEST_OPEN_TIMINGS"] { await OpenTimings.run(spec) }
            #endif
            if timeline.buckets.isEmpty { await timeline.showCached() }
            // the phone's photos from the saved list beside the cached cloud ones, before any network: they came only
            // after the server's `me` and a reload, seconds later on mobile data (the operator's recording 2026-12-17)
            LocalPending.shared.timeline = timeline
            LocalPending.shared.refresh(scan: false)
            var reloaded = false
            if let me = try? await ImmichClient.shared.me() {
                app.userID = me.id; app.userName = me.name; reloaded = await timeline.setUser(me.id)
            }
            if !reloaded { await timeline.reload() }
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil, BackupEngine.shared.needsConsent { BackupEngine.shared.consent(true) }
            #endif
            if BackupEngine.shared.needsConsent { backupConsent = true }
            LocalPending.shared.timeline = timeline
            LibraryWatcher.shared.start()
            LocalPending.shared.refresh()
            BackupEngine.shared.runIfDue()
            OfflineSync.shared.timeline = timeline
            OfflineSync.shared.kick()
            SquareFiller.kick()
            // the Years and Months pages built while nothing else happens, so even the first switch only fades
            Task { try? await Task.sleep(for: .seconds(3)); app.scaleSeen = true }
            // D44 on the phone without a tap: `devicectl device process launch … -- -d44.measure YES` (a launch argument,
            // never set by a normal launch); the result goes to the performance log
            if UserDefaults.standard.bool(forKey: "d44.measure") { Task { PerfLog.mark(await ImageEngine.measurePreviews()) } }
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil { BackupEngine.shared.start() }
            if let d = ProcessInfo.processInfo.environment["FOTOS_BACKUP_DEMO"] { BackupEngine.shared.demo(d) }
            #endif
        }
        .onChange(of: app.tab) { app.endSelection(); app.tabsExpanded = false }
        .onChange(of: perfScreen, initial: true) { _, s in PerfLog.setScreen(s) }
        .onChange(of: phase) { _, p in
            // erst nachladen, wenn das Konto feststeht (beim Start erledigt das .task)
            // a listener the phone closed while the app slept reopens on a new port
            if p == .active { Task { await CoreBridge.refreshMedia() } }
            if p == .background { Insights.background() }
            if p == .active, !app.userID.isEmpty {
                LibraryWatcher.shared.start(); LocalPending.shared.refresh()
                BackupEngine.shared.runIfDue(); Task { await timeline.reload(); OfflineSync.shared.kick() }
                SquareFiller.kick()
            }
            // wie Fotos: geschützte Alben sperren sich wieder, sobald die App in den Hintergrund geht
            guard p == .background else { return }
            // the phone may close the listeners and another app take the port: until the next refresh, the worker
            ImmichClient.shared.setMedia(grid: nil, viewer: nil)
            BackupEngine.shared.schedule()
            OfflineSync.shared.stop()
            app.privateUnlocked = false
            if app.viewer?.assets.contains(where: { $0.isHidden || $0.trashedAt != nil }) == true { app.viewer = nil }
        }
        .onChange(of: app.tabsExpanded) { _, open in
            // wie bei Apple klappt die Leiste nach kurzer Zeit wieder zu
            guard open else { return }
            Task { try? await Task.sleep(for: .seconds(6)); withAnimation(.snappy) { app.tabsExpanded = false } }
        }
        .fullScreenCover(item: $app.viewer) { req in
            ViewerView(assets: req.assets, start: req.index)
                // clear: the library stays visible behind the photo while it flies or is dragged down
                .presentationBackground(.clear)
                .preferredColorScheme(.dark)   // Fotos-Ansicht und Editor bleiben auch im hellen Modus dunkel
        }
    }
}

extension RootView {
    /// Für das Leistungsprotokoll: wo man gerade ist.
    /// The tab for the performance log; the library's grid names its own level and the viewer (`PhotoGridController`).
    private var perfScreen: String {
        switch app.tab {
        case .collections: "Sammlungen"
        case .search: "Suche"
        case .library: "Mediathek"
        }
    }
}

private extension View {
    /// A tab's content: no system bar, and room for ours (a TabView does not pass an outer inset to its tabs).
    func tabContent() -> some View {
        toolbarVisibility(.hidden, for: .tabBar).safeAreaPadding(.bottom, GlassTabBar.height)
    }

    /// Während ein Foto darüber gezogen wird, nach 0,6 s zum Tab `to` wechseln (Ablegen selbst passiert nicht hier).
    func springLoaded(to tab: Tab, hovering: Binding<Tab?>) -> some View {
        modifier(SpringLoad(tab: tab, hovering: hovering))
    }
}

private struct SpringLoad: ViewModifier {
    let tab: Tab
    @Binding var hovering: Tab?
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        content
            .background { GeometryReader { g in Color.clear.preference(key: SpringFrames.self, value: [tab: g.frame(in: .global)]) } }
            .onPreferenceChange(SpringFrames.self) { f in SpringLoadWindow.shared.frames.merge(f) { $1 } }
            .background { SpringLoadWindow.Attach() }
            .onAppear {
                SpringLoadWindow.shared.onHover = { t in
                    hovering = t
                    guard let t else { return }
                    Task {
                        try? await Task.sleep(for: .milliseconds(600))
                        guard hovering == t, app.tab != t else { return }
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.snappy) { app.tab = t; app.tabsExpanded = false }
                    }
                }
            }
    }
}

private struct SpringFrames: PreferenceKey {
    static let defaultValue: [Tab: CGRect] = [:]
    static func reduce(value: inout [Tab: CGRect], nextValue: () -> [Tab: CGRect]) { value.merge(nextValue()) { $1 } }
}

/// Ablegeziel am Fenster: UIKit nimmt es nur, wenn unter dem Finger kein anderes Ziel annimmt (Alben bleiben
/// Ziele). Liegt der Finger über einem Tab-Knopf, meldet es den Tab – abgelegt wird hier nie.
@MainActor
final class SpringLoadWindow: NSObject, UIDropInteractionDelegate {
    static let shared = SpringLoadWindow()
    var frames: [Tab: CGRect] = [:]
    var onHover: (Tab?) -> Void = { _ in }
    private weak var window: UIWindow?
    private var current: Tab?

    func attach(to w: UIWindow) {
        guard window !== w else { return }
        window = w
        w.addInteraction(UIDropInteraction(delegate: self))
    }
    private func report(_ t: Tab?) { guard t != current else { return }; current = t; onHover(t) }

    nonisolated func dropInteraction(_ i: UIDropInteraction, canHandle s: UIDropSession) -> Bool { s.localDragSession != nil }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidUpdate s: UIDropSession) -> UIDropProposal {
        // UIDropProposal.init ist im neuen SDK auf den Main Actor beschränkt → hier drinnen erzeugen
        MainActor.assumeIsolated {
            if let w = window {
                let p = s.location(in: w)
                report(frames.first { $0.value.insetBy(dx: -8, dy: -8).contains(p) }?.key)
            }
            return UIDropProposal(operation: .cancel)
        }
    }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidExit s: UIDropSession) { MainActor.assumeIsolated { report(nil) } }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidEnd s: UIDropSession) { MainActor.assumeIsolated { report(nil) } }

    struct Attach: UIViewRepresentable {
        func makeUIView(context: Context) -> V { V() }
        func updateUIView(_ v: V, context: Context) {}
        final class V: UIView {
            override func didMoveToWindow() { super.didMoveToWindow(); if let window { SpringLoadWindow.shared.attach(to: window) } }
        }
    }
}

/// Schwebende Glasleiste unten – in der Mediathek mit Jahre/Monate/Alle, sonst Tabs.
struct BottomBar: View {
    @Environment(AppModel.self) private var app
    @Namespace private var ns
    /// Federnde Tabs wie bei Apple (UITabBar springLoaded): gezogenes Foto kurz über dem Tab halten → Tab wechselt,
    /// so landet ein Foto aus der Mediathek mit einem Finger auf einem Album in den Sammlungen.
    @State private var hovering: Tab?

    var body: some View {
        GlassEffectContainer(spacing: 14) {
            HStack(spacing: 12) {
                if app.tab == .library && !app.tabsExpanded {
                    Button { withAnimation(.snappy) { app.tabsExpanded = true } } label: {
                        Image(systemName: "photo.on.rectangle.angled")
                            .accessibilityLabel(String(localized: "Mediathek"))   // opens the Library/Collections switch
                            .font(.system(size: 22, weight: .medium))
                            .symbolRenderingMode(.multicolor)
                            .foregroundStyle(.blue)
                            .frame(width: 58, height: 58)
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("tab", in: ns)
                    .springLoaded(to: .collections, hovering: $hovering)

                    ScaleSwitcher()
                        .glassEffect(.regular.interactive(), in: .capsule)
                } else {
                    TabSwitcher()
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("tab", in: ns)
                        .springLoaded(to: app.tab == .library ? .collections : .library, hovering: $hovering)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

struct ScaleSwitcher: View {
    @Environment(AppModel.self) private var app
    @Namespace private var sel
    var body: some View {
        HStack(spacing: 0) {
            ForEach(LibraryScale.allCases) { s in
                Button {
                    // wie Apple: „Alle“ erneut antippen springt zum Neuesten ganz unten
                    if s == .all && app.scale == .all { NotificationCenter.default.post(name: .scrollToNewest, object: nil) }
                    app.switchLevel(to: s)
                    if s != .all { Insights.feature(s == .years ? "years" : "months") }
                } label: {
                    Text(L(s.rawValue))
                        .font(.system(size: 17, weight: app.scale == s ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        // Text mit Innenabstand IN der Zelle: so passt das fette „Months“ immer in die Markierung
                        // (vorher füllte der Text die ganze Zelle, die Markierung war 4 pt schmaler – GitHub #44)
                        .padding(.horizontal, 10)
                        // minWidth 0: alle drei gleich breit (GitHub #37)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: min(50, height))
                        .background {
                            if app.scale == s {
                                Capsule().fill(Color.primary.opacity(0.16))
                                    .matchedGeometryEffect(id: "sel", in: sel)
                                    .padding(.vertical, 4).padding(.horizontal, 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
        .frame(height: height)
    }
    var height: CGFloat = 58
}

private struct TabSwitcher: View {
    @Environment(AppModel.self) private var app
    @Namespace private var sel
    var body: some View {
        HStack(spacing: 0) {
            item(.library, "photo.on.rectangle.angled", String(localized: "Mediathek"))
            item(.collections, "square.stack.fill", String(localized: "Sammlungen"))
        }
        .padding(4)
    }

    private func item(_ t: Tab, _ icon: String, _ title: String) -> some View {
        let on = app.tab == t
        return Button { withAnimation(.snappy) { app.tab = t; app.tabsExpanded = false } } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 21, weight: .medium))
                Text(title).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(on ? Color.blue : Color.primary)
            .frame(width: 100, height: 54)
            .background {
                if on { Capsule().fill(Color.primary.opacity(0.14)).matchedGeometryEffect(id: "tabsel", in: sel) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Kleine Glas-Kapsel oben, solange etwas vorbereitet wird (Teilen, Sichern …).
struct BusyBadge: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if let text = app.busy {
            HStack(spacing: 10) {
                ProgressView().tint(.white)
                Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            }
            .padding(.horizontal, 18).frame(height: 44)
            .glassEffect(.regular.tint(.black.opacity(0.45)), in: .capsule)   // auf hellen Fotos lesbar
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}


extension Notification.Name {
    static let scrollToNewest = Notification.Name("scrollToNewest")
}
