import Photos
import Vision

/// Detected categories derived from the on-device scan index.
enum DetectedKind: String, CaseIterable, Hashable {
    case people, food, pets, documents, receipts

    var title: String {
        switch self {
        case .people: return "People"
        case .food: return "Food"
        case .pets: return "Pets"
        case .documents: return "Documents"
        case .receipts: return "Receipts"
        }
    }

    var symbol: String {
        switch self {
        case .people: return "person.2.fill"
        case .food: return "fork.knife"
        case .pets: return "pawprint.fill"
        case .documents: return "doc.text.fill"
        case .receipts: return "receipt.fill"
        }
    }
}

struct LabelCount: Identifiable, Hashable {
    let id: String      // Apple taxonomy identifier
    let name: String    // human readable
    let count: Int
}

struct DetectedSnapshot {
    var ids: [DetectedKind: [String]] = [:]       // newest first, media-filtered, existing only
    var covers: [DetectedKind: PHAsset] = [:]
    var labelIDs: [String: [String]] = [:]        // label identifier -> ids newest first
    var labels: [LabelCount] = []                 // sorted by count desc
    var labelsCover: PHAsset?

    static let empty = DetectedSnapshot()
    func info(_ k: DetectedKind) -> CardInfo? { CardInfo(count: ids[k]?.count ?? 0, cover: covers[k]) }
}

enum Detected {
    /// Minimum confidence for a label to appear in the "All labels" list.
    static let listLabelConfidence: Float = 0.5
    /// Minimum confidence for a label to count toward Food / Pets.
    static let categoryLabelConfidence: Float = 0.35
    static let minFaces = 1

    /// Minimum confidence for a label to count toward Documents.
    static let documentLabelConfidence: Float = 0.4

    static let foodKeywords = [
        "food", "meal", "dessert", "fruit", "vegetable", "baked", "bread", "cake", "drink", "beverage",
        "sushi", "pizza", "burger", "sandwich", "salad", "pasta", "noodle", "soup", "meat", "seafood",
        "cheese", "coffee", "wine", "beer", "cocktail", "breakfast", "snack", "candy", "chocolate",
        "ice_cream", "cookie"
    ]
    static let petKeywords = [
        "dog", "cat", "puppy", "kitten", "pet", "animal", "bird", "rabbit", "hamster", "fish", "horse", "parrot"
    ]
    static let documentKeywords = [
        "document", "paper", "text", "receipt", "handwriting", "menu", "writing", "letter", "book", "page",
        "newspaper", "magazine"
    ]

    /// Apple's real classifier taxonomy, read once at runtime (empty if unavailable).
    static let taxonomy: [String] = (try? VNClassifyImageRequest().supportedIdentifiers()) ?? []

    /// Taxonomy identifiers whose underscore-separated tokens match a keyword; falls back to the
    /// keywords themselves when nothing matches (or the taxonomy is unavailable).
    private static func labelSet(_ keywords: [String]) -> Set<String> {
        let hits = taxonomy.filter { VisionScanner.labelMatches($0, keywords) }
        return hits.isEmpty ? Set(keywords) : Set(hits)
    }

    static let foodLabels: Set<String> = labelSet(foodKeywords)
    static let petLabels: Set<String> = labelSet(petKeywords)
    static let documentLabels: Set<String> = labelSet(documentKeywords)

    static func humanName(_ id: String) -> String {
        id.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static func hasLabel(_ e: ScanEntry, _ set: Set<String>, minConfidence: Float = categoryLabelConfidence) -> Bool {
        e.labels.contains { $0.confidence >= minConfidence && set.contains($0.id) }
    }

    /// Walks the library newest-first (so ordering, media filter and existence come from PhotoKit) and
    /// groups it using the index. Call off the main thread.
    static func compute(media: MediaFilter, entries: [String: ScanEntry]) -> DetectedSnapshot {
        var snap = DetectedSnapshot()
        if entries.isEmpty { return snap }
        let result = PHAsset.fetchAssets(with: Library.options(media: media))
        result.enumerateObjects { asset, _, _ in
            let id = asset.localIdentifier
            guard let e = entries[id] else { return }
            func add(_ k: DetectedKind) {
                snap.ids[k, default: []].append(id)
                if snap.covers[k] == nil { snap.covers[k] = asset }
            }
            if e.faceCount >= minFaces { add(.people) }
            if hasLabel(e, foodLabels) { add(.food) }
            if hasLabel(e, petLabels) { add(.pets) }
            if e.isDocument || hasLabel(e, documentLabels, minConfidence: documentLabelConfidence) { add(.documents) }
            if e.isReceipt { add(.receipts) }
            var any = false
            for l in e.labels where l.confidence >= listLabelConfidence {
                snap.labelIDs[l.id, default: []].append(id)
                any = true
            }
            if any && snap.labelsCover == nil { snap.labelsCover = asset }
        }
        snap.labels = snap.labelIDs
            .map { LabelCount(id: $0.key, name: humanName($0.key), count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
        return snap
    }
}
