import Photos
import UIKit
import Vision

// MARK: - Per-asset Vision analysis (read-only; everything stays on device)

enum VisionScanner {
    static let imageSide: CGFloat = 384
    static let minLabelConfidence: Float = 0.1
    static let maxLabels = 15
    static let ocrTriggerConfidence: Float = 0.2
    static let documentLabelConfidence: Float = 0.4
    static let documentTextObservations = 8
    static let receiptPriceMatches = 3

    /// Labels whose presence suggests documents (isDocument at >= 0.4).
    static let documentLabels = ["document", "paper", "text", "receipt", "handwriting", "menu", "writing"]
    /// Labels that trigger OCR (>= 0.2); a screenshot also triggers it.
    static let ocrLabels = documentLabels + ["screenshot"]
    static let receiptKeywords = ["total", "subtotal", "tax", "receipt", "change", "cash",
                                  "visa", "mastercard", "amount", "balance"]
    private static let priceRegex = try? NSRegularExpression(pattern: #"\d+[.,]\d{2}"#)

    struct Outcome {
        let id: String
        let entry: ScanEntry?
        let featurePrint: Data?
    }

    static func labelMatches(_ id: String, _ keys: [String]) -> Bool {
        let padded = "_" + id + "_"
        return keys.contains { padded.contains("_" + $0 + "_") }
    }

    static func scan(_ asset: PHAsset) async -> Outcome {
        let id = asset.localIdentifier
        guard let cg = await requestImage(asset) else { return Outcome(id: id, entry: nil, featurePrint: nil) }
        let isPhoto = asset.mediaType == .image
        let isScreenshot = asset.mediaSubtypes.contains(.photoScreenshot)

        var labels: [LabelScore] = []
        var faces = 0
        var failed = false

        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let classify = VNClassifyImageRequest()
        let faceReq = VNDetectFaceRectanglesRequest()
        do {
            try handler.perform([classify, faceReq])
            labels = (classify.results ?? [])
                .filter { $0.confidence >= minLabelConfidence }
                .sorted { $0.confidence > $1.confidence }
                .prefix(maxLabels)
                .map { LabelScore(id: $0.identifier, confidence: $0.confidence) }
            faces = faceReq.results?.count ?? 0
        } catch {
            failed = true
        }

        var print: Data?
        if isPhoto && !failed {
            let fpReq = VNGenerateImageFeaturePrintRequest()
            if (try? handler.perform([fpReq])) != nil, let obs = fpReq.results?.first {
                print = FeaturePrintStore.archive(obs)
            }
        }

        var isDocument = labels.contains { $0.confidence >= documentLabelConfidence && labelMatches($0.id, documentLabels) }
        var isReceipt = false
        let wantsOCR = !failed && (isScreenshot ||
            labels.contains { $0.confidence >= ocrTriggerConfidence && labelMatches($0.id, ocrLabels) })
        if wantsOCR {
            let ocr = VNRecognizeTextRequest()
            ocr.recognitionLevel = .fast
            ocr.usesLanguageCorrection = false
            if (try? handler.perform([ocr])) != nil {
                let obs = ocr.results ?? []
                if obs.count >= documentTextObservations { isDocument = true }
                let text = obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                let lower = text.lowercased()
                let prices = priceRegex?.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) ?? 0
                if prices >= receiptPriceMatches && receiptKeywords.contains(where: { lower.contains($0) }) {
                    isReceipt = true
                }
            }
        }

        let entry = ScanEntry(mediaType: asset.mediaType.rawValue,
                              creationDate: asset.creationDate,
                              modificationDate: asset.modificationDate,
                              labels: labels, faceCount: faces,
                              isDocument: isDocument, isReceipt: isReceipt)
        return Outcome(id: id, entry: entry, featurePrint: print)
    }

    private final class Once { var done = false }

    /// ~384 px image (photo, or the poster frame of a video). Local only; never touches the network.
    private static func requestImage(_ asset: PHAsset) async -> CGImage? {
        await withCheckedContinuation { (cont: CheckedContinuation<CGImage?, Never>) in
            let o = PHImageRequestOptions()
            o.deliveryMode = .highQualityFormat
            o.isNetworkAccessAllowed = false
            o.resizeMode = .fast
            o.isSynchronous = false
            let once = Once()
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: imageSide, height: imageSide),
                contentMode: .aspectFit, options: o) { img, info in
                if once.done { return }
                let degraded = (info?[PHImageResultIsDegradedKey] as? NSNumber)?.boolValue ?? false
                if degraded && img != nil { return }
                once.done = true
                cont.resume(returning: img?.cgImage)
            }
        }
    }
}

