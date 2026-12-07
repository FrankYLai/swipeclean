import SwiftUI
import Photos
import UIKit

@MainActor
final class HomeModel: ObservableObject {
    @Published var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    /// Per-card count + cover; a missing key means "still loading".
    @Published var infos: [ReviewCategory: CardInfo] = [:]
    @Published var loaded = false
    @Published var oldestYear: Int?
    @Published var detected = DetectedSnapshot.empty
    @Published var detectedLoaded = false
    private var generation = 0
    private var detectedGeneration = 0

    static let smartAlbums: [SmartAlbum] = SmartAlbum.allCases.filter { $0.isAvailable }
    static let allCards: [ReviewCategory] =
        [.month, .random, .recents, .all] + smartAlbums.map { .smart($0) }

    var hasFullAccess: Bool { status == .authorized }

    func refreshStatus() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func requestAccess() async {
        let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        status = s
    }

    func refreshCounts(media: MediaFilter, month: Int, year: Int) {
        guard hasFullAccess else { return }
        generation += 1
        let gen = generation
        Task.detached(priority: .userInitiated) {
            var out: [ReviewCategory: CardInfo] = [:]
            for c in HomeModel.allCards {
                out[c] = Library.info(c, media: media, month: month, year: year)
            }
            let result = out
            await MainActor.run {
                guard gen == self.generation else { return }
                self.infos = result
                self.loaded = true
            }
        }
    }

    func refreshDetected(media: MediaFilter) {
        guard hasFullAccess else { return }
        detectedGeneration += 1
        let gen = detectedGeneration
        Task.detached(priority: .userInitiated) {
            let entries = await ScanIndex.shared.snapshotEntries()
            let snap = Detected.compute(media: media, entries: entries)
            await MainActor.run {
                guard gen == self.detectedGeneration else { return }
                self.detected = snap
                self.detectedLoaded = true
            }
        }
    }

    func loadOldestYear() {
        guard hasFullAccess else { return }
        Task.detached(priority: .userInitiated) {
            let o = PHFetchOptions()
            o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            o.fetchLimit = 1
            let first = PHAsset.fetchAssets(with: o).firstObject
            let year = first?.creationDate.map { Calendar.current.component(.year, from: $0) }
            await MainActor.run { self.oldestYear = year }
        }
    }
}

// MARK: - Small UI helpers
private enum HomeImages {
    static let manager = PHCachingImageManager()
}

private struct Shimmer: ViewModifier {
    @State private var on = false
    func body(content: Content) -> some View {
        content
            .opacity(on ? 0.35 : 1)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

private struct CoverImage: View {
    let asset: PHAsset?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .task(id: asset?.localIdentifier) { load() }
    }

    private func load() {
        guard let asset else { image = nil; return }
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = true
        HomeImages.manager.requestImage(for: asset, targetSize: CGSize(width: 480, height: 480),
                                        contentMode: .aspectFill, options: o) { img, _ in
            if let img {
                DispatchQueue.main.async { withAnimation(.easeIn(duration: 0.2)) { image = img } }
            }
        }
    }
}

private struct HomeCardView: View {
    let title: String
    var subtitle: String?
    let symbol: String
    let tint: Color
    let info: CardInfo?   // nil = loading
    var placeholder = false
    var countOverride: String?
    var loadingText: String?   // shown (unredacted, shimmering) while info == nil

    private var countText: String {
        if info == nil, let loadingText { return loadingText }
        if let countOverride { return countOverride }
        guard let n = info?.count else { return "000 items" }
        return "\(n) \(n == 1 ? "item" : "items")"
    }

