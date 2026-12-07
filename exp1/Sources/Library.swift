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

enum ReviewCategory {
    case month, random, recents, all
}

struct DeckSpec: Identifiable {
    let id = UUID()
    let category: ReviewCategory
    let media: MediaFilter
    let month: Int
    let year: Int

    var title: String {
        switch category {
        case .month: return "\(Calendar.current.monthSymbols[month - 1]) \(year)"
        case .random: return "Random"
        case .recents: return "Recents"
        case .all: return "All"
        }
    }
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

    static func fetch(for spec: DeckSpec) -> PHFetchResult<PHAsset> {
        switch spec.category {
        case .month:
            let pred = monthPredicate(month: spec.month, year: spec.year)
                ?? NSPredicate(value: false)
            return PHAsset.fetchAssets(with: options(media: spec.media, extra: pred))
        case .random:
            return PHAsset.fetchAssets(with: options(media: spec.media, newestFirst: false))
        case .recents:
            return PHAsset.fetchAssets(with: options(media: spec.media, extra: recentsPredicate()))
        case .all:
            return PHAsset.fetchAssets(with: options(media: spec.media))
        }
    }
}

/// Remembers which items the Random category has already served during this app run.
@MainActor
final class RandomHistory {
    static let shared = RandomHistory()
    private var seen: [MediaFilter: Set<String>] = [:]

    /// Picks up to `Library.randomCount` unique random indices from the fetch result,
    /// avoiding items served earlier in this session when possible.
    func pick(from result: PHFetchResult<PHAsset>, media: MediaFilter) -> [Int] {
        let n = result.count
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
            let id = result.object(at: i).localIdentifier
            if seenIDs.contains(id) { continue }
            chosenSet.insert(i)
            seenIDs.insert(id)
            chosen.append(i)
        }
        seen[media] = seenIDs
        return chosen
    }
}
