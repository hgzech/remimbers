import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        AuthGateView {
            TabView {
                CaptureView()
                    .tabItem { Label("Capture", systemImage: "waveform") }

                ReviewHostView()
                    .tabItem { Label("Review", systemImage: "rectangle.on.rectangle") }

                LibraryView()
                    .tabItem { Label("Library", systemImage: "books.vertical") }
            }
            // Have a voice-review token ready before it is asked for.
            .onAppear { RealtimeTokenCache.shared.warm() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { RealtimeTokenCache.shared.warm() }
            }
        }
    }
}
