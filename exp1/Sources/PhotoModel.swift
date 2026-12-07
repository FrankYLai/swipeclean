import Photos
import UIKit
import AVKit

@MainActor
final class PhotoModel: ObservableObject {
    @Published var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var photoCount: Int?
    @Published var videoCount: Int?
    @Published var allCount: Int?
    @Published var countsMs: Double?
    @Published var newestDate: Date?
    @Published var newestType: String?
    @Published var newestImage: UIImage?
    @Published var imageMs: Double?
    @Published var player: AVPlayer?
    @Published var monthCount: Int?
    @Published var recentCount: Int?
    @Published var errors: [String] = []

    var statusText: String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .limited: return "limited"
        @unknown default: return "unknown"
        }
    }

    var hasAccess: Bool { status == .authorized || status == .limited }

    func refreshStatus() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if hasAccess { loadAll() }
    }

    func requestAccess() {
        Task {
            let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            self.status = s
            if self.hasAccess { self.loadAll() }
        }
    }

    func loadAll() {
        errors = []
        loadCounts()
        loadNewest()
        loadRecents()
    }

    private func loadCounts() {
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = CFAbsoluteTimeGetCurrent()
            let p = PHAsset.fetchAssets(with: .image, options: nil).count
            let v = PHAsset.fetchAssets(with: .video, options: nil).count
            let a = PHAsset.fetchAssets(with: nil).count
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            Task { @MainActor in
                self.photoCount = p
                self.videoCount = v
                self.allCount = a
                self.countsMs = ms
            }
        }
    }

    private func loadRecents() {
        DispatchQueue.global(qos: .userInitiated).async {
            let since = Calendar.current.date(byAdding: .day, value: -14, to: Date()) ?? Date()
            let opts = PHFetchOptions()
            opts.predicate = NSPredicate(format: "creationDate >= %@", since as NSDate)
            let n = PHAsset.fetchAssets(with: opts).count
            Task { @MainActor in self.recentCount = n }
        }
    }

    func queryMonth(month: Int, year: Int) {
        DispatchQueue.global(qos: .userInitiated).async {
            let cal = Calendar.current
            guard let start = cal.date(from: DateComponents(year: year, month: month, day: 1)),
                  let next = cal.date(byAdding: .month, value: 1, to: start) else {
                Task { @MainActor in self.errors.append("Could not compute month range") }
                return
            }
            let opts = PHFetchOptions()
            opts.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@",
                                         start as NSDate, next as NSDate)
            let n = PHAsset.fetchAssets(with: opts).count
            Task { @MainActor in self.monthCount = n }
        }
    }

    private func loadNewest() {
        newestImage = nil
        player = nil
        imageMs = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            opts.fetchLimit = 1
            let result = PHAsset.fetchAssets(with: opts)
            guard let asset = result.firstObject else {
                Task { @MainActor in self.errors.append("Newest item: fetch returned nil (library empty?)") }
                return
            }
            let date = asset.creationDate
            let isVideo = asset.mediaType == .video
            let typeName: String
            switch asset.mediaType {
            case .image: typeName = "image"
            case .video: typeName = "video"
            case .audio: typeName = "audio"
            default: typeName = "unknown"
            }
            Task { @MainActor in
                self.newestDate = date
                self.newestType = typeName
            }
            if isVideo {
                let vo = PHVideoRequestOptions()
                vo.isNetworkAccessAllowed = true
                PHImageManager.default().requestPlayerItem(forVideo: asset, options: vo) { item, _ in
                    Task { @MainActor in
                        if let item = item {
                            self.player = AVPlayer(playerItem: item)
                        } else {
                            self.errors.append("Video player item was nil")
                        }
                    }
                }
            } else if asset.mediaType == .image {
                let scale = UIScreen.main.scale
                let size = UIScreen.main.bounds.size
                let target = CGSize(width: size.width * scale, height: size.height * scale)
                let io = PHImageRequestOptions()
                io.deliveryMode = .highQualityFormat
                io.isNetworkAccessAllowed = true
                let t0 = CFAbsoluteTimeGetCurrent()
                PHImageManager.default().requestImage(for: asset, targetSize: target,
                                                      contentMode: .aspectFit, options: io) { image, info in
                    let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                    let err = info?[PHImageErrorKey] as? NSError
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    Task { @MainActor in
                        if let err = err {
                            self.errors.append("Image load error: \(err.localizedDescription)")
                        }
                        if let image = image {
                            if !degraded || self.newestImage == nil {
                                self.newestImage = image
                                self.imageMs = ms
                            }
                        } else if err == nil {
                            self.errors.append("Image result was nil")
                        }
                    }
                }
            }
        }
    }
}
