import FirebaseFirestore

/// Mirrors `addNote` in `src/lib/notes.ts`. Fire-and-forget: Firestore's
/// offline cache makes the local write durable immediately, so capture
/// does not wait on a round trip.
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
}
