import SwiftUI

/// Mirrors `src/routes/Capture.tsx`.
struct CaptureView: View {
    @StateObject private var model = CaptureViewModel()
    @State private var text = ""
    @State private var showText = false
    @FocusState private var textFocused: Bool

    var body: some View {
        VStack(spacing: 24) {
            Text("What do you want to remember?")
                .font(.title3)
                .multilineTextAlignment(.center)
                .padding(.top, 32)

            Spacer()

            VStack(spacing: 12) {
                micButton
                Text(model.status?.text ?? " ")
                    .foregroundStyle(model.status?.isError == true ? .red : .secondary)

                if model.hasFailed {
                    Button("Retry failed recording") { model.retryFailed() }
                        .font(.footnote)
                }
            }

            Spacer()

            if showText {
                VStack(spacing: 8) {
                    TextEditor(text: $text)
                        .frame(height: 100)
                        .focused($textFocused)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Capture") {
                            model.save(text: text)
                            text = ""
                            showText = false
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal)
                .onAppear { textFocused = true }
            } else {
                Button("Type instead") { showText = true }
                    .font(.footnote)
                    .padding(.bottom, 24)
            }
        }
        .padding()
        .onAppear { model.resumePending() }
    }

    private var micButton: some View {
        Image(systemName: model.recording ? "stop.fill" : "mic.fill")
            .font(.system(size: 32))
            .foregroundStyle(.white)
            .frame(width: 88, height: 88)
            .background(model.recording ? Color.red : Color.accentColor, in: Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in model.onPressDown() }
                    .onEnded { _ in model.onPressUp() }
            )
    }
}
