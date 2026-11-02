import SwiftUI

/// Mirrors the top-level `Review` component in `src/routes/Review.tsx`:
/// a Voice/Text toggle, voice the default.
struct ReviewHostView: View {
    let refreshSignal: Int
    @State private var voice = true

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Mode", selection: $voice) {
                    Text("Text").tag(false)
                    Text("Voice review").tag(true)
                }
                .pickerStyle(.segmented)
                .padding()

                if voice {
                    VoiceReviewView(refreshSignal: refreshSignal)
                } else {
                    TextReviewView(refreshSignal: refreshSignal)
                }
            }
            .navigationTitle("Review")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
