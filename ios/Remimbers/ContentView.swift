import SwiftUI
import FirebaseCore

struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 48))
            Text("Remimbers")
                .font(.title)
            Text("Firebase app: \(FirebaseApp.app()?.options.projectID ?? "not configured")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
