import Foundation
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import CoreGraphics
import Photos

/// The pictures a v2 backup sends with each original (K5b.4): a preview, a thumbnail and a micro as JPEG, oriented,
/// and the ThumbHash, which the core computes so every app gets the same one. Under v2 the worker never sees a
/// picture, so the phone makes all of them.
enum ImageEngine {
    struct Pictures {
        let preview: Data
        let thumbnail: Data
        let micro: Data
        let thumbhash: String?
    }

    enum Failure: Error { case unreadable }

    /// D44: the preview's longest side, decided 2026-12-06 from the phone's measurement (727 KB mean, against 1,111 KB at
    /// 2,560 px; zooming loads the original).
    static let previewSide = 2048
    static let thumbnailSide = 360
    static let microSide = 64

    /// From a photo's original file: ImageIO's thumbnails, oriented, never enlarged.
    static func pictures(photoAt url: URL) throws -> Pictures {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw Failure.unreadable }
        return try pictures { side in scaled(src, side) }
    }

    /// From a video's file: the frame at 1 s (the nearest one for a shorter video), oriented.
    static func pictures(videoAt url: URL) async throws -> Pictures {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: previewSide, height: previewSide)
        gen.requestedTimeToleranceBefore = .positiveInfinity
        gen.requestedTimeToleranceAfter = .positiveInfinity
        let (frame, _) = try await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600))
        return try pictures { side in resized(frame, side) }
    }

    private static func pictures(_ make: (Int) -> CGImage?) throws -> Pictures {
        guard let p = make(previewSide), let preview = jpeg(p, quality: 0.8),
              let t = make(thumbnailSide), let thumbnail = jpeg(t, quality: 0.7),
              let m = make(microSide), let micro = jpeg(m, quality: 0.6) else { throw Failure.unreadable }
        return Pictures(preview: preview, thumbnail: thumbnail, micro: micro, thumbhash: hash(of: t))
    }

    static func scaled(_ src: CGImageSource, _ side: Int) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// `image` with its longest side at most `side` px, drawn in sRGB.
    static func resized(_ image: CGImage, _ side: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > side else { return image }
        let scale = Double(side) / Double(longest)
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }

    /// The ThumbHash of a picture, from at most 100 × 100 of its pixels (the core's encoder).
    static func hash(of image: CGImage) -> String? {
        guard let small = resized(image, 100) else { return nil }
        let (w, h) = (small.width, small.height)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? thumbhash(width: UInt32(w), height: UInt32(h), rgba: Data(rgba)) : nil
    }

    /// A photo's EXIF in the worker's shape, and its capture wall clock and zone, read from the original.
    struct Capture {
        var exifJSON: String?
        /// "2026-11-30T15:00:00", the photo's own wall clock.
        var dateTimeOriginal: String?
        /// "UTC", "UTC+5", "UTC-3:30".
        var timeZone: String?
    }

    static func capture(photoAt url: URL) -> Capture {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return Capture() }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        var out: [String: Any] = [:]
        out["make"] = tiff[kCGImagePropertyTIFFMake] as? String
        out["model"] = tiff[kCGImagePropertyTIFFModel] as? String
        out["lensModel"] = exif[kCGImagePropertyExifLensModel] as? String
        out["fNumber"] = exif[kCGImagePropertyExifFNumber] as? Double
        out["focalLength"] = exif[kCGImagePropertyExifFocalLength] as? Double
        out["iso"] = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
        // a file can say anything: 1e-300 s overflowed Int and trapped the backup (the panel's check, D6)
        out["exposureTime"] = (exif[kCGImagePropertyExifExposureTime] as? Double).flatMap(CoreMediaLibrary.shutter)
        if let o = p[kCGImagePropertyOrientation] as? Int { out["orientation"] = String(o) }
        let json = (try? JSONSerialization.data(withJSONObject: out.compactMapValues { $0 })).flatMap { String(data: $0, encoding: .utf8) }
        let wall = (exif[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap(isoWall)
        let zone = (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String).flatMap(utcZone)
        return Capture(exifJSON: json, dateTimeOriginal: wall, timeZone: zone)
    }

    /// The phone's own wall clock and zone at `date` (videos, screenshots: no EXIF time).
    static func capture(at date: Date) -> Capture {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let seconds = TimeZone.current.secondsFromGMT(for: date)
        return Capture(exifJSON: nil, dateTimeOriginal: f.string(from: date), timeZone: utcZone(seconds: seconds))
    }

    /// "2026:11:30 15:00:00" → "2026-11-30T15:00:00".
    static func isoWall(_ exif: String) -> String? {
        let parts = exif.split(separator: " ")
        guard parts.count == 2, parts[0].count == 10 else { return nil }
        return parts[0].replacingOccurrences(of: ":", with: "-") + "T" + parts[1]
    }

    /// "+05:00" → "UTC+5", "-03:30" → "UTC-3:30", "+00:00" → "UTC".
    static func utcZone(_ offset: String) -> String? {
        let sign: Int
        switch offset.first { case "+": sign = 1; case "-": sign = -1; default: return nil }
        let hm = offset.dropFirst().split(separator: ":")
        guard hm.count == 2, let h = Int(hm[0]), let m = Int(hm[1]) else { return nil }
        return utcZone(seconds: sign * (h * 3600 + m * 60))
    }

    static func utcZone(seconds: Int) -> String {
        if seconds == 0 { return "UTC" }
        let a = abs(seconds), h = a / 3600, m = (a % 3600) / 60
        return "UTC" + (seconds < 0 ? "-" : "+") + String(h) + (m > 0 ? String(format: ":%02d", m) : "")
    }

    /// D44's measurement, run once on the phone: the newest `count` photos' previews at 2,048 and 2,560 px, their
    /// sizes and the time to make them. A line for the log.
    static func measurePreviews(count: Int = 50) async -> String {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = count
        let assets = PHAsset.fetchAssets(with: .image, options: opts)
        var sizes: [Int: [Int]] = [2048: [], 2560: []], times: [Int: Double] = [2048: 0, 2560: 0]
        for i in 0..<assets.count {
            let a = assets.object(at: i)
            let data: Data? = await withCheckedContinuation { c in
                let o = PHImageRequestOptions(); o.isNetworkAccessAllowed = false; o.deliveryMode = .highQualityFormat
                PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { d, _, _, _ in c.resume(returning: d) }
            }
            guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil) else { continue }
            for side in [2048, 2560] {
                let start = CFAbsoluteTimeGetCurrent()
                if let img = scaled(src, side), let jpg = jpeg(img, quality: 0.8) {
                    sizes[side, default: []].append(jpg.count)
                    times[side, default: 0] += CFAbsoluteTimeGetCurrent() - start
                }
            }
        }
        func line(_ side: Int) -> String {
            let s = (sizes[side] ?? []).sorted()
            guard !s.isEmpty else { return "\(side) px: no photos" }
            let median = s[s.count / 2], mean = s.reduce(0, +) / s.count
            return "\(side) px: \(s.count) photos, median \(median / 1024) KB, mean \(mean / 1024) KB, "
                + String(format: "%.0f ms each", (times[side] ?? 0) / Double(s.count) * 1000)
        }
        return "D44 previews — " + line(2048) + "; " + line(2560)
    }
}
