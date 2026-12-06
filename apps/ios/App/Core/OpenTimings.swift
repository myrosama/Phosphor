#if DEBUG
import Foundation
import AVFoundation

/// Debug: how fast pictures and videos open, through the addresses the grid and the viewer use (K5b, v1 against v2).
/// `FOTOS_TEST_OPEN_TIMINGS="photo:<id>,video:<id>,…"` at launch; one line per item in the performance log.
enum OpenTimings {
    static func run(_ spec: String) async {
        await CoreBridge.refreshMedia()
        for item in spec.split(separator: ",") {
            let parts = item.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let line = parts[0] == "video" ? await video(parts[1]) : await photo(parts[1])
            PerfLog.mark("open \(parts[0]) \(parts[1].prefix(8)): \(line)")
        }
        PerfLog.mark("open timings done")
    }

    /// Thumbnail and preview, each twice: cold (from Telegram), then warm (the core's disk cache).
    private static func photo(_ id: String) async -> String {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil   // only the core's own cache may answer the second time
        let session = URLSession(configuration: config)
        var out: [String] = []
        for size in [ImmichClient.Size.thumbnail, .preview] {
            var runs: [String] = []
            for _ in 0..<2 {
                guard let url = ImmichClient.shared.thumbnailURL(id, size) else { runs.append("no address"); break }
                let t = Date()
                do {
                    let (data, response) = try await session.data(from: url)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    runs.append(String(format: "%d KB %.0f ms%@", data.count / 1024, Date().timeIntervalSince(t) * 1000,
                                       status == 200 ? "" : " (\(status))"))
                } catch { runs.append("failed: \(error.localizedDescription)") }
            }
            out.append("\(size.rawValue) " + runs.joined(separator: " / "))
        }
        return out.joined(separator: "; ")
    }

    /// Ready to play, playing, then a seek to the middle and playing again (the range reads).
    @MainActor private static func video(_ id: String) async -> String {
        guard let url = ImmichClient.shared.videoURL(id) else { return "no address" }
        let source = CoreBridge.videoFromCore(id) ? "core (v2)" : "worker (v1)"
        let item = AVPlayerItem(asset: ImmichClient.shared.avAsset(url))
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause() }
        let start = Date()
        var ready: TimeInterval?
        /// Seconds until it plays past `after`, nil after 30 s or a failure.
        func playing(past after: Double, since t: Date) async -> TimeInterval? {
            while Date().timeIntervalSince(t) < 30, item.status != .failed {
                if ready == nil, item.status == .readyToPlay { ready = Date().timeIntervalSince(start) }
                if player.timeControlStatus == .playing, item.currentTime().seconds > after + 0.1 { return Date().timeIntervalSince(t) }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }
        player.play()
        guard let first = await playing(past: 0, since: start) else {
            return "\(source): not playing (\(item.error?.localizedDescription ?? "status \(item.status.rawValue)"))"
        }
        let middle = item.duration.seconds.isFinite ? item.duration.seconds / 2 : 10
        let t = Date()
        await player.seek(to: CMTime(seconds: middle, preferredTimescale: 600))
        player.play()
        let seek = await playing(past: middle, since: t)
        return String(format: "%@: ready %.0f ms, playing %.0f ms, seek to %.0f s playing again %@", source,
                      (ready ?? first) * 1000, first * 1000, middle, seek.map { String(format: "%.0f ms", $0 * 1000) } ?? "never")
    }
}
#endif