// MARK: - Scan controller (UI state + background Task)

@MainActor
final class ScanController: ObservableObject {
    static let shared = ScanController()
    static let concurrency = 3
    static let saveEvery = 200

    enum Phase { case idle, scanning, paused, done }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var lastScan: Date?
    /// Bumped whenever new results were persisted; Home refreshes detected categories on change.
    @Published private(set) var revision = 0

    private var task: Task<Void, Never>?
    private var runID = 0
    private var userPaused = false

    func startIfNeeded() {
        guard !userPaused, phase != .scanning else { return }
        start(force: false)
    }

    func pause() {
        userPaused = true
        runID += 1
        task?.cancel()
        phase = .paused
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func resume() {
        userPaused = false
        start(force: false)
    }

    func rescan() {
        userPaused = false
        start(force: true)
    }

    /// App went to background: stop quietly; the next foreground resumes automatically.
    func suspendForBackground() {
        guard phase == .scanning else { return }
        runID += 1
        task?.cancel()
        phase = .idle
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func start(force: Bool) {
        task?.cancel()
        runID += 1
        let id = runID
        task = Task { [weak self] in
            await self?.run(id: id, force: force)
        }
    }

    private func isCurrent(_ id: Int) -> Bool { id == runID && !Task.isCancelled }

    private func run(id: Int, force: Bool) async {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        let index = ScanIndex.shared
        lastScan = await index.lastScanDate()

        // Plan off the main thread: enumerate library, prune, work out what needs scanning.
        let planned = await Task.detached(priority: .utility) { () -> (PHFetchResult<PHAsset>, [Int], Int)? in
            let o = PHFetchOptions()
            o.predicate = MediaFilter.all.predicate
            o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: o)
            var items: [ScanIndex.Item] = []
            items.reserveCapacity(result.count)
            result.enumerateObjects { a, _, _ in
                items.append(.init(id: a.localIdentifier, creationDate: a.creationDate,
                                   modificationDate: a.modificationDate))
            }
            let p = await ScanIndex.shared.plan(items: items, force: force)
            return (result, p.todo, p.alreadyDone)
        }.value

        guard isCurrent(id), let (result, todo, already) = planned else { return }
        total = result.count
        done = already
        revision += 1

        if todo.isEmpty {
            if lastScan == nil || force {
                await index.flush(completedAt: Date())
                lastScan = await index.lastScanDate()
            }
            phase = .done
            return
        }

        phase = .scanning
        UIApplication.shared.isIdleTimerDisabled = true
        var sinceSave = 0
        var cursor = 0

        await withTaskGroup(of: VisionScanner.Outcome.self) { group in
            func nextAsset() -> PHAsset? {
                guard !Task.isCancelled, cursor < todo.count else { return nil }
                defer { cursor += 1 }
                return result.object(at: todo[cursor])
            }
            for _ in 0..<Self.concurrency {
                guard let a = nextAsset() else { break }
                group.addTask(priority: .utility) { await VisionScanner.scan(a) }
            }
            while let out = await group.next() {
                if let e = out.entry {
                    await index.put(id: out.id, entry: e, featurePrint: out.featurePrint)
                    sinceSave += 1
                }
                if isCurrent(id) { done = min(total, done + 1) }
                if sinceSave >= Self.saveEvery {
                    await index.flush()
                    sinceSave = 0
                    if isCurrent(id) { revision += 1 }
                }
                if let a = nextAsset() {
                    group.addTask(priority: .utility) { await VisionScanner.scan(a) }
                }
            }
        }

        let finished = isCurrent(id) && cursor >= todo.count
        await index.flush(completedAt: finished ? Date() : nil)
        guard id == runID else { return }   // superseded by pause / restart: they manage state
        revision += 1
        if finished {
            lastScan = await index.lastScanDate()
            phase = .done
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }
}
