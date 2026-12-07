import SwiftUI
import Photos
import AVKit

struct ReadProbeView: View {
    @StateObject private var model = PhotoModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showFullScreen = false

    private static let currentYear = Calendar.current.component(.year, from: Date())
    @State private var month = Calendar.current.component(.month, from: Date())
    @State private var year = Calendar.current.component(.year, from: Date())

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Photos probe (read-only)").font(.title2).bold()

                Text(model.statusText)
                    .font(.system(size: 34, weight: .heavy, design: .monospaced))

                Button("Request access") { model.requestAccess() }
                    .buttonStyle(.borderedProminent)

                if model.status == .limited || model.status == .denied {
                    if model.status == .limited {
                        Text("Limited access only exposes selected photos. Full Access is required: open Settings, then Photos, then choose Full Access.")
                    } else {
                        Text("Access denied. Enable Full Access in Settings, then Photos.")
                    }
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }

                if model.hasAccess {
                    Divider()
                    Text("Counts").font(.headline)
                    Text("Photos: \(fmt(model.photoCount))")
                    Text("Videos: \(fmt(model.videoCount))")
                    Text("All items: \(fmt(model.allCount))")
                    Text("Fetch time: \(fmtMs(model.countsMs))")

                    Divider()
                    Text("Newest item").font(.headline)
                    Text("Created: \(model.newestDate.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "-")")
                    Text("Type: \(model.newestType ?? "-")")
                    if let img = model.newestImage {
                        Image(uiImage: img)
                            .resizable().scaledToFit()
                            .frame(maxHeight: 400)
                        Text("Image load: \(fmtMs(model.imageMs))")
                        Button("Show full screen") { showFullScreen = true }
                            .buttonStyle(.bordered)
                    }
                    if let player = model.player {
                        VideoPlayer(player: player)
                            .frame(height: 300)
                    }

                    Divider()
                    Text("Month query").font(.headline)
                    HStack {
                        Picker("Month", selection: $month) {
                            ForEach(1...12, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.menu)
                        Picker("Year", selection: $year) {
                            ForEach(Array((Self.currentYear - 15)...Self.currentYear).reversed(), id: \.self) {
                                Text(String($0)).tag($0)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Text("Items in \(month)/\(String(year)): \(fmt(model.monthCount))")

                    Divider()
                    Text("Recents").font(.headline)
                    Text("Items in last 14 days: \(fmt(model.recentCount))")
                }

                ForEach(Array(model.errors.enumerated()), id: \.offset) { _, e in
                    Text(e).foregroundColor(.red)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { model.refreshStatus() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshStatus() }
        }
        .onChange(of: month) { _, _ in if model.hasAccess { model.queryMonth(month: month, year: year) } }
        .onChange(of: year) { _, _ in if model.hasAccess { model.queryMonth(month: month, year: year) } }
        .onChange(of: model.hasAccess) { _, ok in if ok { model.queryMonth(month: month, year: year) } }
        .fullScreenCover(isPresented: $showFullScreen) {
            ZStack {
                Color.black.ignoresSafeArea()
                if let img = model.newestImage {
                    Image(uiImage: img).resizable().scaledToFit()
                }
            }
            .onTapGesture { showFullScreen = false }
        }
    }

    private func fmt(_ n: Int?) -> String { n.map(String.init) ?? "-" }
    private func fmtMs(_ ms: Double?) -> String { ms.map { String(format: "%.1f ms", $0) } ?? "-" }
}
