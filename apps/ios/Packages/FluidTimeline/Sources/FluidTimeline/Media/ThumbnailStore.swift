#if canImport(UIKit)
import UIKit

/// Keeps decoded thumbnails in memory, in a handful of sizes.
///
/// When a level needs a size that is not loaded yet, the best smaller (or larger) version
/// already in memory stands in until the right one arrives. That is what keeps a fast zoom
/// from ever flashing empty tiles.
@MainActor
final class ThumbnailStore {
    /// Pixel sizes we cache, smallest first.
    static let tiers = [96, 192, 320, 480, 800, 1400]

    private let cache = NSCache<NSString, Entry>()
    private final class Entry {
        let image: CGImage
        let isFinal: Bool
        init(_ image: CGImage, _ isFinal: Bool) { self.image = image; self.isFinal = isFinal }
    }

    init() {
        cache.totalCostLimit = 220 * 1024 * 1024
        NotificationCenter.default.addObserver(
            self, selector: #selector(purge), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    @objc private func purge() { cache.removeAllObjects() }

    func removeAll() { cache.removeAllObjects() }

    static func tier(forPixels pixels: CGFloat) -> Int {
        // Allow a little upscaling so one point of rounding does not double the memory used.
        tiers.first { CGFloat($0) >= pixels * 0.9 } ?? tiers[tiers.count - 1]
    }

    /// The best image on hand for a tier, and whether it is exactly what was asked for.
    func bestImage(for id: String, tier: Int) -> (image: CGImage, isExact: Bool)? {
        if let entry = entry(id, tier) { return (entry.image, entry.isFinal) }
        let smaller = Self.tiers.filter { $0 < tier }.reversed()
        let larger = Self.tiers.filter { $0 > tier }
        for candidate in Array(larger) + Array(smaller) {
            if let entry = entry(id, candidate) { return (entry.image, false) }
        }
        return nil
    }

    func store(_ image: CGImage, isFinal: Bool, for id: String, tier: Int) {
        // Never let a low-quality placeholder displace the real thing.
        if !isFinal, entry(id, tier)?.isFinal == true { return }
        cache.setObject(Entry(image, isFinal), forKey: key(id, tier), cost: image.bytesPerRow * image.height)
    }

    private func entry(_ id: String, _ tier: Int) -> Entry? { cache.object(forKey: key(id, tier)) }
    private func key(_ id: String, _ tier: Int) -> NSString { "\(tier)/\(id)" as NSString }
}
#endif
