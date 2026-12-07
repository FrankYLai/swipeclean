import SwiftUI
import Photos
import AVFoundation
import UIKit

// MARK: - Tunable constants (from the approved spike)
private let tapMaxMovement: CGFloat = 10          // pt: total movement below this ...
private let tapMaxDuration: TimeInterval = 0.25   // s: ... and duration below this = TAP (undo)
private let swipeDistanceThreshold: CGFloat = 100 // pt: translation.width past this commits
private let swipePredictedThreshold: CGFloat = 250 // pt: predictedEndTranslation.width past this commits
private let labelFullOpacityDistance: CGFloat = 100
private let rotationDivisor: CGFloat = 20
private let flyOffDistance: CGFloat = 900
private let flyOffDuration: TimeInterval = 0.22
private let prefetchCount = 2

enum SwipeDecision { case delete, keep }

struct SwipeRecord { let id: String; let deckIndex: Int; let decision: SwipeDecision }

// MARK: - Deck model (read-only; trashing is done only via TrashService)
@MainActor
final class DeckModel: ObservableObject {
    private let result: PHFetchResult<PHAsset>
    /// Indices into `result`. Assets are fetched lazily from the result by index.
    @Published private(set) var positions: [Int]
    @Published private(set) var cursor = 0
    @Published private(set) var history: [SwipeRecord] = []
    @Published private(set) var deleteCount = 0
    @Published private(set) var keepCount = 0

    let imageManager = PHCachingImageManager()

    init(spec: DeckSpec) {
        let r = Library.fetch(for: spec)
        result = r
        if spec.category == .random {
            positions = RandomHistory.shared.pick(from: r, media: spec.media)
        } else {
            positions = Array(0..<r.count)
        }
    }

    var total: Int { positions.count }
    var current: PHAsset? { asset(at: cursor) }

    func asset(at deckIndex: Int) -> PHAsset? {
        guard deckIndex >= 0, deckIndex < positions.count else { return nil }
        return result.object(at: positions[deckIndex])
    }

    var markedIDs: Set<String> {
        Set(history.filter { $0.decision == .delete }.map { $0.id })
    }

    func mark(_ d: SwipeDecision) {
        guard let c = current else { return }
        history.append(SwipeRecord(id: c.localIdentifier, deckIndex: cursor, decision: d))
        cursor += 1
        if d == .delete { deleteCount += 1 } else { keepCount += 1 }
    }

    @discardableResult
    func undo() -> Bool {
        guard let last = history.popLast() else { return false }
        cursor -= 1
        if last.decision == .delete { deleteCount -= 1 } else { keepCount -= 1 }
        return true
    }

    /// Call after the marked items were successfully moved to Recently Deleted.
    func applyTrashed() {
        let gone = Set(history.filter { $0.decision == .delete }.map { $0.deckIndex })
        var kept: [Int] = []
        kept.reserveCapacity(positions.count - gone.count)
        for (i, p) in positions.enumerated() where !gone.contains(i) { kept.append(p) }
        positions = kept
        cursor -= gone.count
        history.removeAll()
        deleteCount = 0
        keepCount = 0
    }

    func clearHistory() {
        history.removeAll()
        deleteCount = 0
        keepCount = 0
    }

    func prefetch(size: CGSize) {
        var next: [PHAsset] = []
        for i in (cursor + 1)..<(cursor + 1 + prefetchCount) {
            if let a = asset(at: i), a.mediaType == .image { next.append(a) }
        }
        imageManager.stopCachingImagesForAllAssets()
        guard !next.isEmpty else { return }
        imageManager.startCachingImages(for: next, targetSize: size, contentMode: .aspectFit, options: Self.imageOptions())
    }

    static func imageOptions() -> PHImageRequestOptions {
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = true
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        return o
    }
}

// MARK: - Video layer (no controls)
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct LoopingPlayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerView {
        let v = PlayerLayerView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        uiView.playerLayer.player = player
    }
}

// MARK: - Media for one card
struct CardMediaView: View {
    let asset: PHAsset
    let size: CGSize
    let scale: CGFloat
    let manager: PHCachingImageManager

    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var endObserver: NSObjectProtocol?

    var body: some View {
        ZStack {
            Color.black
            if asset.mediaType == .video {
                if let player { LoopingPlayerView(player: player) }
            } else if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
            }
            if image == nil && player == nil { ProgressView().tint(.white) }
        }
        .onAppear { load() }
        .onDisappear {
            player?.pause()
            if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        }
    }

    private func load() {
        if asset.mediaType == .video {
            let o = PHVideoRequestOptions()
            o.isNetworkAccessAllowed = true
            manager.requestPlayerItem(forVideo: asset, options: o) { item, _ in
                guard let item else { return }
                DispatchQueue.main.async {
                    let p = AVPlayer(playerItem: item)
                    p.isMuted = true
                    endObserver = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
                        p.seek(to: .zero)
                        p.play()
                    }
                    player = p
                    p.play()
                }
            }
        } else {
            let target = CGSize(width: size.width * scale, height: size.height * scale)
            manager.requestImage(for: asset, targetSize: target, contentMode: .aspectFit,
                                 options: DeckModel.imageOptions()) { img, _ in
                if let img { DispatchQueue.main.async { image = img } }
            }
        }
    }
}

// MARK: - Review screen
struct ReviewView: View {
    let spec: DeckSpec
    @StateObject private var model: DeckModel
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss

    @State private var offset: CGFloat = 0
    @State private var dragStart: Date?
    @State private var maxMovement: CGFloat = 0
    @State private var animating = false
    @State private var showConfirm = false
    @State private var showDiscard = false
    @State private var errorText: String?
    @State private var deleting = false

