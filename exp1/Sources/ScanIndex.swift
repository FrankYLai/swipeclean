import Foundation
import Vision

// MARK: - Model

struct LabelScore: Codable, Hashable {
    var id: String        // Apple taxonomy identifier, e.g. "baked_goods"
    var confidence: Float
}

struct ScanEntry: Codable {
    var mediaType: Int
    var creationDate: Date?
    var modificationDate: Date?
    var labels: [LabelScore]   // confidence >= 0.1, top 15, sorted desc
    var faceCount: Int
    var isDocument: Bool
    var isReceipt: Bool
}

private struct ScanIndexFile: Codable {
    var version = 1
    var lastScan: Date?
    var entries: [String: ScanEntry]
}

private func appSupportURL(_ name: String) -> URL {
    let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                            appropriateFor: nil, create: true))
        ?? FileManager.default.temporaryDirectory
    return dir.appendingPathComponent(name)
}

// MARK: - Main index (small): Application Support/scan-index.json

actor ScanIndex {
    static let shared = ScanIndex()
    static let fileName = "scan-index.json"

    private let url = appSupportURL(ScanIndex.fileName)
    private var entries: [String: ScanEntry] = [:]
    private var lastScan: Date?
    private var loaded = false
    private var dirty = false

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: url),
              let f = try? JSONDecoder().decode(ScanIndexFile.self, from: data) else { return }
        entries = f.entries
        lastScan = f.lastScan
    }

    func snapshotEntries() -> [String: ScanEntry] { ensureLoaded(); return entries }
    func lastScanDate() -> Date? { ensureLoaded(); return lastScan }
    func count() -> Int { ensureLoaded(); return entries.count }

    struct Item { let id: String; let creationDate: Date?; let modificationDate: Date? }

    /// Prunes entries (and feature prints) for assets that no longer exist, and returns the positions
    /// (into `items`) that still need scanning: new or modified assets (or all when `force`).
    func plan(items: [Item], force: Bool) async -> (todo: [Int], alreadyDone: Int) {
        ensureLoaded()
        let keep = Set(items.map { $0.id })
        if !items.isEmpty {
            let stale = entries.keys.filter { !keep.contains($0) }
            if !stale.isEmpty { for k in stale { entries[k] = nil }; dirty = true }
            await FeaturePrintStore.shared.retain(keeping: keep)
            saveIfDirty()
        }
        var todo: [Int] = []
        for (i, it) in items.enumerated() {
            if !force, let e = entries[it.id],
               e.modificationDate == it.modificationDate, e.creationDate == it.creationDate { continue }
            todo.append(i)
        }
        return (todo, items.count - todo.count)
    }

    func put(id: String, entry: ScanEntry, featurePrint: Data?) async {
        ensureLoaded()
        entries[id] = entry
        dirty = true
        if let featurePrint { await FeaturePrintStore.shared.append(id: id, data: featurePrint) }
    }

    /// Persists the index and any buffered feature prints.
    func flush(completedAt: Date? = nil) async {
        ensureLoaded()
        if let completedAt { lastScan = completedAt; dirty = true }
        await FeaturePrintStore.shared.flush()
        saveIfDirty()
    }

    /// Removes trashed identifiers (feature prints are compacted on the next scan).
    func remove(ids: Set<String>) {
        ensureLoaded()
        var changed = false
        for id in ids where entries[id] != nil { entries[id] = nil; changed = true }
        if changed { dirty = true; saveIfDirty() }
    }

    private func saveIfDirty() {
        guard dirty else { return }
        let f = ScanIndexFile(lastScan: lastScan, entries: entries)
        if let data = try? JSONEncoder().encode(f) {
            do { try data.write(to: url, options: .atomic); dirty = false } catch {}
        }
    }
}

// MARK: - Feature prints (separate, append-only): Application Support/featureprints.bin
//
// Format: repeated records  [UInt32 LE idLength][id UTF-8][UInt32 LE dataLength][data]
// where data = NSKeyedArchiver.archivedData(withRootObject: VNFeaturePrintObservation, requiringSecureCoding: true).
// The last record for an id wins. A truncated tail (crash mid-write) is ignored/trimmed on load.
// Step 3 API: `FeaturePrintStore.shared.allData()` -> [localIdentifier: Data], or `observation(for:)`,
// decode with `FeaturePrintStore.observation(from:)`; compare via VNFeaturePrintObservation.computeDistance.

