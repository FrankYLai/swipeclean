import Photos
import SwiftUI

enum MediaFilter: String, CaseIterable, Identifiable {
    case photos = "Photos"
    case videos = "Videos"
    case all = "All"
    var id: String { rawValue }

    var predicate: NSPredicate {
        let image = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let video = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        switch self {
        case .photos: return image
        case .videos: return video
        case .all: return NSCompoundPredicate(orPredicateWithSubpredicates: [image, video])
        }
    }
}

// MARK: - Smart albums (Apple's built-in collections)
enum SmartAlbum: String, CaseIterable, Hashable {
    case screenshots, selfies, livePhotos, portrait, panoramas, bursts, slomo, timelapse
    case screenRecordings, favorites, longExposure, animated, raw, cinematic, spatial

    var title: String {
        switch self {
        case .screenshots: return "Screenshots"
        case .selfies: return "Selfies"
        case .livePhotos: return "Live Photos"
        case .portrait: return "Portrait"
        case .panoramas: return "Panoramas"
        case .bursts: return "Bursts"
        case .slomo: return "Slo-mo"
        case .timelapse: return "Time-lapse"
        case .screenRecordings: return "Screen Recordings"
        case .favorites: return "Favorites"
        case .longExposure: return "Long Exposure"
        case .animated: return "Animated"
        case .raw: return "RAW"
        case .cinematic: return "Cinematic"
        case .spatial: return "Spatial"
        }
    }

    var symbol: String {
        switch self {
        case .screenshots: return "camera.viewfinder"
        case .selfies: return "person.crop.square"
        case .livePhotos: return "livephoto"
        case .portrait: return "person.crop.circle"
        case .panoramas: return "pano"
        case .bursts: return "square.stack.3d.down.right"
        case .slomo: return "slowmo"
        case .timelapse: return "timelapse"
        case .screenRecordings: return "record.circle"
        case .favorites: return "heart.fill"
        case .longExposure: return "light.max"
        case .animated: return "square.stack.3d.forward.dottedline"
        case .raw: return "camera.aperture"
        case .cinematic: return "film"
        case .spatial: return "view.3d"
        }
    }

    /// Albums without a public PHAssetCollectionSubtype are matched by an asset media-subtype predicate.
    var mediaSubtype: PHAssetMediaSubtype? {
        self == .screenRecordings ? PHAssetMediaSubtype(rawValue: 1 << 18) : nil  // video screen recording bit
    }

    /// True when this album exists on this OS version.
    var isAvailable: Bool { subtype != nil || mediaSubtype != nil }

    /// nil when the subtype does not exist on this OS version.
    var subtype: PHAssetCollectionSubtype? {
        switch self {
        case .screenshots: return .smartAlbumScreenshots
        case .selfies: return .smartAlbumSelfPortraits
        case .livePhotos: return .smartAlbumLivePhotos
        case .portrait: return .smartAlbumDepthEffect
        case .panoramas: return .smartAlbumPanoramas
        case .bursts: return .smartAlbumBursts
        case .slomo: return .smartAlbumSlomoVideos
        case .timelapse: return .smartAlbumTimelapses
        case .favorites: return .smartAlbumFavorites
        case .longExposure: return .smartAlbumLongExposures
        case .animated: return .smartAlbumAnimated
        case .cinematic: return .smartAlbumCinematic
        case .screenRecordings: return nil   // no public subtype; matched via mediaSubtypes instead
        case .raw:
            if #available(iOS 18.0, *) { return .smartAlbumRAW }
            return nil
        case .spatial:
            if #available(iOS 18.0, *) { return .smartAlbumSpatial }
            return nil
        }
    }
}

enum ReviewCategory: Hashable {
    case month, random, recents, all
    case smart(SmartAlbum)
}

// MARK: - Deck source abstraction
/// Anything that can serve an ordered, indexable list of assets lazily.
/// Implementations: FetchResultSource (PHFetchResult) and IdentifierListSource (ordered localIdentifiers).
protocol DeckSource: AnyObject {
    var count: Int { get }
    func asset(at index: Int) -> PHAsset?
    func localIdentifier(at index: Int) -> String?
}

final class FetchResultSource: DeckSource {
    private let result: PHFetchResult<PHAsset>
    init(_ result: PHFetchResult<PHAsset>) { self.result = result }
    var count: Int { result.count }
    func asset(at index: Int) -> PHAsset? {
        guard index >= 0, index < result.count else { return nil }
        return result.object(at: index)
    }
    func localIdentifier(at index: Int) -> String? { asset(at: index)?.localIdentifier }
}

/// Ordered list of localIdentifiers; PHAssets are fetched lazily in chunks.
/// Identifiers that no longer exist yield nil, so callers should pass identifiers that are known to exist.
final class IdentifierListSource: DeckSource {
    private let ids: [String]
    private let chunkSize: Int
    private var loadedChunks = Set<Int>()
    private var cache: [Int: PHAsset] = [:]

    init(identifiers: [String], chunkSize: Int = 50) {
        self.ids = identifiers
        self.chunkSize = max(1, chunkSize)
    }

    var count: Int { ids.count }

    func localIdentifier(at index: Int) -> String? {
        guard index >= 0, index < ids.count else { return nil }
        return ids[index]
    }

    func asset(at index: Int) -> PHAsset? {
        guard index >= 0, index < ids.count else { return nil }
        let chunk = index / chunkSize
        if !loadedChunks.contains(chunk) { loadChunk(chunk) }
        return cache[index]
    }

