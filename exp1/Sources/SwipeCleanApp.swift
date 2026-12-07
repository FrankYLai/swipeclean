import SwiftUI

@main
struct SwipeCleanApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            ReadProbeView()
                .tabItem { Label("Read", systemImage: "photo.on.rectangle") }
            TrashTestView()
                .tabItem { Label("Trash test", systemImage: "trash") }
            SwipeTestView()
                .tabItem { Label("Swipe test", systemImage: "hand.draw") }
        }
    }
}
