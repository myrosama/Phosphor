import Photos
import SwiftUI

/// Einstellungen und Fortschritt des iPhone-Backups (aus dem Konto-Menü in „Sammlungen“).
struct BackupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var engine = BackupEngine.shared
    @State private var measured: String?
    @State private var measuring = false

    var body: some View {
        @Bindable var engine = engine
        NavigationStack {
            List {
                Section { BackupProgressCard(engine: engine) }
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: icon).font(.system(size: 28, weight: .semibold)).foregroundStyle(tint)
                            .frame(width: 40)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title).font(.headline)
                            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    if engine.running, engine.total > 0 {
                        ProgressView(value: Double(engine.finished), total: Double(engine.total))
                        if !engine.current.isEmpty { Text(engine.current).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    if let hold = engine.hold, !engine.running {
                        // D54: the phone's reason to wait; "Back up now" goes ahead anyway, but never in heat or offline
                        Label(hold.line, systemImage: hold.symbol).font(.footnote).foregroundStyle(.secondary)
                        if hold.yields {
                            Button(String(localized: "Back up now")) { engine.backUpNow() }.disabled(!engine.enabled)
                        }
                    } else if engine.paused, let until = engine.pausedUntil {
                        // wie iCloud-Fotos: Pausieren gilt einen Tag, auch für das Backup in der Nacht
                        Text(String(localized: "Pausiert bis \(until.formatted(date: .omitted, time: .shortened)) morgen"))
                            .font(.footnote).foregroundStyle(.secondary)
                        Button(String(localized: "Fortsetzen")) { engine.resume() }.disabled(!engine.enabled)
                    } else if engine.running {
                        Button(String(localized: "Für einen Tag pausieren")) { engine.pause() }
                    } else {
                        Button(String(localized: "Jetzt sichern")) { engine.start() }.disabled(!engine.enabled)
                    }
                }
                Section {
                    Toggle(String(localized: "Fotos sichern"), isOn: $engine.enabled)
                    Toggle(String(localized: "Nur im WLAN"), isOn: $engine.wifiOnly)
                } footer: {
                    Text("New photos and videos are backed up in the background while the iPhone charges at night, and whenever you open the app. Nothing is deleted from your iPhone.")
                }
                Section {
                    Toggle(String(localized: "Ältere Fotos sind schon auf dem Server"), isOn: Binding(
                        get: { engine.importCutoff != nil },
                        set: { engine.importCutoff = $0 ? Calendar.current.startOfDay(for: .now) : nil }))
                    if let cutoff = engine.importCutoff {
                        DatePicker(String(localized: "Übernommen bis"), selection: Binding(get: { cutoff }, set: { engine.importCutoff = $0 }),
                                   in: ...Date.now, displayedComponents: .date)
                        Toggle(String(localized: "Ganze Mediathek prüfen"), isOn: $engine.fullLibrary)
                    }
                } footer: {
                    if let cutoff = engine.importCutoff {
                        Text(String(localized: "Alles vor dem \(cutoff.formatted(.dateTime.day().month(.wide).year().locale(.autoupdatingCurrent))) ist schon aus iCloud übernommen. Eingeschaltet prüft die App auch ältere Fotos – aber nur die, die auf dem iPhone liegen, ohne sie aus iCloud zu laden."))
                    } else {
                        Text(String(localized: "Die App sichert die ganze Mediathek, auch Fotos, die nur in iCloud liegen (sie werden dafür geladen). Hast du ältere Fotos schon anders auf den Server gebracht, z. B. mit icloudpd, schalte das ein: Dann sichert die App nur, was danach dazukommt."))
                    }
                }
                OfflineSection()
                Section {
                    ShareLink(item: PerfLog.url, preview: SharePreview("Leistungsprotokoll")) {
                        Label(String(localized: "Leistungsprotokoll teilen"), systemImage: "waveform.path.ecg")
                    }
                    Button(String(localized: "Protokoll leeren"), role: .destructive) { PerfLog.clear() }
                    // K5b: v2 backups stay off until switched on on purpose (Gate 2, then D42)
                    Toggle(isOn: $engine.v2Enabled) { Text(verbatim: "Back up in the new format (v2)") }
                    // D44: the preview size, measured once on the phone (2,048 vs 2,560 px); goes into the log too
                    Button {
                        measuring = true
                        Task {
                            let line = await ImageEngine.measurePreviews()
                            PerfLog.mark(line); measured = line; measuring = false
                        }
                    } label: { Text(verbatim: measuring ? "Measuring previews…" : "Measure previews (D44)") }
                        .disabled(measuring)
                    if let measured { Text(verbatim: measured).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text(String(localized: "Leistung")) } footer: {
                    Text(String(localized: "Die App merkt sich, wann sie hängt oder beim Scrollen ruckelt – ohne Fotos oder Namen. Schick das Protokoll, wenn etwas langsam ist."))
                }
                if !engine.problems.isEmpty {
                    Section(String(localized: "Nicht gesichert (\(engine.problems.count))")) {
                        ForEach(engine.problems.prefix(50), id: \.self) { Text($0).font(.footnote) }
                    }
                }
                // installierte Version, zum Vergleich mit dem neuesten Release (GitHub-Issue #12)
                Section {} footer: { Text(verbatim: "Phosphor Photos \(AppInfo.version)").frame(maxWidth: .infinity) }
            }
            .navigationTitle(String(localized: "Backup & Offline"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Fertig")) { dismiss() } } }
            .onChange(of: engine.enabled) { engine.schedule() }
        }
    }

    private var icon: String {
        if engine.paused { return "pause.circle" }
        return switch engine.phase {
        case .failed: "exclamationmark.icloud"
        case .scanning, .uploading: "arrow.triangle.2.circlepath.icloud"
        default: engine.enabled ? "checkmark.icloud" : "icloud.slash"
        }
    }
    private var tint: Color {
        if engine.paused { return .secondary }
        if case .failed = engine.phase { return .orange }
        return engine.enabled ? .blue : .secondary
    }
    private var title: String {
        if engine.paused { return String(localized: "Backup pausiert") }
        return switch engine.phase {
        case .scanning: String(localized: "Mediathek wird geprüft …")
        case .uploading: String(localized: "\(engine.finished.formatted()) von \(engine.total.formatted()) gesichert")
        case .failed(let m): m
        default: engine.enabled ? String(localized: "Backup ist aktiv") : String(localized: "Backup ist aus")
        }
    }
    private var subtitle: String {
        var parts: [String] = []
        if engine.uploaded > 0 { parts.append(String(localized: "\(engine.uploaded) hochgeladen")) }
        if engine.duplicates > 0 { parts.append(String(localized: "\(engine.duplicates) schon da")) }
        if engine.failed > 0 { parts.append(String(localized: "\(engine.failed) fehlgeschlagen")) }
        if parts.isEmpty, let l = engine.lastRun { parts.append(String(localized: "Zuletzt \(l.formatted(.relative(presentation: .named).locale(.autoupdatingCurrent)))")) }
        if parts.isEmpty { parts.append(String(localized: "Noch nicht gelaufen")) }
        return parts.joined(separator: " · ")
    }
}


/// Vorschauen dauerhaft auf dem iPhone (Mediathek ohne Internet durchblättern).
private struct OfflineSection: View {
    @State private var sync = OfflineSync.shared
    @State private var confirmClear = false

    var body: some View {
        @Bindable var sync = sync
        Section {
            Toggle(String(localized: "Vorschauen auf dem iPhone speichern"), isOn: $sync.enabled)
            row(String(localized: "Kleine Vorschauen"), sync.thumbs, sync.thumbBytes)
            row(String(localized: "Große Vorschauen"), sync.previews, sync.previewBytes)
            Picker(String(localized: "Große Vorschauen höchstens"), selection: $sync.previewLimitGB) {
                Text(String(localized: "Keine")).tag(-1)
                Text("2 GB").tag(2); Text("10 GB").tag(10); Text("30 GB").tag(30); Text(String(localized: "Alle")).tag(0)
            }
            if sync.running {
                HStack { ProgressView(); Text(String(localized: "\(sync.note) werden geladen …")).foregroundStyle(.secondary) }
            } else if !sync.note.isEmpty {
                Text(sync.note).foregroundStyle(.orange)
            }
            Button(String(localized: "Offline-Speicher leeren"), role: .destructive) { confirmClear = true }
        } header: { Text(String(localized: "Ohne Internet")) } footer: {
            Text(String(localized: "Ohne Verbindung zum Server siehst du alle Fotos als Vorschau; Videos und Originale brauchen den Server. Kleine Vorschauen sind für das Raster, große für die Einzelansicht. Geladen wird nur im WLAN, und das iPhone behält mindestens 10 GB frei."))
        }
        .confirmationDialog(String(localized: "Gespeicherte Vorschauen löschen?"), isPresented: $confirmClear, titleVisibility: .visible) {
            Button(String(localized: "Löschen"), role: .destructive) { sync.stop(); OfflineStore.shared.clear(); sync.refreshStats() }
        } message: { Text(String(localized: "Auf dem Server bleibt alles. Die Vorschauen werden danach im WLAN neu geladen.")) }
        .task {
            while !Task.isCancelled { sync.refreshStats(); try? await Task.sleep(for: .seconds(2)) }
        }
    }

    private func row(_ title: String, _ n: Int, _ bytes: Int) -> some View {
        LabeledContent(title) {
            Text(String(localized: "\(n.formatted()) von \(sync.total.formatted()) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"))
                .monospacedDigit()
        }
    }
}


/// D49: how much of this iPhone is backed up, and how the current run goes (speed and time left, measured here over
/// the last few minutes). The operator during D42: the backup "gives 0 info about the status".
private struct BackupProgressCard: View {
    let engine: BackupEngine
    @Environment(TimelineStore.self) private var timeline
    @State private var onPhone: Int?
    /// Phone photos whose cloud copy is in the library: the engine's own record outlives a delete (D48 fails closed).
    @State private var done = 0
    @State private var samples: [(at: Date, done: Int)] = []

    var body: some View {
        let share = onPhone.map { $0 > 0 ? min(Double(done) / Double($0), 1) : 0 } ?? 0
        HStack(spacing: 18) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 9)
                Circle().trim(from: 0, to: share).stroke(Color.accentColor.gradient, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(share.formatted(.percent.precision(.fractionLength(0)))).font(.headline.monospacedDigit())
            }
            .frame(width: 72, height: 72)
            .animation(.snappy, value: share)
            VStack(alignment: .leading, spacing: 4) {
                if let onPhone {
                    Text("\(done.formatted()) of \(onPhone.formatted()) backed up").font(.headline).contentTransition(.numericText())
                }
                if engine.running, engine.total > 0 {
                    Text(runLine).font(.subheadline).foregroundStyle(.secondary).contentTransition(.numericText())
                    if let b = engine.sendingBytes, b.total > 0 {
                        // the batch on its way, byte by byte (a long video's batch moves, it does not freeze)
                        ProgressView(value: Double(b.sent), total: Double(b.total)).tint(.accentColor)
                        Text(sendingLine(b)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                    } else {
                        Text("Getting the next photos ready (from iCloud when they are not on this iPhone)…")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if engine.goesOnInBackground {
                        Label("Goes on when you leave the app: iOS shows its progress.", systemImage: "checkmark.circle")
                            .font(.footnote).foregroundStyle(.green)
                    } else {
                        Text("Keep the app open: the backup pauses when you leave it.").font(.footnote).foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .task {
            // the phone's own count, read again now and then (photos come and go)
            while !Task.isCancelled {
                onPhone = await Task.detached(priority: .utility) { Self.photosOnPhone() }.value
                let shown = timeline.gridIndex
                done = engine.backedUp.values.reduce(0) { n, e in
                    n + (shown[e.remote] != nil || e.edited.map { shown[$0] != nil } == true ? 1 : 0)
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task {
            while !Task.isCancelled {
                let now = Date()
                samples = (samples + [(now, engine.finished)]).filter { now.timeIntervalSince($0.at) < 300 }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// "Sending 120 MB of 450 MB · 2.1 MB/s"
    private func sendingLine(_ b: (sent: UInt64, total: UInt64)) -> String {
        let f: (UInt64) -> String = { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) }
        let line = String(localized: "Sending \(f(b.sent)) of \(f(b.total))")
        return engine.speed > 0 ? "\(line) · \(f(UInt64(engine.speed)))/s" : line
    }

    /// "12 of 5,646 this run · 14 a minute · about 6 h left", from the last five minutes.
    private var runLine: String {
        var parts = [String(localized: "\(engine.finished.formatted()) of \(engine.total.formatted()) this run")]
        if let first = samples.first, let last = samples.last, last.at.timeIntervalSince(first.at) >= 30, last.done > first.done {
            let perMinute = Double(last.done - first.done) / (last.at.timeIntervalSince(first.at) / 60)
            parts.append(String(localized: "\(Int(perMinute.rounded()).formatted()) a minute"))
            let left = Double(engine.total - engine.finished) / perMinute * 60
            let f = DateComponentsFormatter(); f.allowedUnits = left >= 3600 ? [.day, .hour] : [.minute]; f.unitsStyle = .abbreviated
            if let text = f.string(from: left) { parts.append(String(localized: "about \(text) left")) }
        }
        return parts.joined(separator: " · ")
    }

    nonisolated private static func photosOnPhone() -> Int {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        return PHAsset.fetchAssets(with: o).count
    }
}
