import Foundation
import UIKit

/// Anonymous usage data (D52, `docs/plan/INSIGHTS.md`), the app's side: it says what happened in the contract's
/// words; the core keeps the lists, the queue and the sending. On by default, with the switch in Settings.
enum Insights {
    static let enabledKey = "insights.enabled"
    /// The operator's central worker (built on the Linux machine, D52).
    // shortcut: nil until the Linux machine names the host; until then events are only queued (at most 500)
    static let endpoint: String? = nil

    @MainActor static func start() {
        guard let core = CoreBridge.core else { return }
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        var sys = utsname(); uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        core.insightsStart(app: "ios", version: version, os: "iOS \(UIDevice.current.systemVersion)", device: model)
        core.insightsSetEnabled(on: enabled)
        core.insightsSetEndpoint(url: endpoint)
        Task.detached(priority: .background) {
            while true {
                try? await Task.sleep(for: .seconds(300))
                _ = await core.insightsFlush()
            }
        }
    }

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey); CoreBridge.core?.insightsSetEnabled(on: newValue) }
    }

    /// The core saves the queue on every event: never on the caller's thread (the main thread, the open path).
    private static let queue = DispatchQueue(label: "insights", qos: .utility)

    /// An event, if its name, screen and code are on the contract's lists (the core drops anything else).
    static func record(_ name: String, screen: String? = nil, code: String? = nil, value: Double? = nil) {
        queue.async { CoreBridge.core?.insightsRecord(name: name, screen: screen, code: code, value: value) }
    }

    static func feature(_ code: String, screen: String? = nil) { record("feature", screen: screen, code: code) }

    /// The app going to the background: the queue to disk, and one batch out.
    static func background() {
        guard let core = CoreBridge.core else { return }
        queue.async { core.insightsPersist() }
        Task.detached(priority: .background) { _ = await core.insightsFlush() }
    }

    /// `PerfLog`'s screen names in the contract's words; nil for names it has none for.
    static func screen(_ label: String) -> String? {
        switch label {
        case "Einzelansicht": return "viewer"
        case "Sammlungen": return "collections"
        case "Suche": return "search"
        default:
            let words = label.split(separator: " ")
            guard words.count == 3, words[0] == "Mediathek", let n = Int(words[1]) else { return nil }
            return "library.\(n)"
        }
    }
}