actor FeaturePrintStore {
    static let shared = FeaturePrintStore()
    static let fileName = "featureprints.bin"

    private let url = appSupportURL(FeaturePrintStore.fileName)
    private var table: [String: (off: Int, len: Int)] = [:]
    private var recordCount = 0
    private var fileSize = 0
    private var tableLoaded = false
    private var pending: [(String, Data)] = []

    private static func encode(_ id: String, _ data: Data) -> Data {
        let idBytes = Data(id.utf8)
        var out = Data()
        var a = UInt32(idBytes.count).littleEndian
        out.append(Data(bytes: &a, count: 4))
        out.append(idBytes)
        var b = UInt32(data.count).littleEndian
        out.append(Data(bytes: &b, count: 4))
        out.append(data)
        return out
    }

    private func ensureTable() {
        guard !tableLoaded else { return }
        tableLoaded = true
        table = [:]; recordCount = 0; fileSize = 0
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        let n = data.count
        var pos = 0
        func u32(_ at: Int) -> Int {
            Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) }.littleEndian)
        }
        while pos + 4 <= n {
            let idLen = u32(pos)
            let idStart = pos + 4
            guard idLen > 0, idLen < 4096, idStart + idLen + 4 <= n else { break }
            let id = String(decoding: data[idStart..<(idStart + idLen)], as: UTF8.self)
            let len = u32(idStart + idLen)
            let dataStart = idStart + idLen + 4
            guard dataStart + len <= n else { break }
            table[id] = (dataStart, len)
            recordCount += 1
            pos = dataStart + len
        }
        fileSize = pos
        if pos < n, let h = try? FileHandle(forUpdating: url) {   // trim a truncated tail
            try? h.truncate(atOffset: UInt64(pos))
            try? h.close()
        }
    }

    func append(id: String, data: Data) { pending.append((id, data)) }

    func flush() {
        guard !pending.isEmpty else { return }
        ensureTable()
        var blob = Data()
        var offsets: [(String, Int, Int)] = []
        for (id, d) in pending {
            let rec = Self.encode(id, d)
            offsets.append((id, fileSize + blob.count + 4 + id.utf8.count + 4, d.count))
            blob.append(rec)
        }
        pending.removeAll()
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        do {
            try h.seek(toOffset: UInt64(fileSize))
            try h.write(contentsOf: blob)
        } catch { return }
        for (id, off, len) in offsets { table[id] = (off, len); recordCount += 1 }
        fileSize += blob.count
    }

    /// Drops prints for ids not in `keeping` and duplicate (superseded) records.
    func retain(keeping: Set<String>) {
        flush()
        ensureTable()
        let stale = table.keys.contains { !keeping.contains($0) }
        guard stale || recordCount > table.count else { return }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        var out = Data()
        for (id, loc) in table where keeping.contains(id) {
            out.append(Self.encode(id, data[loc.off..<(loc.off + loc.len)]))
        }
        do { try out.write(to: url, options: .atomic) } catch { return }
        tableLoaded = false
        ensureTable()
    }

    // MARK: Read API (for step 3)
    func ids() -> Set<String> { flush(); ensureTable(); return Set(table.keys) }

    func data(for id: String) -> Data? {
        flush(); ensureTable()
        guard let loc = table[id], let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(loc.off))
        return try? h.read(upToCount: loc.len)
    }

    /// Batch read with a single file handle (nil for ids without a print).
    func datas(for ids: [String]) -> [Data?] {
        flush(); ensureTable()
        guard let h = try? FileHandle(forReadingFrom: url) else { return ids.map { _ in nil } }
        defer { try? h.close() }
        return ids.map { (id: String) -> Data? in
            guard let loc = table[id] else { return nil }
            try? h.seek(toOffset: UInt64(loc.off))
            return try? h.read(upToCount: loc.len)
        }
    }

    func observation(for id: String) -> VNFeaturePrintObservation? {
        data(for: id).flatMap { Self.observation(from: $0) }
    }

    /// Every stored print as archived Data keyed by localIdentifier.
    func allData() -> [String: Data] {
        flush(); ensureTable()
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [:] }
        var out: [String: Data] = [:]
        for (id, loc) in table { out[id] = Data(data[loc.off..<(loc.off + loc.len)]) }
        return out
    }

    nonisolated static func observation(from data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }

    nonisolated static func archive(_ obs: VNFeaturePrintObservation) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: obs, requiringSecureCoding: true)
    }
}
