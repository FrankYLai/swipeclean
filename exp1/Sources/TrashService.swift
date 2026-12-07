import Photos

/// The ONLY place that deletes anything. Takes no asset parameters from callers.
/// Trashes only assets that are (b) inside the album titled "SwipeClean-Test" AND
/// (c) in the set of identifiers recorded when the test factory created them.
/// Deleted items go to Recently Deleted (recoverable).
enum TrashService {
    private static let albumTitle = "SwipeClean-Test"
    private static let defaultsKey = "SwipeCleanTestAssetIDs"

    /// Returns number of assets trashed. Throws the PhotoKit error (e.g. user tapped Don't Allow).
    static func trashTestItems() async throws -> Int {
        try await trashTestItems(markedIDs: Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []))
    }

    /// Trashes only markedIDs ∩ (assets in album "SwipeClean-Test") ∩ (recorded IDs).
    static func trashTestItems(markedIDs: Set<String>) async throws -> Int {
        if markedIDs.isEmpty { return 0 }
        // (c) recorded IDs
        let recorded = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        if recorded.isEmpty { return 0 }

        // (a) the album, by exact title
        let albumOpts = PHFetchOptions()
        albumOpts.predicate = NSPredicate(format: "title = %@", albumTitle)
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: albumOpts)
        guard let album = albums.firstObject, album.localizedTitle == albumTitle else { return 0 }

        // (b) assets inside that album only, intersected with (c)
        let inAlbum = PHAsset.fetchAssets(in: album, options: nil)
        var toTrash: [PHAsset] = []
        inAlbum.enumerateObjects { asset, _, _ in
            if recorded.contains(asset.localIdentifier) && markedIDs.contains(asset.localIdentifier) { toTrash.append(asset) }
        }
        if toTrash.isEmpty { return 0 }

        let list = toTrash
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(list as NSArray)
        }
        return list.count
    }
}
