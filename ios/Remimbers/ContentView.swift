import SwiftUI

struct ContentView: View {
    var body: some View {
        AuthGateView {
            TabView {
                CaptureView()
                    .tabItem { Label("Capture", systemImage: "waveform") }

                ReviewPlaceholderView()
                    .tabItem { Label("Review", systemImage: "rectangle.on.rectangle") }

                LibraryView()
                    .tabItem { Label("Library", systemImage: "books.vertical") }
            }
        }
    }
}

private struct ReviewPlaceholderView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView("Review is next", systemImage: "hourglass")
                .navigationTitle("Review")
        }
    }
}
