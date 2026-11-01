import FirebaseFirestore

/// Mirrors `Flashcard` in `src/lib/types.ts`. FSRS state is stored flat so
/// it round-trips cleanly with the web app's `ts-fsrs` shape.
struct Flashcard: Identifiable, Codable {
    @DocumentID var id: String?
    var noteId: String
    var front: String
    var back: String
    var type: String
    var tags: [String]
    var suspended: Bool
    var createdAt: Timestamp?
    var updatedAt: Timestamp?

    var due: Timestamp
    var stability: Double
    var difficulty: Double
    var scheduled_days: Double
    var learning_steps: Int
    var reps: Int
    var lapses: Int
    /// ts-fsrs State: 0 New, 1 Learning, 2 Review, 3 Relearning.
    var state: Int
    var last_review: Timestamp?
}