    var body: some View {
        Color.clear
            .aspectRatio(1.05, contentMode: .fit)
            .background(
                LinearGradient(colors: [tint.opacity(0.85), tint.opacity(0.4)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .overlay { CoverImage(asset: info?.cover) }
            .overlay(
                LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
            )
            .overlay(alignment: .topLeading) {
                Image(systemName: symbol)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .padding(12)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                    if let subtitle {
                        Text(subtitle).font(.caption).opacity(0.85).lineLimit(1)
                    }
                    Text(countText)
                        .font(.caption.weight(.medium))
                        .opacity(0.85)
                        .redacted(reason: info == nil && loadingText == nil ? .placeholder : [])
                        .modifier(ShimmerIf(active: info == nil))
                }
                .foregroundStyle(.white)
                .padding(12)
                .redacted(reason: placeholder ? .placeholder : [])
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct ShimmerIf: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active { content.modifier(Shimmer()) } else { content }
    }
}

// MARK: - Home
struct HomeView: View {
    @StateObject private var model = HomeModel()
    @ObservedObject private var scan = ScanController.shared
    @ObservedObject private var similar = SimilarController.shared
    @State private var showLabels = false
    @AppStorage("mediaFilter") private var mediaRaw: String = MediaFilter.photos.rawValue
    @Environment(\.scenePhase) private var scenePhase

    @State private var month = Calendar.current.component(.month, from: Date())
    @State private var year = Calendar.current.component(.year, from: Date())
    @State private var spec: DeckSpec?
    @State private var showMonthSheet = false
    @State private var pendingMonthOpen = false

    private var media: MediaFilter { MediaFilter(rawValue: mediaRaw) ?? .photos }
    private var currentYear: Int { Calendar.current.component(.year, from: Date()) }
    private var years: [Int] {
        let oldest = model.oldestYear ?? (currentYear - 20)
        let low = min(oldest, currentYear)
        return Array((low...currentYear).reversed())
    }
    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        NavigationStack {
            Group {
                switch model.status {
                case .authorized:
                    content
                case .notDetermined:
                    VStack(spacing: 16) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 48)).foregroundStyle(.tint)
                        Text("SwipeClean needs access to your photo library to let you review it.")
                            .multilineTextAlignment(.center)
                        Button("Allow Access") { Task { await model.requestAccess() } }
                            .buttonStyle(.borderedProminent)
                    }.padding()
                default:
                    VStack(spacing: 16) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 48)).foregroundStyle(.tint)
                        Text(model.status == .limited
                             ? "SwipeClean needs Full Access to your photo library. Limited access is not enough."
                             : "SwipeClean cannot read your photo library. Allow Full Access in Settings.")
                            .multilineTextAlignment(.center)
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }.padding()
                }
            }
            .navigationTitle("SwipeClean")
            .navigationBarTitleDisplayMode(.large)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
        }
        .onAppear {
            model.refreshStatus()
            if model.status == .notDetermined { Task { await model.requestAccess() } }
            onAccessReady()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshStatus(); onAccessReady() }
            else if phase == .background { scan.suspendForBackground() }
        }
        .onChange(of: scan.revision) { _, _ in
            model.refreshDetected(media: media)
            similar.schedule()
        }
        .onChange(of: scan.phase) { _, p in if p == .done { similar.schedule() } }
        .onChange(of: model.status) { _, _ in onAccessReady() }
        .onChange(of: mediaRaw) { _, _ in refreshCounts() }
        .onChange(of: month) { _, _ in refreshCounts() }
        .onChange(of: year) { _, _ in refreshCounts() }
        .onChange(of: spec == nil) { _, closed in if closed { refreshCounts() } }
        .navigationDestination(isPresented: $showLabels) {
            LabelListView(labels: model.detected.labels) { l in
                let ids = model.detected.labelIDs[l.id] ?? []
                spec = DeckSpec.identifiers(title: l.name, media: media, ids: ids)
            }
        }
        .fullScreenCover(item: $spec) { s in
            ReviewView(spec: s)
        }
        .sheet(isPresented: $showMonthSheet, onDismiss: {
            if pendingMonthOpen { pendingMonthOpen = false; open(.month) }
        }) {
            monthSheet
        }
    }

    private func onAccessReady() {
        guard model.hasFullAccess else { return }
        model.loadOldestYear()
        refreshCounts()
        scan.startIfNeeded()
        similar.schedule()
    }

    private func refreshCounts() {
        model.refreshCounts(media: media, month: month, year: year)
        model.refreshDetected(media: media)
    }

    private func open(_ c: ReviewCategory) {
        spec = Library.spec(c, media: media, month: month, year: year)
    }

    private func tap(_ c: ReviewCategory) {
        if c == .month { showMonthSheet = true } else { open(c) }
    }

    // MARK: content
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("Media", selection: $mediaRaw) {
                    ForEach(MediaFilter.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .labelsHidden()

                ScanStatusCard(scan: scan)

                sectionHeader("Review")
                LazyVGrid(columns: columns, spacing: 14) {
                    cardButton(.month, title: "Month",
                               subtitle: "\(Calendar.current.monthSymbols[month - 1]) \(year)",
                               symbol: "calendar", tint: .blue)
                    cardButton(.random, title: "Random", symbol: "dice.fill", tint: .purple)
                    cardButton(.recents, title: "Recents", subtitle: "Last \(Library.recentDays) days",
                               symbol: "clock.fill", tint: .orange)
                    cardButton(.all, title: "All", subtitle: "Newest first",
                               symbol: "photo.stack.fill", tint: .teal)
                }

                sectionHeader("Smart albums")
                if !model.loaded {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(0..<4, id: \.self) { _ in
                            HomeCardView(title: "Smart album", symbol: "sparkles", tint: .gray,
                                         info: nil, placeholder: true)
                        }
                    }
                } else if visibleSmart.isEmpty {
                    Text("No smart albums with items for this filter.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(visibleSmart, id: \.self) { a in
                            cardButton(.smart(a), title: a.title, symbol: a.symbol, tint: smartTint(a))
                        }
                    }
                }

                sectionHeader("Detected")
                detectedSection
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    // MARK: detected (on-device Vision scan)
    private var visibleDetected: [DetectedKind] {
        DetectedKind.allCases.filter { (model.detected.ids[$0]?.count ?? 0) > 0 }
    }

    private func detectedTint(_ k: DetectedKind) -> Color {
        switch k {
        case .people: return .pink
        case .food: return .orange
        case .pets: return .brown
        case .documents: return .indigo
        case .receipts: return .green
        }
    }

    private enum GroupCardState { case ready, loading, hidden }

    private func groupState(_ groups: [[String]]) -> GroupCardState {
        if media == .videos { return .hidden }
        if !groups.isEmpty { return .ready }
        if similar.busy || similar.computing || scan.phase == .scanning || scan.phase == .idle { return .loading }
        return .hidden
    }

    private func openGroups(_ title: String, _ groups: [[String]]) {
        var ids: [String] = []
        var captions: [String: String] = [:]
        for (g, members) in groups.enumerated() {
            for (k, id) in members.enumerated() {
                ids.append(id)
                captions[id] = "Group \(g + 1) of \(groups.count) \u{00B7} \(k + 1) of \(members.count)"
            }
        }
        var s = DeckSpec.identifiers(title: title, media: media, ids: ids)
        s.caption = { captions[$0] }
        spec = s
    }

    @ViewBuilder
    private func groupCard(_ title: String, symbol: String, tint: Color,
                           groups: [[String]], cover: PHAsset?) -> some View {
        switch groupState(groups) {
        case .ready:
            let n = groups.reduce(0) { $0 + $1.count }
            Button { openGroups(title, groups) } label: {
                HomeCardView(title: title,
                             subtitle: "\(groups.count) \(groups.count == 1 ? "group" : "groups")"
                                + (similar.computing ? " \u{00B7} updating" : ""),
                             symbol: symbol, tint: tint, info: CardInfo(count: n, cover: cover))
            }
            .buttonStyle(PressScaleStyle())
        case .loading:
            HomeCardView(title: title, symbol: symbol, tint: tint, info: nil,
                         loadingText: similar.computing
                            ? "Analyzing \(Int(similar.progress * 100))%"
                            : "Waiting for scan")
        case .hidden:
            EmptyView()
        }
    }

    private var anyGroupCard: Bool {
        groupState(similar.similar) != .hidden || groupState(similar.duplicates) != .hidden
    }

    @ViewBuilder
    private var detectedSection: some View {
        let labels = model.detected.labels
        if !model.detectedLoaded {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(0..<4, id: \.self) { _ in
                    HomeCardView(title: "Detected", symbol: "sparkles", tint: .gray,
                                 info: nil, placeholder: true)
                }
            }
        } else if visibleDetected.isEmpty && labels.isEmpty && !anyGroupCard {
            Text(scan.phase == .done
                 ? "Nothing detected for this filter."
                 : "Results appear here as photos are scanned.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(visibleDetected, id: \.self) { k in
                    Button {
                        let ids = model.detected.ids[k] ?? []
                        spec = DeckSpec.identifiers(title: k.title, media: media, ids: ids)
                    } label: {
                        HomeCardView(title: k.title, symbol: k.symbol, tint: detectedTint(k),
                                     info: model.detected.info(k))
                    }
                    .buttonStyle(PressScaleStyle())
                }
                groupCard("Similar", symbol: "square.on.square", tint: .cyan,
                          groups: similar.similar, cover: similar.similarCover)
                groupCard("Duplicates", symbol: "doc.on.doc.fill", tint: .red,
                          groups: similar.duplicates, cover: similar.duplicateCover)
                if !labels.isEmpty {
                    Button { showLabels = true } label: {
                        HomeCardView(title: "All labels", symbol: "tag.fill", tint: .purple,
                                     info: CardInfo(count: labels.count, cover: model.detected.labelsCover),
                                     countOverride: "\(labels.count) \(labels.count == 1 ? "label" : "labels")")
                    }
                    .buttonStyle(PressScaleStyle())
                }
            }
        }
    }

    private var visibleSmart: [SmartAlbum] {
        HomeModel.smartAlbums.filter { (model.infos[.smart($0)]?.count ?? 0) > 0 }
    }

    private func smartTint(_ a: SmartAlbum) -> Color {
        switch a {
        case .favorites: return .pink
        case .screenshots: return .indigo
        case .selfies, .portrait: return .mint
        case .livePhotos, .animated: return .yellow
        case .slomo, .timelapse, .cinematic: return .brown
        default: return .cyan
        }
    }

    private func sectionHeader(_ t: String) -> some View {
        Text(t).font(.title3.bold()).padding(.top, 4)
    }

    private func cardButton(_ c: ReviewCategory, title: String, subtitle: String? = nil,
                            symbol: String, tint: Color) -> some View {
        let info = model.infos[c]
        let empty = (info?.count ?? 0) == 0
        return Button { tap(c) } label: {
            HomeCardView(title: title, subtitle: subtitle, symbol: symbol, tint: tint, info: info)
        }
        .buttonStyle(PressScaleStyle())
        .disabled(empty)
        .opacity(info != nil && empty ? 0.5 : 1)
    }

    // MARK: month sheet
    private var monthSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                HStack(spacing: 0) {
                    Picker("Month", selection: $month) {
                        ForEach(1...12, id: \.self) { Text(Calendar.current.monthSymbols[$0 - 1]).tag($0) }
                    }
                    .pickerStyle(.wheel)
                    Picker("Year", selection: $year) {
                        ForEach(years, id: \.self) { Text(String($0)).tag($0) }
                    }
                    .pickerStyle(.wheel)
                }
                .frame(maxHeight: 180)

                let n = model.infos[.month]?.count
                Text(n.map { "\($0) \($0 == 1 ? "item" : "items")" } ?? "Counting...")
                    .font(.subheadline).foregroundStyle(.secondary)

                Button {
                    pendingMonthOpen = true
                    showMonthSheet = false
                } label: {
                    Text("Review").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled((n ?? 0) == 0)
            }
            .padding()
            .navigationTitle("Choose month")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showMonthSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Scan status card
