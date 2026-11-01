import FirebaseFirestore
import Foundation

/// Mirrors `subscribeToAllCards` in `src/lib/cards.ts`: one unlimited
/// listener over the whole deck, newest first, search done locally.
@MainActor
final class CardsStore: ObservableObject {
    @Published private(set) var cards: [Flashcard] = []
    @Published private(set) var loaded = false
    private(set) var at = Date()

    private var listener: ListenerRegistration?

    func start(uid: String) {
        guard listener == nil else { return }
        listener = firestore()
            .collection("users").document(uid).collection("cards")
            .order(by: "createdAt", descending: true)
            .addSnapshotListener { [weak self] snapshot, _ in
                guard let self, let snapshot else { return }
                self.cards = snapshot.documents.compactMap { try? $0.data(as: Flashcard.self) }
                self.at = Date()
                self.loaded = true
            }
    }

    func stop() {
        listener?.remove()
        listener = nil
    }
}

enum CardsRepository {
    private static func cardsCollection(uid: String) -> CollectionReference {
        firestore().collection("users").document(uid).collection("cards")
    }

    /// Mirrors `addManualCard`: a `manual` note plus its card, born New.
    static func addManual(uid: String, front: String, back: String) {
        let front = front.trimmingCharacters(in: .whitespacesAndNewlines)
        let back = back.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !front.isEmpty, !back.isEmpty else { return }

        let notesCollection = firestore().collection("users").document(uid).collection("notes")
        let noteRef = notesCollection.document()
        let cardId = "\(noteRef.documentID)_0"
        let now = Timestamp()

        let batch = firestore().batch()
        batch.setData([
            "rawText": "\(front)\n\(back)",
            "source": "manual",
            "status": "done",
            "cardIds": [cardId],
            "createdAt": FieldValue.serverTimestamp(),
        ], forDocument: noteRef)
        batch.setData([
            "noteId": noteRef.documentID,
            "front": front,
            "back": back,
            "type": "qa",
            "tags": [String](),
            "suspended": false,
            "createdAt": now,
            "updatedAt": now,
            "due": now,
            "stability": 0,
            "difficulty": 0,
            "scheduled_days": 0,
            "learning_steps": 0,
            "reps": 0,
            "lapses": 0,
            "state": 0,
            "last_review": NSNull(),
        ], forDocument: cardsCollection(uid: uid).document(cardId))
        batch.commit()
    }

    /// Mirrors `updateCardText`: leaves scheduling and the note alone.
    static func updateText(uid: String, cardId: String, front: String, back: String) {
        cardsCollection(uid: uid).document(cardId).updateData([
            "front": front.trimmingCharacters(in: .whitespacesAndNewlines),
            "back": back.trimmingCharacters(in: .whitespacesAndNewlines),
            "updatedAt": Timestamp(),
        ])
    }

    /// Mirrors `deleteCard`: drops the card and its id from the note, keeps reviews.
    static func delete(uid: String, card: Flashcard) {
        guard let id = card.id else { return }
        let batch = firestore().batch()
        batch.deleteDocument(cardsCollection(uid: uid).document(id))
        batch.updateData(
            ["cardIds": FieldValue.arrayRemove([id])],
            forDocument: firestore().collection("users").document(uid).collection("notes").document(card.noteId)
        )
        batch.commit()
    }
}
