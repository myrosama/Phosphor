import AVFoundation

/// The moment of a Live Photo's clip that is its still: the camera marks it in the clip's timed metadata. Photos' hint
/// on arrival plays the ~0.45 s before it and ends on it, so the motion settles into the photo with no jump.
enum LiveStill {
    static let identifier = "mdta/com.apple.quicktime.still-image-time"

    /// Nil when the clip has no mark or can't be read here (a streamed cloud clip): the caller takes the middle.
    static func time(of asset: AVAsset) async -> CMTime? {
        // a streamed clip is never read through: AVAssetReader would fetch it across the network (Gate 3)
        guard (asset as? AVURLAsset)?.url.isFileURL == true, let tracks = try? await asset.loadTracks(withMediaType: .metadata) else { return nil }
        for track in tracks {
            guard let formats = try? await track.load(.formatDescriptions),
                  formats.contains(where: { (CMMetadataFormatDescriptionGetIdentifiers($0) as? [String])?.contains(identifier) == true }),
                  let reader = try? AVAssetReader(asset: asset) else { continue }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
            guard reader.canAdd(output) else { continue }
            reader.add(output)
            guard reader.startReading() else { continue }
            defer { reader.cancelReading() }
            while !Task.isCancelled, let group = adaptor.nextTimedMetadataGroup() {
                if group.items.contains(where: { $0.identifier?.rawValue == identifier }) { return group.timeRange.start }
            }
        }
        return nil
    }
}