    init(spec: DeckSpec) {
        self.spec = spec
        _model = StateObject(wrappedValue: DeckModel(spec: spec))
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack {
                    Color.black
                    if model.total == 0 {
                        Text("Nothing to review.")
                            .foregroundColor(.white).multilineTextAlignment(.center).padding()
                    } else if let asset = model.current {
                        card(asset: asset, size: geo.size)
                    } else {
                        summaryCard
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(dragGesture)
                .overlay(alignment: .top) { topOverlay.allowsHitTesting(false) }
                .clipped()
            }
            bottomBar
        }
        .background(Color.black.ignoresSafeArea())
        .alert("Delete \(model.deleteCount) marked?", isPresented: $showConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { performDelete() }
        }
        .alert("Delete failed", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
        .alert("Discard \(model.deleteCount) marks?", isPresented: $showDiscard) {
            Button("Stay", role: .cancel) {}
            Button("Discard", role: .destructive) { closeNow() }
        }
    }

    // MARK: pieces
    private func card(asset: PHAsset, size: CGSize) -> some View {
        ZStack {
            CardMediaView(asset: asset, size: size, scale: displayScale, manager: model.imageManager)
                .id(asset.localIdentifier)
                .allowsHitTesting(false)
            Text("DELETE")
                .font(.system(size: 44, weight: .heavy)).foregroundColor(.red)
                .padding(8).overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red, lineWidth: 4))
                .rotationEffect(.degrees(-12))
                .opacity(offset < 0 ? min(1, Double(-offset / labelFullOpacityDistance)) : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 90).padding(.trailing, 24)
                .allowsHitTesting(false)
            Text("KEEP")
                .font(.system(size: 44, weight: .heavy)).foregroundColor(.green)
                .padding(8).overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green, lineWidth: 4))
                .rotationEffect(.degrees(12))
                .opacity(offset > 0 ? min(1, Double(offset / labelFullOpacityDistance)) : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 90).padding(.leading, 24)
                .allowsHitTesting(false)
        }
        .offset(x: offset)
        .rotationEffect(.degrees(Double(offset / rotationDivisor)))
        .onAppear { model.prefetch(size: prefetchSize(size)) }
        .onChange(of: model.cursor) { _, _ in model.prefetch(size: prefetchSize(size)) }
    }

    private func prefetchSize(_ s: CGSize) -> CGSize {
        CGSize(width: s.width * displayScale, height: s.height * displayScale)
    }

    private var summaryCard: some View {
        VStack(spacing: 8) {
            Text("Reviewed \(model.total)")
                .font(.title.bold())
            Text("\(model.deleteCount) marked Delete, \(model.keepCount) Keep")
            Text("Tap to undo the last one").font(.footnote).foregroundColor(.gray)
        }
        .foregroundColor(.white)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.15)))
        .allowsHitTesting(false)
    }

    private var dateText: String {
        guard let d = model.current?.creationDate else { return "" }
        return d.formatted(date: .abbreviated, time: .shortened)
    }

    private var topOverlay: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(min(model.cursor + 1, model.total)) / \(model.total)")
                if !dateText.isEmpty {
                    Text(dateText).font(.caption).foregroundColor(.white.opacity(0.8))
                }
            }
            Spacer()
            Text("Delete \(model.deleteCount)").foregroundColor(.red)
            Text("Keep \(model.keepCount)").foregroundColor(.green)
        }
        .font(.subheadline.monospacedDigit().bold())
        .foregroundColor(.white)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.black.opacity(0.45))
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                if model.deleteCount > 0 { showDiscard = true } else { closeNow() }
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.headline)
                    .padding(.vertical, 12).padding(.horizontal, 8)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .accessibilityLabel("Close")

            Button {
                showConfirm = true
            } label: {
                Text("Delete \(model.deleteCount) marked")
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(model.deleteCount == 0 || deleting)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.black)
    }

    private func closeNow() {
        model.clearHistory()
        offset = 0
        dismiss()
    }

    // MARK: gesture (identical logic to the approved spike)
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                guard !animating else { return }
                if dragStart == nil { dragStart = v.time; maxMovement = 0 }
                maxMovement = max(maxMovement, hypot(v.translation.width, v.translation.height))
                if model.current != nil { offset = v.translation.width }
            }
            .onEnded { v in
                let start = dragStart ?? v.time
                dragStart = nil
                guard !animating else { return }
                let duration = v.time.timeIntervalSince(start)
                let movement = max(maxMovement, hypot(v.translation.width, v.translation.height))
                if movement < tapMaxMovement && duration < tapMaxDuration {
                    offset = 0
                    if model.undo() { UISelectionFeedbackGenerator().selectionChanged() }
                    return
                }
                guard model.current != nil else { offset = 0; return }
                let w = v.translation.width
                let p = v.predictedEndTranslation.width
                if w < -swipeDistanceThreshold || p < -swipePredictedThreshold {
                    commit(.delete)
                } else if w > swipeDistanceThreshold || p > swipePredictedThreshold {
                    commit(.keep)
                } else {
                    withAnimation(.spring()) { offset = 0 }
                }
            }
    }

    private func commit(_ d: SwipeDecision) {
        animating = true
        withAnimation(.easeOut(duration: flyOffDuration)) {
            offset = d == .delete ? -flyOffDistance : flyOffDistance
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + flyOffDuration) {
            model.mark(d)
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { offset = 0 }
            animating = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    /// Only reachable after our own "Delete N marked?" alert; the system prompt follows.
    private func performDelete() {
        let ids = model.markedIDs
        deleting = true
        Task {
            do {
                _ = try await TrashService.trash(localIdentifiers: ids)
                model.applyTrashed()
            } catch {
                errorText = error.localizedDescription
            }
            deleting = false
        }
    }
}
