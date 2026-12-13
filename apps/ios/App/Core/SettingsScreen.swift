import SwiftUI

/// Settings (K8): the account, backup with D46's daily limit, appearance, about, sign out.
struct SettingsScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.dismiss) private var dismiss
    @State private var engine = BackupEngine.shared
    @State private var confirmSignOut = false
    @State private var showBackup = false
    @AppStorage(CoreMediaLibrary.originalsOnMobileData) private var originalsOnMobile = true
    @AppStorage(Insights.enabledKey) private var shareUsage = true

    var body: some View {
        @Bindable var app = app
        @Bindable var engine = engine
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        Text(String(app.userName.prefix(1)).uppercased()).font(.title2.weight(.semibold)).foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing), in: .circle)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.userName.isEmpty ? String(localized: "Account") : app.userName).font(.title3.weight(.semibold))
                            Text("\(timeline.totalCount.formatted()) Objekte auf deinem Server").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section {
                    Button { showBackup = true } label: {
                        LabeledContent { Text(backupState).foregroundStyle(.secondary) } label: {
                            Label("Backup", systemImage: "arrow.triangle.2.circlepath.icloud")
                        }
                    }
                    .foregroundStyle(.primary)
                    Toggle(isOn: $engine.enabled) { Label("Fotos sichern", systemImage: "icloud.and.arrow.up") }
                    Toggle(isOn: $engine.wifiOnly) { Label("Nur im WLAN", systemImage: "wifi") }
                    // the core applies the limit to v2 backups only (D46); v1 sends as before
                    if engine.v2Enabled { DailyLimit() }
                } header: { Text("Backup") }

                Section {
                    Toggle(isOn: $originalsOnMobile) { Label("Download originals on mobile data", systemImage: "antenna.radiowaves.left.and.right") }
                } header: { Text("Viewing") } footer: {
                    Text("A photo's original loads a moment after it opens, on mobile data too, as before. Turn this off to load originals on mobile data only when you zoom in.")
                }

                Section {
                    Picker(selection: $app.theme) {
                        ForEach(AppTheme.allCases) { t in Label(t.title, systemImage: t.icon).tag(t) }
                    } label: {
                        Label(String(localized: "Erscheinungsbild", table: "Theme"), systemImage: "paintbrush")
                    }
                }

                Section {
                    LabeledContent { Text(verbatim: AppInfo.version) } label: { Label("Version", systemImage: "info.circle") }
                    ShareLink(item: PerfLog.url, preview: SharePreview("Leistungsprotokoll")) {
                        Label("Leistungsprotokoll teilen", systemImage: "waveform.path.ecg")
                    }
                } footer: {
                    Text("Die App merkt sich, wann sie hängt oder beim Scrollen ruckelt – ohne Fotos oder Namen. Schick das Protokoll, wenn etwas langsam ist.")
                }

                Section {
                    Toggle(isOn: $shareUsage) { Label("Share anonymous usage data", systemImage: "chart.bar.xaxis") }
                        .onChange(of: shareUsage) { _, on in Insights.enabled = on }
                } footer: {
                    Text("Errors, hangs, speed and which features are used, to find problems. Never photos, names, places or your account.")
                }

                Section {
                    Button("Abmelden", role: .destructive) { confirmSignOut = true }
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle(String(localized: "Einstellungen", table: "Theme"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { dismiss() }
                }
            }
            .confirmationDialog("Abmelden", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Abmelden", role: .destructive) { dismiss(); app.signOut(timeline) }
                Button("Abbrechen", role: .cancel) {}
            }
            .sheet(isPresented: $showBackup) { BackupView() }
        }
    }

    private var backupState: String {
        if !engine.enabled { return String(localized: "Off") }
        switch engine.phase {
        case .uploading: return String(localized: "\(engine.finished.formatted()) of \(engine.total.formatted())")
        case .failed: return String(localized: "Problem")
        default: return engine.paused ? String(localized: "Paused") : String(localized: "On")
        }
    }
}

/// D46: an optional daily limit on backed-up photos, with the core's estimate of what it costs the account's free daily
/// database writes (green fits, yellow is tight, red runs out and the library stops until 00:00 UTC).
private struct DailyLimit: View {
    @AppStorage("backup.dailyCap") private var cap: Int?
    private static let choices = [100, 250, 500, 1_000, 2_000, 4_000, 8_000, 10_000, 12_000, 20_000]

    var body: some View {
        Toggle(isOn: Binding(get: { cap != nil }, set: { cap = $0 ? 500 : nil })) {
            Label("Daily limit", systemImage: "gauge.with.dots.needle.33percent")
        }
        if let cap {
            Picker(selection: Binding(get: { cap }, set: { self.cap = $0 })) {
                ForEach(Self.choices, id: \.self) { n in Text("\(n.formatted()) photos").tag(n) }
            } label: { Text("Photos a day") }
            estimate(UInt32(cap))
        }
    }

    private func estimate(_ photos: UInt32) -> some View {
        let e = backupEstimate(photosPerDay: photos)
        let color: Color = switch e.band { case .green: .green; case .yellow: .yellow; case .red: .red }
        let share = min(Double(e.writes) / Double(max(e.limit, 1)), 1)
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(color.gradient).frame(width: max(8, g.size.width * share))
                }
            }
            .frame(height: 8)
            .animation(.snappy, value: share)
            Text("\(Int(photos).formatted()) photos ≈ \(Int(e.writes).formatted()) of \(Int(e.limit).formatted()) daily writes")
                .font(.footnote).foregroundStyle(.secondary)
            if e.band == .red {
                Text("Past the free limit: once it is reached, your library stops working until 00:00 UTC.")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
