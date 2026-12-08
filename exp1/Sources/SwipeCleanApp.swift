import SwiftUI

@main
struct SwipeCleanApp: App {
    init() { Self.removeLegacyScanFiles() }

    var body: some Scene {
        WindowGroup {
            HomeView()
        }
    }

    /// One-time cleanup of leftover files from the removed scan feature (app sandbox only).
    private static func removeLegacyScanFiles() {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        for name in ["scan-index.json", "featureprints.bin", "similar-groups.json"] {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
