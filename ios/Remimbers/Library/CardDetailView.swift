import SwiftUI

private enum SourceState: Equatable {
    case closed, loading, open(text: String)
}

/// Mirrors `src/components/CardDetail.tsx`: opening a card IS editing it.
struct CardDetailView: View {
    let card: Flashcard
    let uid: String
    let now: Date
    var onClose: () -> Void

    @State private var front: String
    @State private var back: String
    @State private var confirmingDelete = false
    @State private var source: SourceState = .closed

    init(card: Flashcard, uid: String, now: Date, onClose: @escaping () -> Void) {
        self.card = card
        self.uid = uid
        self.now = now
        self.onClose = onClose
        _front = State(initialValue: card.front)
        _back = State(initialValue: card.back)
    }

    private var dirty: Bool {
        front.trimmingCharacters(in: .whitespacesAndNewlines) != card.front ||
        back.trimmingCharacters(in: .whitespacesAndNewlines) != card.back
    }
    private var valid: Bool {
        !front.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !back.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Question") {
                    TextEditor(text: $front).frame(minHeight: 60)
                }
                Section("Answer") {
                    TextEditor(text: $back).frame(minHeight: 60)
                }
                Section {
                    Text(CardStats.line(for: card, now: now)).foregroundStyle(.secondary)
                    if let dates = dateLine {
                        Text(dates).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if source != .closed {
                    Section("Source") {
                        switch source {
                        case .loading: ProgressView()
                        case .open(let text): Text(text)
                        case .closed: EmptyView()
                        }
                    }
                }
                Section {
                    Button(source == .closed ? "Show source" : "Hide source") { toggleSource() }
                    Button("Delete card", role: .destructive) { confirmingDelete = true }
                }
            }
            .navigationTitle("Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(dirty ? "Cancel" : "Close") {
                        if dirty { front = card.front; back = card.back } else { onClose() }
                    }
                }
                if dirty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save() }.disabled(!valid)
                    }
                }
            }
            .confirmationDialog("Delete this card?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    CardsRepository.delete(uid: uid, card: card)
                    onClose()
                }
                Button("Keep", role: .cancel) {}
            }
        }
    }

    private var dateLine: String? {
        var parts: [String] = []
        if let created = card.createdAt?.dateValue() {
            parts.append("Added \(created.formatted(date: .abbreviated, time: .omitted))")
        }
        if let last = card.last_review?.dateValue() {
            parts.append("last reviewed \(last.formatted(.relative(presentation: .named)))")
        }
        if let created = card.createdAt?.dateValue(), let updated = card.updatedAt?.dateValue(),
           updated.timeIntervalSince(created) > 1 {
            parts.append("edited \(updated.formatted(.relative(presentation: .named)))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func toggleSource() {
        if source != .closed {
            source = .closed
            return
        }
        source = .loading
        Task {
            guard let note = await Notes.fetch(uid: uid, noteId: card.noteId) else {
                source = .open(text: "The note this came from is gone.")
                return
            }
            source = .open(text: note.source == "manual" ? "You added this card by hand." : note.rawText)
        }
    }

    private func save() {
        guard dirty, valid else { return }
        CardsRepository.updateText(uid: uid, cardId: card.id ?? "", front: front, back: back)
        onClose()
    }
}
