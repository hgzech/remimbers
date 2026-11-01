import FirebaseFirestore

struct Note {
    var id: String
    var rawText: String
    var source: String
}

/// Mirrors `addNote`/`fetchNote` in `src/lib/notes.ts`. `add` is
/// fire-and-forget: Firestore's offline cache makes the local write
/// durable immediately, so capture does not wait on a round trip.
enum Notes {
    static func add(uid: String, rawText: String, source: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        firestore()
            .collection("users").document(uid).collection("notes")
            .addDocument(data: [
                "rawText": trimmed,
                "source": source,
                "status": "generating",
                "cardIds": [String](),
                "createdAt": FieldValue.serverTimestamp(),
            ])
    }

    /// One note, for the card in front of you. Returns nil if it is gone -
    /// the note is deletable and the card outlives it.
    static func fetch(uid: String, noteId: String) async -> Note? {
        guard let snap = try? await firestore()
            .collection("users").document(uid).collection("notes").document(noteId)
            .getDocument(), let data = snap.data(), snap.exists
        else { return nil }
        return Note(
            id: snap.documentID,
            rawText: data["rawText"] as? String ?? "",
            source: data["source"] as? String ?? ""
        )
    }
}
