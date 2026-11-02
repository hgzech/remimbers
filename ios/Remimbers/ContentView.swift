import SwiftUI

private enum AppTab { case capture, review, library }

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: AppTab = .capture
    /// Bumped whenever the Review tab should reload what is due: on
    /// switching to it, and on returning to the app while it is showing.
    @State private var reviewRefresh = 0

    var body: some View {
        AuthGateView {
            TabView(selection: $tab) {
                CaptureView()
                    .tabItem { Label("Capture", systemImage: "waveform") }
                    .tag(AppTab.capture)

                ReviewHostView(refreshSignal: reviewRefresh)
                    .tabItem { Label("Review", systemImage: "rectangle.on.rectangle") }
                    .tag(AppTab.review)

                LibraryView()
                    .tabItem { Label("Library", systemImage: "books.vertical") }
                    .tag(AppTab.library)
            }
            // Have a voice-review token ready before it is asked for.
            .onAppear { RealtimeTokenCache.shared.warm() }
            .onChange(of: tab) { _, newTab in
                if newTab == .review { reviewRefresh += 1 }
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                RealtimeTokenCache.shared.warm()
                if tab == .review { reviewRefresh += 1 }
            }
        }
    }
}
