import SwiftUI

/// Mirrors the core loop of the `VoiceReview` component in
/// `src/routes/VoiceReview.tsx`.
struct VoiceReviewView: View {
    @EnvironmentObject private var auth: AuthStore
    @StateObject private var model = VoiceReviewViewModel()

    private var uid: String { auth.user?.uid ?? "" }

    var body: some View {
        VStack(spacing: 20) {
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.red).font(.footnote).padding(.horizontal)
            }

            Spacer()

            switch model.phase {
            case .idle:
                idleView
            case .connecting:
                ProgressView("Connecting…")
            case .active:
                activeView
            case .done:
                doneView
            }

            Spacer()
        }
        .padding()
        .task { await model.loadQueue(uid: uid) }
    }

    @ViewBuilder
    private var idleView: some View {
        VStack(spacing: 16) {
            Text(model.remaining > 0 ? "\(model.remaining) cards due" : "Nothing due")
                .font(.title3)
            Button {
                Task { await model.start() }
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 32))
                    .foregroundStyle(.white)
                    .frame(width: 88, height: 88)
                    .background(Color.accentColor, in: Circle())
            }
            .disabled(model.remaining == 0)
        }
    }

    @ViewBuilder
    private var activeView: some View {
        VStack(spacing: 24) {
            Image(systemName: voiceIcon)
                .font(.system(size: 48))
                .foregroundStyle(voiceColor)
                .symbolEffect(.pulse, isActive: model.voiceState == .listening || model.voiceState == .speaking)

            Text(voiceLabel).foregroundStyle(.secondary)

            HStack {
                Text("\(model.remaining) left").font(.footnote).foregroundStyle(.secondary)
                if model.reviewed > 0 {
                    Text("· \(model.reviewed) done").font(.footnote).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 24) {
                Button {
                    model.toggleMuted()
                } label: {
                    Image(systemName: model.muted ? "mic.slash.fill" : "mic.fill")
                        .frame(width: 56, height: 56)
                        .background(.quaternary, in: Circle())
                }
                Button("End") { model.endSession() }
                    .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var doneView: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle").font(.system(size: 48)).foregroundStyle(.secondary)
            Text(model.reviewed > 0 ? "\(model.reviewed) reviewed" : "Session ended")
                .font(.title3)
            if let next = model.nextDue {
                Text("Next card in \(ReviewRepository.formatInterval(from: Date(), to: next.due.dateValue())).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var voiceIcon: String {
        switch model.voiceState {
        case .idle: return "waveform"
        case .listening: return "waveform.circle.fill"
        case .thinking: return "ellipsis.circle"
        case .speaking: return "speaker.wave.2.fill"
        }
    }
    private var voiceLabel: String {
        switch model.voiceState {
        case .idle: return ""
        case .listening: return "Listening…"
        case .thinking: return "Thinking…"
        case .speaking: return "Speaking…"
        }
    }
    private var voiceColor: Color {
        switch model.voiceState {
        case .listening: return .blue
        case .speaking: return .accentColor
        default: return .secondary
        }
    }
}
