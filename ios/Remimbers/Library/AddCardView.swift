import SwiftUI

/// Mirrors the "New card" form in `src/components/CardForm.tsx` /
/// `src/routes/Library.tsx`'s `addPanel`.
struct AddCardView: View {
    let uid: String
    var onDone: () -> Void

    @State private var front = ""
    @State private var back = ""
    @State private var addedCount = 0
    @FocusState private var frontFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Question") { TextField("Question", text: $front, axis: .vertical).focused($frontFocused) }
                Section("Answer") { TextField("Answer", text: $back, axis: .vertical) }
                if addedCount > 0 {
                    Section {
                        Text(addedCount == 1 ? "Card added." : "\(addedCount) cards added.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("New card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDone() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { add() }
                        .disabled(front.trimmingCharacters(in: .whitespaces).isEmpty ||
                                  back.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { frontFocused = true }
        }
    }

    private func add() {
        CardsRepository.addManual(uid: uid, front: front, back: back)
        addedCount += 1
        front = ""
        back = ""
        frontFocused = true
    }
}
