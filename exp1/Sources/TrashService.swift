import Photos

/// The only file allowed to remove anything from the library.
/// Items go to Recently Deleted (recoverable); nothing is ever permanently erased here.
/// Callers pass identifier strings only, never PHAsset objects.
enum TrashService {
    /// Returns the number of assets moved to Recently Deleted.
    /// Throws the PhotoKit error (e.g. the user tapped Don't Allow on the system prompt).
    static func trash(localIdentifiers: Set<String>) async throws -> Int {
        if localIdentifiers.isEmpty { return 0 }

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(localIdentifiers), options: nil)
        var found: [PHAsset] = []
        fetched.enumerateObjects { asset, _, _ in
            if localIdentifiers.contains(asset.localIdentifier) { found.append(asset) }
        }
        if found.isEmpty { return 0 }

        let list = found
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(list as NSArray)
        }
        return list.count
    }
}
