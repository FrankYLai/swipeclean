import SwiftUI
import Photos
import UIKit

@MainActor
final class HomeModel: ObservableObject {
    @Published var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var totalCount: Int?
    @Published var monthCount: Int?
    @Published var recentCount: Int?
    @Published var oldestYear: Int?
    private var generation = 0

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
            let total = PHAsset.fetchAssets(with: Library.options(media: media, newestFirst: false)).count
            let pred = Library.monthPredicate(month: month, year: year) ?? NSPredicate(value: false)
            let m = PHAsset.fetchAssets(with: Library.options(media: media, extra: pred, newestFirst: false)).count
            let r = PHAsset.fetchAssets(with: Library.options(media: media, extra: Library.recentsPredicate(), newestFirst: false)).count
            await MainActor.run {
                guard gen == self.generation else { return }
                self.totalCount = total
                self.monthCount = m
                self.recentCount = r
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

struct HomeView: View {
    @StateObject private var model = HomeModel()
    @AppStorage("mediaFilter") private var mediaRaw: String = MediaFilter.photos.rawValue
    @Environment(\.scenePhase) private var scenePhase

    @State private var month = Calendar.current.component(.month, from: Date())
    @State private var year = Calendar.current.component(.year, from: Date())
    @State private var spec: DeckSpec?

    private var media: MediaFilter { MediaFilter(rawValue: mediaRaw) ?? .photos }
    private var currentYear: Int { Calendar.current.component(.year, from: Date()) }
    private var years: [Int] {
        let oldest = model.oldestYear ?? (currentYear - 20)
        let low = min(oldest, currentYear)
        return Array((low...currentYear).reversed())
    }

    var body: some View {
        NavigationStack {
            Group {
                switch model.status {
                case .authorized:
                    content
                case .notDetermined:
                    VStack(spacing: 16) {
                        Text("SwipeClean needs access to your photo library to let you review it.")
                            .multilineTextAlignment(.center)
                        Button("Allow Access") { Task { await model.requestAccess() } }
                            .buttonStyle(.borderedProminent)
                    }.padding()
                default:
                    VStack(spacing: 16) {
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
        }
        .onAppear {
            model.refreshStatus()
            if model.status == .notDetermined { Task { await model.requestAccess() } }
            onAccessReady()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshStatus(); onAccessReady() }
        }
        .onChange(of: model.status) { _, _ in onAccessReady() }
        .onChange(of: mediaRaw) { _, _ in refreshCounts() }
        .onChange(of: month) { _, _ in refreshCounts() }
        .onChange(of: year) { _, _ in refreshCounts() }
        .onChange(of: spec == nil) { _, closed in if closed { refreshCounts() } }
        .fullScreenCover(item: $spec) { s in
            ReviewView(spec: s)
        }
    }

    private func onAccessReady() {
        guard model.hasFullAccess else { return }
        model.loadOldestYear()
        refreshCounts()
    }

    private func refreshCounts() {
        model.refreshCounts(media: media, month: month, year: year)
    }

    private func countText(_ n: Int?) -> String {
        n.map { "\($0)" } ?? "..."
    }

    private func open(_ c: ReviewCategory) {
        spec = DeckSpec(category: c, media: media, month: month, year: year)
    }

    private var content: some View {
        List {
            Section {
                Picker("Media", selection: $mediaRaw) {
                    ForEach(MediaFilter.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
            }
            Section("Review") {
                HStack {
                    Picker("Month", selection: $month) {
                        ForEach(1...12, id: \.self) { Text(Calendar.current.monthSymbols[$0 - 1]).tag($0) }
                    }
                    Picker("Year", selection: $year) {
                        ForEach(years, id: \.self) { Text(String($0)).tag($0) }
                    }
                }
                .pickerStyle(.menu)
                row("Month", count: model.monthCount) { open(.month) }
                row("Random", count: model.totalCount.map { min($0, Library.randomCount) }) { open(.random) }
                row("Recents (14 days)", count: model.recentCount) { open(.recents) }
                row("All", count: model.totalCount) { open(.all) }
            }
        }
    }

    private func row(_ title: String, count: Int?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(countText(count)).foregroundColor(.secondary)
                Image(systemName: "chevron.right").font(.footnote).foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled((count ?? 0) == 0)
    }
}
