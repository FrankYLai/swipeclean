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
    private let source: DeckSource
    /// Indices into `source`. Assets are fetched lazily from the source by index.
    @Published private(set) var positions: [Int]
    @Published private(set) var cursor = 0
    @Published private(set) var history: [SwipeRecord] = []
    @Published private(set) var deleteCount = 0
    @Published private(set) var keepCount = 0

    let imageManager = PHCachingImageManager()

    init(spec: DeckSpec) {
        let s = spec.makeSource()
        source = s
        if spec.shuffled {
            positions = RandomHistory.shared.pick(from: s, media: spec.media)
        } else {
            positions = Array(0..<s.count)
        }
    }

    var total: Int { positions.count }
    var current: PHAsset? { asset(at: cursor) }

    func asset(at deckIndex: Int) -> PHAsset? {
        guard deckIndex >= 0, deckIndex < positions.count else { return nil }
        return source.asset(at: positions[deckIndex])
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
    let muted: Bool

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
        .onChange(of: muted) { _, m in player?.isMuted = m }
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
                    p.isMuted = muted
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

// MARK: - Still image (used for the card peeking behind the current one; never plays video)
struct StillView: View {
    let asset: PHAsset
    let size: CGSize
    let scale: CGFloat
    let manager: PHCachingImageManager
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.black
            if let image { Image(uiImage: image).resizable().aspectRatio(contentMode: .fit) }
        }
        .onAppear {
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
    @State private var muted = true

    private let cardRadius: CGFloat = 24

    init(spec: DeckSpec) {
        self.spec = spec
        _model = StateObject(wrappedValue: DeckModel(spec: spec))
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                VStack(spacing: 8) {
                    hud
                    GeometryReader { area in
                        ZStack {
                            if model.total == 0 {
                                emptyState
                            } else if let asset = model.current {
                                cardStack(asset: asset, area: area.size)
                            } else {
                                summaryCard
                            }
                        }
                        .frame(width: area.size.width, height: area.size.height)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(dragGesture)
            }
            bottomBar
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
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
    private func cardStack(asset: PHAsset, area: CGSize) -> some View {
        let cardSize = CGSize(width: max(area.width - 32, 1), height: max(area.height - 16, 1))
        let progress = min(1, abs(offset) / labelFullOpacityDistance)
        let glow: Color = offset < 0 ? .red : .green
        let shape = RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
        return ZStack {
            if let next = model.asset(at: model.cursor + 1) {
                StillView(asset: next, size: cardSize, scale: displayScale, manager: model.imageManager)
                    .id(next.localIdentifier)
                    .frame(width: cardSize.width, height: cardSize.height)
                    .clipShape(shape)
                    .scaleEffect(0.95 + 0.05 * progress)
                    .offset(y: 12 * (1 - progress))
                    .opacity(0.75 + 0.25 * progress)
                    .allowsHitTesting(false)
            }
            ZStack {
                CardMediaView(asset: asset, size: cardSize, scale: displayScale,
                              manager: model.imageManager, muted: muted)
                    .id(asset.localIdentifier)
                    .allowsHitTesting(false)
                stamp("DELETE", color: .red, angle: -12, alignment: .topTrailing,
                      opacity: offset < 0 ? Double(progress) : 0)
                stamp("KEEP", color: .green, angle: 12, alignment: .topLeading,
                      opacity: offset > 0 ? Double(progress) : 0)
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(glow.opacity(Double(progress)), lineWidth: 5)
                    .shadow(color: glow.opacity(Double(progress) * 0.8), radius: 16)
            )
            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            .offset(x: offset)
            .rotationEffect(.degrees(Double(offset / rotationDivisor)))
        }
        .frame(width: area.width, height: area.height)
        .onAppear { model.prefetch(size: prefetchSize(cardSize)) }
        .onChange(of: model.cursor) { _, _ in model.prefetch(size: prefetchSize(cardSize)) }
    }

    private func stamp(_ text: String, color: Color, angle: Double, alignment: Alignment, opacity: Double) -> some View {
        Text(text)
            .font(.system(.largeTitle, design: .rounded).weight(.heavy))
            .foregroundColor(color)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(color, lineWidth: 4))
            .rotationEffect(.degrees(angle))
            .opacity(opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .padding(.top, 36).padding(.horizontal, 20)
            .allowsHitTesting(false)
    }

    private func prefetchSize(_ s: CGSize) -> CGSize {
        CGSize(width: s.width * displayScale, height: s.height * displayScale)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Nothing to review.").font(.headline)
        }
        .padding()
        .allowsHitTesting(false)
    }

    private var summaryCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 54)).foregroundStyle(.green)
            Text("All reviewed").font(.title2.bold())
            Text("\(model.total) \(model.total == 1 ? "item" : "items")")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                summaryStat(model.deleteCount, "Delete", "trash.fill", .red)
                summaryStat(model.keepCount, "Keep", "checkmark", .green)
            }
            Text(model.deleteCount > 0 ? "Use the Delete button below to remove the marked items."
                                       : "Nothing is marked for deletion.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Text("Tap anywhere to undo the last one")
                .font(.footnote).foregroundStyle(.tertiary)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 14, y: 6)
        .padding(.horizontal, 16)
        .allowsHitTesting(false)
    }

    private func summaryStat(_ n: Int, _ label: String, _ symbol: String, _ color: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(color)
            Text("\(n)").font(.title.bold().monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var dateText: String {
        guard let d = model.current?.creationDate else { return " " }
        return d.formatted(date: .abbreviated, time: .shortened)
    }

    private var captionText: String? {
        guard let id = model.current?.localIdentifier else { return nil }
        return spec.caption?(id)
    }

    private var progressFraction: Double {
        model.total > 0 ? min(1, Double(model.cursor) / Double(model.total)) : 0
    }

    private func pill(_ symbol: String, _ n: Int, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text("\(n)").contentTransition(.numericText(value: Double(n)))
        }
        .font(.footnote.weight(.bold).monospacedDigit())
        .foregroundStyle(color)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(color.opacity(0.16), in: Capsule())
        .animation(.snappy, value: n)
    }

    private var hud: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("\(min(model.cursor + 1, model.total)) / \(model.total)")
                    .font(.subheadline.monospacedDigit().bold())
                Spacer()
                pill("trash.fill", model.deleteCount, .red)
                pill("checkmark", model.keepCount, .green)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(Color.accentColor)
                        .frame(width: g.size.width * progressFraction)
                        .animation(.snappy, value: model.cursor)
                }
            }
            .frame(height: 4)
            if let c = captionText {
                Text(c)
                    .font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(dateText)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.top, 8)
        .allowsHitTesting(false)
    }

    private var bottomBar: some View {
        HStack {
            Button {
                if model.deleteCount > 0 { showDiscard = true } else { closeNow() }
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.headline)
                    .frame(width: 48, height: 48)
                    .background(.regularMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")

            Spacer()

            Button {
                showConfirm = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "trash.fill")
                    Text("Delete \(model.deleteCount)")
                        .contentTransition(.numericText(value: Double(model.deleteCount)))
                }
                .font(.headline.monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 24).padding(.vertical, 14)
                .background(Color.red, in: Capsule())
                .shadow(color: .red.opacity(0.4), radius: 10, y: 4)
            }
            .buttonStyle(.plain)
            .disabled(model.deleteCount == 0 || deleting)
            .opacity(model.deleteCount == 0 ? 0.4 : 1)
            .animation(.snappy, value: model.deleteCount)
            .accessibilityLabel("Delete \(model.deleteCount) marked")

            Spacer()

            if model.current?.mediaType == .video {
                Button {
                    muted.toggle()
                    if !muted { try? AVAudioSession.sharedInstance().setCategory(.playback) }
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.headline)
                        .frame(width: 48, height: 48)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            } else {
                Color.clear.frame(width: 48, height: 48)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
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
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { offset = 0 }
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
                await ScanIndex.shared.remove(ids: ids)
                await SimilarController.shared.remove(ids: ids)
            } catch {
                errorText = error.localizedDescription
            }
            deleting = false
        }
    }
}