private struct ScanStatusCard: View {
    @ObservedObject var scan: ScanController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch scan.phase {
            case .scanning, .paused:
                Text(scan.phase == .scanning
                     ? "Scanning photos on device\u{2026} \(scan.done.formatted()) / \(scan.total.formatted())"
                     : "Scan paused \u{2014} \(scan.done.formatted()) / \(scan.total.formatted())")
                    .font(.subheadline.weight(.medium))
                ProgressView(value: Double(scan.done), total: Double(max(scan.total, 1)))
                HStack {
                    Text("Recognition runs on this iPhone only.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if scan.phase == .scanning {
                        Button("Pause") { scan.pause() }.buttonStyle(.bordered)
                    } else {
                        Button("Resume") { scan.resume() }.buttonStyle(.borderedProminent)
                    }
                }
            case .done:
                HStack(spacing: 6) {
                    Text("Scanned \(scan.total.formatted()) items \u{00B7}")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Rescan") { scan.rescan() }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderless)
                    Spacer()
                }
            case .idle:
                HStack {
                    ProgressView()
                    Text("Preparing scan\u{2026}").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .padding(scan.phase == .done ? 4 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(scan.phase == .done ? Color.clear : Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - All labels
struct LabelListView: View {
    let labels: [LabelCount]
    let onSelect: (LabelCount) -> Void
    @State private var query = ""

    private var filtered: [LabelCount] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? labels : labels.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List(filtered) { l in
            Button { onSelect(l) } label: {
                HStack {
                    Text(l.name).foregroundStyle(.primary)
                    Spacer()
                    Text("\(l.count)").foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .overlay {
            if filtered.isEmpty { Text("No labels").foregroundStyle(.secondary) }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search labels")
        .navigationTitle("All labels")
        .navigationBarTitleDisplayMode(.inline)
    }
}