    private func loadChunk(_ chunk: Int) {
        loadedChunks.insert(chunk)
        let lo = chunk * chunkSize
        let hi = min(ids.count, lo + chunkSize)
        guard lo < hi else { return }
        let slice = Array(ids[lo..<hi])
        var byID: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: slice, options: nil).enumerateObjects { a, _, _ in
            byID[a.localIdentifier] = a
        }
        for (offset, id) in slice.enumerated() {
            if let a = byID[id] { cache[lo + offset] = a }
        }
    }
}

struct DeckSpec: Identifiable {
    let id = UUID()
    let title: String
    let media: MediaFilter
    /// Random categories pick a unique random subset of the source.
    let shuffled: Bool
    let makeSource: () -> DeckSource

    /// For Vision-based categories: an ordered list of localIdentifiers.
    static func identifiers(title: String, media: MediaFilter, ids: [String]) -> DeckSpec {
        DeckSpec(title: title, media: media, shuffled: false,
                 makeSource: { IdentifierListSource(identifiers: ids) })
    }
}

struct CardInfo {
    var count: Int
    var cover: PHAsset?
}

enum Library {
    static let recentDays = 14
    static let randomCount = 100

    static func monthRange(month: Int, year: Int) -> (Date, Date)? {
        let cal = Calendar.current
        guard let start = cal.date(from: DateComponents(year: year, month: month, day: 1)),
              let next = cal.date(byAdding: .month, value: 1, to: start) else { return nil }
        return (start, next)
    }

    static func options(media: MediaFilter, extra: NSPredicate? = nil, newestFirst: Bool = true) -> PHFetchOptions {
        let o = PHFetchOptions()
        var preds = [media.predicate]
        if let extra { preds.append(extra) }
        o.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: preds)
        if newestFirst {
            o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        }
        return o
    }

    static func monthPredicate(month: Int, year: Int) -> NSPredicate? {
        guard let (s, e) = monthRange(month: month, year: year) else { return nil }
        return NSPredicate(format: "creationDate >= %@ AND creationDate < %@", s as NSDate, e as NSDate)
    }

    static func recentsPredicate() -> NSPredicate {
        let since = Calendar.current.date(byAdding: .day, value: -recentDays, to: Date()) ?? Date()
        return NSPredicate(format: "creationDate >= %@", since as NSDate)
    }

    static func title(for category: ReviewCategory, month: Int, year: Int) -> String {
        switch category {
        case .month: return "\(Calendar.current.monthSymbols[month - 1]) \(year)"
        case .random: return "Random"
        case .recents: return "Recents"
        case .all: return "All"
        case .smart(let a): return a.title
        }
    }

    static func fetch(_ category: ReviewCategory, media: MediaFilter, month: Int, year: Int) -> PHFetchResult<PHAsset> {
        switch category {
        case .month:
            let pred = monthPredicate(month: month, year: year) ?? NSPredicate(value: false)
            return PHAsset.fetchAssets(with: options(media: media, extra: pred))
        case .random:
            return PHAsset.fetchAssets(with: options(media: media, newestFirst: false))
        case .recents:
            return PHAsset.fetchAssets(with: options(media: media, extra: recentsPredicate()))
        case .all:
            return PHAsset.fetchAssets(with: options(media: media))
        case .smart(let album):
            if let ms = album.mediaSubtype {
                let pred = NSPredicate(format: "(mediaSubtypes & %d) != 0", ms.rawValue)
                return PHAsset.fetchAssets(with: options(media: media, extra: pred))
            }
            if let sub = album.subtype,
               let coll = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: sub, options: nil).firstObject {
                return PHAsset.fetchAssets(in: coll, options: options(media: media))
            }
            return PHAsset.fetchAssets(with: options(media: media, extra: NSPredicate(value: false)))
        }
    }

    static func spec(_ category: ReviewCategory, media: MediaFilter, month: Int, year: Int) -> DeckSpec {
        DeckSpec(title: title(for: category, month: month, year: year),
                 media: media,
                 shuffled: category == .random,
                 makeSource: { FetchResultSource(fetch(category, media: media, month: month, year: year)) })
    }

    /// Count and newest-asset cover for a Home card. Call off the main thread.
    static func info(_ category: ReviewCategory, media: MediaFilter, month: Int, year: Int) -> CardInfo {
        if category == .random {
            let r = fetch(.all, media: media, month: month, year: year)
            return CardInfo(count: min(r.count, randomCount), cover: r.firstObject)
        }
        let r = fetch(category, media: media, month: month, year: year)
        return CardInfo(count: r.count, cover: r.firstObject)
    }
}

/// Remembers which items the Random category has already served during this app run.
@MainActor
final class RandomHistory {
    static let shared = RandomHistory()
    private var seen: [MediaFilter: Set<String>] = [:]

    /// Picks up to `Library.randomCount` unique random indices from the fetch result,
    /// avoiding items served earlier in this session when possible.
    func pick(from source: DeckSource, media: MediaFilter) -> [Int] {
        let n = source.count
        if n == 0 { return [] }
        if n <= Library.randomCount {
            seen[media] = nil
            return Array(0..<n).shuffled()
        }
        var seenIDs = seen[media] ?? []
        if seenIDs.count + Library.randomCount > n { seenIDs = [] }
        var chosen: [Int] = []
        var chosenSet = Set<Int>()
        var attempts = 0
        while chosen.count < Library.randomCount && attempts < 5000 {
            attempts += 1
            let i = Int.random(in: 0..<n)
            if chosenSet.contains(i) { continue }
            guard let id = source.localIdentifier(at: i) else { continue }
            if seenIDs.contains(id) { continue }
            chosenSet.insert(i)
            seenIDs.insert(id)
            chosen.append(i)
        }
        seen[media] = seenIDs
        return chosen
    }
}
