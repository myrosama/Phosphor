import Photos

/// Photos on this iPhone, as the cloud's actions treat theirs (D50): share, favourite, hide, delete, through
/// PhotoKit. iOS asks itself before it deletes.
@MainActor
enum PhoneActions {
    /// PhotoKit's objects are immutable snapshots, safe to hand to its change block (not marked `Sendable`).
    private struct Assets: @unchecked Sendable { let list: [PHAsset] }

    private static func assets(_ ids: [String]) -> Assets {
        var list: [PHAsset] = []
        if !ids.isEmpty { PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in list.append(a) } }
        return Assets(list: list)
    }

    /// true: deleted, or nothing to delete. false: the person said no to iOS's question, or it failed.
    static func delete(_ ids: [String]) async -> Bool {
        let found = assets(ids)
        guard !found.list.isEmpty else { return true }
        do {
            try await PHPhotoLibrary.shared().performChanges { @Sendable in PHAssetChangeRequest.deleteAssets(found.list as NSArray) }
            return true
        } catch { return false }
    }

    static func setFavorite(_ ids: [String], _ favorite: Bool) async {
        Insights.feature("favorite")
        let found = assets(ids)
        try? await PHPhotoLibrary.shared().performChanges { @Sendable in for a in found.list { PHAssetChangeRequest(for: a).isFavorite = favorite } }
    }

    static func hide(_ ids: [String]) async {
        Insights.feature("hide")
        let found = assets(ids)
        try? await PHPhotoLibrary.shared().performChanges { @Sendable in for a in found.list { PHAssetChangeRequest(for: a).isHidden = true } }
    }

    /// The photo as Photos would share it (the edited version where there is one) into `dir`; nil if it cannot be
    /// read. PhotoKit downloads one kept in iCloud only.
    static func writeForSharing(_ id: String, into dir: URL) async -> URL? {
        guard let asset = assets([id]).list.first else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let wanted: [PHAssetResourceType] = asset.mediaType == .video ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo]
        guard let resource = wanted.lazy.compactMap({ type in resources.first { $0.type == type } }).first else { return nil }
        let name = safeFilename(resource.originalFilename, fallback: "\(UUID().uuidString).jpg")   // one name inside `dir`, as the cloud path
        var file = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { file = dir.appendingPathComponent("\(UUID().uuidString.prefix(4))-\(name)") }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let target = file
        let ok: Bool = await withCheckedContinuation { c in
            PHAssetResourceManager.default().writeData(for: resource, toFile: target, options: options) { @Sendable error in
                c.resume(returning: error == nil)
            }
        }
        return ok ? file : nil
    }
}
