import SwiftUI

// Experiment 1: hello world only. No Photos access at all.
@main
struct SwipeCleanApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Text("Hello")
                    .font(.largeTitle.bold())
                Text("Built on GitHub Actions, installed from Windows")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
        }
    }
}
