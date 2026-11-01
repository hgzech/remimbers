import SwiftUI

struct ContentView: View {
    var body: some View {
        AuthGateView {
            TabView {
                CaptureView()
                    .tabItem { Label("Capture", systemImage: "waveform") }

                TextReviewView()
                    .tabItem { Label("Review", systemImage: "rectangle.on.rectangle") }

                LibraryView()
                    .tabItem { Label("Library", systemImage: "books.vertical") }
            }
        }
    }
}
