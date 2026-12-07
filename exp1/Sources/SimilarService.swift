import Foundation
import Photos
import Vision

// MARK: - Tunables
enum SimilarConfig {
    /// Feature-print distance at or below which two photos are "similar".
    static let similarThreshold: Float = 0.45
    /// Feature-print distance at or below which two photos are near-identical.
    static let duplicateThreshold: Float = 0.12
    /// Time window for the neighbour pass.
    static let timeWindow: TimeInterval = 15 * 60
    /// Max following photos compared per photo inside the time window.
    static let maxNeighbors = 40
    /// Max following photos compared per photo inside a (width, height) bucket.
    static let bucketNeighbors = 60
    /// Yield to the scheduler after this many comparisons.
    static let yieldEvery = 300
    static let blockSize = 256
    static let maxCachedBlocks = 24
    static let debounceNanos: UInt64 = 2_000_000_000
    static let progressEvery = 100
}

struct SimilarResult: Codable {
    var fingerprint: String
    var similar: [[String]]       // groups newest first; members by creationDate ascending
    var duplicates: [[String]]
}

private func similarCacheURL() -> URL {
    let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                            appropriateFor: nil, create: true))
        ?? FileManager.default.temporaryDirectory
    return dir.appendingPathComponent("similar-groups.json")
}

// MARK: - Engine (read-only analysis; never marks anything)

private struct PhotoItem {
    let id: String
    let date: Date
    let w: Int
    let h: Int
}

private final class UnionFind {
    var parent: [Int]
    init(_ n: Int) { parent = Array(0..<n) }
    func find(_ x: Int) -> Int {
        var r = x
        while parent[r] != r { r = parent[r] }
        var c = x
        while parent[c] != r { let n = parent[c]; parent[c] = r; c = n }
        return r
    }
    func union(_ a: Int, _ b: Int) {
        let ra = find(a), rb = find(b)
        if ra != rb { parent[ra] = rb }
    }
}

/// Lazily decodes feature prints in blocks so tens of thousands of prints never sit in memory at once.
private final class PrintCache {
    let ids: [String]
    private var blocks: [Int: [VNFeaturePrintObservation?]] = [:]
    init(ids: [String]) { self.ids = ids }

    func get(_ i: Int) async -> VNFeaturePrintObservation? {
        let size = SimilarConfig.blockSize
        let b = i / size
        if let blk = blocks[b] { return blk[i - b * size] }
        let lo = b * size
        let hi = min(ids.count, lo + size)
        let datas = await FeaturePrintStore.shared.datas(for: Array(ids[lo..<hi]))
        let obs = datas.map { d in d.flatMap { FeaturePrintStore.observation(from: $0) } }
        if blocks.count >= SimilarConfig.maxCachedBlocks { blocks.removeAll() }
        blocks[b] = obs
        return obs[i - lo]
    }
}

enum SimilarEngine {
    static func fingerprint() async -> String {
        let n = await ScanIndex.shared.count()
        let d = await ScanIndex.shared.lastScanDate()?.timeIntervalSince1970 ?? 0
        let c = SimilarConfig.self
        return "v1|\(n)|\(d)|\(c.similarThreshold)|\(c.duplicateThreshold)|\(c.timeWindow)|\(c.maxNeighbors)|\(c.bucketNeighbors)"
    }

    private static func distance(_ a: VNFeaturePrintObservation?, _ b: VNFeaturePrintObservation?) -> Float? {
        guard let a, let b else { return nil }
        var d: Float = 0
        do { try a.computeDistance(&d, to: b) } catch { return nil }
        return d
    }

    private static func groups(_ uf: UnionFind, items: [PhotoItem]) -> [[String]] {
        var byRoot: [Int: [Int]] = [:]
        for i in 0..<items.count { byRoot[uf.find(i), default: []].append(i) }
        // Indices are in ascending creationDate order, so members are already date-sorted.
        let multi = byRoot.values.filter { $0.count >= 2 }
        let sorted = multi.sorted { (items[$0.last!].date, $0.last!) > (items[$1.last!].date, $1.last!) }
        return sorted.map { $0.map { items[$0].id } }
    }

    /// Returns nil when cancelled. Call from a background task.
    static func compute(progress: @escaping @Sendable (Double) -> Void) async -> SimilarResult? {
        let fp = await fingerprint()
        let entries = await ScanIndex.shared.snapshotEntries()
        let withPrint = await FeaturePrintStore.shared.ids()

        // Photos only, ascending by creationDate (PhotoKit supplies date + pixel size).
        var items: [PhotoItem] = []
        let o = PHFetchOptions()
        o.predicate = MediaFilter.photos.predicate
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in
            let id = a.localIdentifier
            guard entries[id] != nil, withPrint.contains(id) else { return }
            items.append(PhotoItem(id: id, date: a.creationDate ?? .distantPast,
                                   w: a.pixelWidth, h: a.pixelHeight))
        }
        if Task.isCancelled { return nil }
        let n = items.count
        let sim = UnionFind(n)
        let dup = UnionFind(n)
        let total = Double(max(1, 2 * n))
        var sinceYield = 0

