import FirebaseFirestore

/// Mirrors `logFeedback` in `src/lib/feedback.ts`: one row per complaint, at
/// the top level in `feedback/{id}` (not under `users/{uid}`) - this
/// collection exists to be read as a corpus across every user in one query.
enum FeedbackRepository {
    static func log(
        uid: String,
        transcript: String,
        kind: String,
        cardId: String?,
        reviewId: String?,
        cardFront: String?,
        cardBack: String?,
        userTranscript: String?,
        assistantTranscript: String?,
        realtimeModel: String,
        transcribeModel: String,
        promptVersion: String
    ) {
        firestore().collection("feedback").addDocument(data: [
            "uid": uid,
            "transcript": transcript,
            "kind": kind,
            "cardId": cardId ?? NSNull(),
            "reviewId": reviewId ?? NSNull(),
            "cardFront": cardFront ?? NSNull(),
            "cardBack": cardBack ?? NSNull(),
            "userTranscript": userTranscript ?? NSNull(),
            "assistantTranscript": assistantTranscript ?? NSNull(),
            "realtimeModel": realtimeModel,
            "transcribeModel": transcribeModel,
            "promptVersion": promptVersion,
            "createdAt": Timestamp(),
            "syncedAt": FieldValue.serverTimestamp(),
            "schemaVersion": 1,
        ])
    }
}
