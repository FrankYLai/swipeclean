import SwiftUI
import Photos

struct TestItem: Identifiable {
    let id: String
    let asset: PHAsset
    var isVideo: Bool { asset.mediaType == .video }
}

@MainActor
final class TrashTestModel: ObservableObject {
    @Published var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var items: [TestItem] = []
    @Published var message: String = ""
    @Published var busy = false

    func refreshStatus() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .authorized { refreshItems() }
    }

    func requestAccess() {
        Task {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            if status == .authorized { refreshItems() }
        }
    }

    func refreshItems() {
        let recorded = TestAssetFactory.recordedIDs()
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", TestAssetFactory.albumTitle)
        guard let album = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: opts).firstObject else {
            items = []
            return
        }
        var found: [TestItem] = []
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { a, _, _ in
            if recorded.contains(a.localIdentifier) { found.append(TestItem(id: a.localIdentifier, asset: a)) }
        }
        items = found
    }

    /// Drop recorded IDs that no longer resolve to fetchable assets.
    func pruneRecorded() {
        let recorded = TestAssetFactory.recordedIDs()
        if recorded.isEmpty { return }
        let res = PHAsset.fetchAssets(withLocalIdentifiers: Array(recorded), options: nil)
        var alive = Set<String>()
        res.enumerateObjects { a, _, _ in alive.insert(a.localIdentifier) }
        TestAssetFactory.setRecordedIDs(recorded.intersection(alive))
    }

    func generatePhoto() {
        run("Photo created") { _ = try await TestAssetFactory.generatePhoto() }
    }

    func generateVideo() {
        run("Video created") { _ = try await TestAssetFactory.generateVideo() }
    }

    func trash() {
        busy = true
        message = ""
        Task {
            do {
                let n = try await TrashService.trashTestItems()
                message = "Trashed \(n) item(s). They are in Recently Deleted."
            } catch {
                let e = error as NSError
                message = "Trash failed: domain=\(e.domain) code=\(e.code) \(e.localizedDescription)"
            }
            pruneRecorded()
            refreshItems()
            busy = false
        }
    }

    private func run(_ ok: String, _ work: @escaping () async throws -> Void) {
        busy = true
        message = ""
        Task {
            do {
                try await work()
                message = ok
            } catch {
                let e = error as NSError
                message = "Error: domain=\(e.domain) code=\(e.code) \(e.localizedDescription)"
            }
            refreshItems()
            busy = false
        }
    }
}

struct ThumbView: View {
    let asset: PHAsset
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.gray.opacity(0.2)
            if let image = image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: 56, height: 56)
        .clipped()
        .task {
            let o = PHImageRequestOptions()
            o.deliveryMode = .opportunistic
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 168, height: 168),
                                                  contentMode: .aspectFill, options: o) { img, _ in
                if let img = img { Task { @MainActor in image = img } }
            }
        }
    }
}

struct TrashTestView: View {
    @StateObject private var model = TrashTestModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirm = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Trash test").font(.title2).bold()
                Text("Authorization: \(statusName)").font(.system(.body, design: .monospaced))

                Text("Only items this app generated in the 'SwipeClean-Test' album can be trashed. Trashed items go to Recently Deleted.")
                    .font(.footnote).foregroundColor(.secondary)

                if model.status == .authorized {
                    Button("Generate test photo") { model.generatePhoto() }
                        .buttonStyle(.borderedProminent).disabled(model.busy)
                    Button("Generate test video") { model.generateVideo() }
                        .buttonStyle(.borderedProminent).disabled(model.busy)

                    Divider()
                    Text("Test items in album: \(model.items.count)").font(.headline)
                    ForEach(model.items) { item in
                        HStack {
                            ThumbView(asset: item.asset)
                            Text(item.isVideo ? "Video" : "Photo")
                            Spacer()
                        }
                    }

                    Button("Trash test items (\(model.items.count))", role: .destructive) { confirm = true }
                        .buttonStyle(.bordered)
                        .disabled(model.items.isEmpty || model.busy)
                } else {
                    if model.status == .notDetermined {
                        Button("Request access") { model.requestAccess() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Text("Full Access to Photos is required for this test (current: \(statusName)). Open Settings, then Photos, then choose Full Access.")
                    }
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }

                if !model.message.isEmpty {
                    Text(model.message).foregroundColor(model.message.hasPrefix("Error") || model.message.hasPrefix("Trash failed") ? .red : .green)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { model.refreshStatus() }
        .onChange(of: scenePhase) { _, p in if p == .active { model.refreshStatus() } }
        .alert("Delete \(model.items.count) marked?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { model.trash() }
        }
    }

    private var statusName: String {
        switch model.status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .limited: return "limited"
        @unknown default: return "unknown"
        }
    }
}