        // Pass 1: time window neighbours.
        let timeCache = PrintCache(ids: items.map { $0.id })
        for i in 0..<n {
            if Task.isCancelled { return nil }
            if let oi = await timeCache.get(i) {
                var j = i + 1
                while j < n && j <= i + SimilarConfig.maxNeighbors
                        && items[j].date.timeIntervalSince(items[i].date) <= SimilarConfig.timeWindow {
                    let oj = await timeCache.get(j)
                    if let d = distance(oi, oj) {
                        if d <= SimilarConfig.similarThreshold { sim.union(i, j) }
                        if d <= SimilarConfig.duplicateThreshold { dup.union(i, j) }
                    }
                    j += 1
                    sinceYield += 1
                }
            }
            if sinceYield >= SimilarConfig.yieldEvery { sinceYield = 0; await Task.yield() }
            if i % SimilarConfig.progressEvery == 0 { progress(Double(i) / total) }
        }

        // Pass 2: duplicates across the library, bucketed by pixel size.
        let order = Array(0..<n).sorted { a, b in
            let x = items[a], y = items[b]
            if x.w != y.w { return x.w < y.w }
            if x.h != y.h { return x.h < y.h }
            return a < b   // index order == date order
        }
        let bucketCache = PrintCache(ids: order.map { items[$0].id })
        for k in 0..<n {
            if Task.isCancelled { return nil }
            let a = items[order[k]]
            if let ok = await bucketCache.get(k) {
                var m = k + 1
                while m < n && m <= k + SimilarConfig.bucketNeighbors {
                    let b = items[order[m]]
                    if b.w != a.w || b.h != a.h { break }
                    let om = await bucketCache.get(m)
                    if let d = distance(ok, om), d <= SimilarConfig.duplicateThreshold {
                        dup.union(order[k], order[m])
                    }
                    m += 1
                    sinceYield += 1
                }
            }
            if sinceYield >= SimilarConfig.yieldEvery { sinceYield = 0; await Task.yield() }
            if k % SimilarConfig.progressEvery == 0 { progress(Double(n + k) / total) }
        }

        progress(1)
        return SimilarResult(fingerprint: fp, similar: groups(sim, items: items), duplicates: groups(dup, items: items))
    }
}

// MARK: - Controller (UI state, debounce, cache)

@MainActor
final class SimilarController: ObservableObject {
    static let shared = SimilarController()

    @Published private(set) var similar: [[String]] = []
    @Published private(set) var duplicates: [[String]] = []
    /// True from the moment work is scheduled until it finishes (so cards show a placeholder, not nothing).
    @Published private(set) var busy = false
    @Published private(set) var computing = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var similarCover: PHAsset?
    @Published private(set) var duplicateCover: PHAsset?

    private var task: Task<Void, Never>?
    private var current: SimilarResult?
    private var cacheLoaded = false

    func schedule() {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        task?.cancel()
        busy = true
        task = Task { [weak self] in
            await self?.loadCacheIfNeeded()
            try? await Task.sleep(nanoseconds: SimilarConfig.debounceNanos)
            guard !Task.isCancelled else { return }
            await self?.run()
            if !Task.isCancelled { self?.busy = false }
        }
    }

    private func loadCacheIfNeeded() async {
        guard !cacheLoaded else { return }
        cacheLoaded = true
        guard let data = try? Data(contentsOf: similarCacheURL()),
              let r = try? JSONDecoder().decode(SimilarResult.self, from: data) else { return }
        current = r
        await apply(r)
    }

    private func run() async {
        guard ScanController.shared.phase != .scanning else { return }
        let fp = await SimilarEngine.fingerprint()
        if let c = current, c.fingerprint == fp { return }
        computing = true
        progress = 0
        defer { computing = false }

        let inner = Task.detached(priority: .utility) {
            await SimilarEngine.compute { p in
                Task { @MainActor in SimilarController.shared.progress = p }
            }
        }
        let result = await withTaskCancellationHandler { await inner.value } onCancel: { inner.cancel() }
        guard let r = result, !Task.isCancelled else { return }
        current = r
        save(r)
        await apply(r)
    }

    /// Drops ids that are no longer in the index and groups that shrink below 2.
    private func apply(_ r: SimilarResult) async {
        let keep = Set(await ScanIndex.shared.snapshotEntries().keys)
        func prune(_ gs: [[String]]) -> [[String]] {
            gs.map { $0.filter { keep.contains($0) } }.filter { $0.count >= 2 }
        }
        setGroups(similar: prune(r.similar), duplicates: prune(r.duplicates))
    }

    private func setGroups(similar s: [[String]], duplicates d: [[String]]) {
        similar = s
        duplicates = d
        similarCover = Self.cover(s.first?.first)
        duplicateCover = Self.cover(d.first?.first)
    }

    private static func cover(_ id: String?) -> PHAsset? {
        guard let id else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private func save(_ r: SimilarResult) {
        if let data = try? JSONEncoder().encode(r) { try? data.write(to: similarCacheURL(), options: .atomic) }
    }

    /// After a batch delete (call once the ids are gone from the index): update groups and cache.
    func remove(ids: Set<String>) async {
        func prune(_ gs: [[String]]) -> [[String]] {
            gs.map { $0.filter { !ids.contains($0) } }.filter { $0.count >= 2 }
        }
        let s = prune(similar), d = prune(duplicates)
        setGroups(similar: s, duplicates: d)
        let fp = await SimilarEngine.fingerprint()
        let r = SimilarResult(fingerprint: fp, similar: s, duplicates: d)
        current = r
        save(r)
    }
}
