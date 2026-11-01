import SwiftUI

/// Mirrors the `TextReview` component in `src/routes/Review.tsx`.
struct TextReviewView: View {
    @EnvironmentObject private var auth: AuthStore
    @StateObject private var model = TextReviewViewModel()

    private var uid: String { auth.user?.uid ?? "" }

    var body: some View {
        NavigationStack {
            Group {
                if model.queue == nil {
                    ProgressView()
                } else if let card = model.card {
                    cardView(card)
                } else {
                    doneView
                }
            }
            .navigationTitle("Review")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task { await model.start(uid: uid) }
    }

    @ViewBuilder
    private func cardView(_ card: Flashcard) -> some View {
        VStack(spacing: 16) {
            HStack {
                Text(model.queue!.count == ReviewRepository.queueLimit ? "\(ReviewRepository.queueLimit)+ left" : "\(model.queue!.count) left")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                if model.canUndo {
                    Button("Undo") { model.undo(uid: uid) }.font(.footnote)
                }
                if model.reviewed > 0 {
                    Text("\(model.reviewed) done").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal)

            if let error = model.errorMessage {
                Text(error).foregroundStyle(.red).font(.footnote)
            }

            Button {
                if !model.revealed { model.reveal() }
            } label: {
                VStack(spacing: 12) {
                    Text(card.front).font(.title3).multilineTextAlignment(.center)
                    if model.revealed {
                        Divider()
                        Text(card.back).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(24)
            }
            .buttonStyle(.plain)
            .disabled(model.revealed)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal)

            Spacer()

            if model.revealed {
                let preview = FSRSBridge.shared.preview(card: card, now: Date())
                HStack(spacing: 8) {
                    ForEach(Rating.allCases, id: \.self) { rating in
                        Button {
                            Task { await model.grade(rating, uid: uid) }
                        } label: {
                            VStack(spacing: 2) {
                                Text(rating.label)
                                if let due = preview[rating] {
                                    Text(ReviewRepository.formatInterval(from: Date(), to: due))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(rating == .again ? .red : .accentColor)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom)
            }
        }
        .padding(.top)
    }

    @ViewBuilder
    private var doneView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle").font(.system(size: 48)).foregroundStyle(.secondary)
            Text(model.reviewed > 0 ? "\(model.reviewed) reviewed" : "Nothing due").font(.title3)
            if let next = model.nextDue {
                Text("Next card in \(ReviewRepository.formatInterval(from: Date(), to: next.due.dateValue())).")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Review ahead") { Task { await model.reviewAhead(uid: uid) } }
            }
            if model.canUndo {
                Button("Undo last") { model.undo(uid: uid) }
            }
            Spacer()
        }
    }
}
