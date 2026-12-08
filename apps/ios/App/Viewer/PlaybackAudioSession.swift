import AVFoundation

/// Video mit Ton auch bei Stummschalter wie Apple Fotos (Kategorie „Wiedergabe“); stumme Vorschauen im Raster
/// rufen das nie auf. Nach dem Ende wieder freigeben, damit Musik anderer Apps weiterläuft.
/// Idee aus dem Fork vands2013/HomeRoll (PlaybackAudioSession).
@MainActor enum PlaybackAudioSession {
    private static var active = false
    /// `setActive` blocks while iOS rearranges audio (seconds, when other apps must stop or resume): never on the main
    /// thread. The viewer calls this mid-swipe, and froze there for up to 6 s (W5, W11). One queue keeps the order.
    private static let queue = DispatchQueue(label: "uz.daemonclient.photos.audio-session", qos: .userInitiated)

    static func activate() {
        guard !active else { return }
        active = true
        queue.async {
            let start = Date()
            let s = AVAudioSession.sharedInstance()
            try? s.setCategory(.playback, mode: .moviePlayback)
            try? s.setActive(true)
            PerfLog.slow("audio session on", since: start)
        }
    }

    static func release() {
        guard active else { return }
        active = false
        queue.async {
            let start = Date()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            PerfLog.slow("audio session off", since: start)
        }
    }
}
