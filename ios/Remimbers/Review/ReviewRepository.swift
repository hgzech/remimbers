import FirebaseFirestore
import Foundation

enum Rating: Int, CaseIterable {
    case again = 1, hard = 2, good = 3, easy = 4

    var label: String {
        switch self {
        case .again: return "Again"
        case .hard: return "Hard"
        case .good: return "Good"
        case .easy: return "Easy"
        }
    }
}

/// Mirrors `src/lib/review.ts`.
enum ReviewRepository {
    static let queueLimit = 20
    private static let dayStartsAtHour = 4
    private static let learnedStates = [1, 2, 3] // Learning, Review, Relearning

    static func studyDayStart(_ now: Date) -> Date {
        var cal = Calendar.current
        cal.timeZone = .current
        var start = cal.date(bySettingHour: dayStartsAtHour, minute: 0, second: 0, of: now) ?? now
        if now < start { start = cal.date(byAdding: .day, value: -1, to: start) ?? start }
        return start
    }

    private static func cardsCollection(uid: String) -> CollectionReference {
        firestore().collection("users").document(uid).collection("cards")
    }

    static func newCardsPerDay(uid: String) async -> Int {
        guard let snap = try? await firestore()
            .collection("users").document(uid).collection("settings").document("prefs")
            .getDocument(), let n = snap.data()?["newCardsPerDay"] as? Int
        else { return 20 }
        return n
    }

    static func feedbackOptIn(uid: String) async -> Bool {
        guard let snap = try? await firestore()
            .collection("users").document(uid).collection("settings").document("prefs")
            .getDocument()
        else { return false }
        return snap.data()?["feedbackOptIn"] as? Bool ?? false
    }

    /// The languages the user speaks (`languages` in src/lib/settings.ts),
    /// used to pin transcription. English when unset: an unpinned
    /// transcriber translates rather than mis-hears.
    static func languages(uid: String) async -> [String] {
        guard let snap = try? await firestore()
            .collection("users").document(uid).collection("settings").document("prefs")
            .getDocument(), let codes = snap.data()?["languages"] as? [String]
        else { return ["en"] }
        let clean = codes.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        return clean.isEmpty ? ["en"] : Array(clean.prefix(4))
    }

    private static func newCardsLeftToday(uid: String, now: Date, perDay: Int) async -> Int {
        guard perDay > 0 else { return 0 }
        let snap = try? await cardsCollection(uid: uid)
            .whereField("introducedAt", isGreaterThanOrEqualTo: Timestamp(date: studyDayStart(now)))
            .getDocuments()
        return max(0, perDay - (snap?.documents.count ?? 0))
    }

    /// Mirrors `fetchDueCards`: cards being learned first, then new cards
    /// up to what today's limit still allows.
    static func fetchDueCards(uid: String, now: Date, newPerDay: Int, max: Int = queueLimit) async -> [Flashcard] {
        let learnedSnap = try? await cardsCollection(uid: uid)
            .whereField("suspended", isEqualTo: false)
            .whereField("state", in: learnedStates)
            .whereField("due", isLessThanOrEqualTo: Timestamp(date: now))
            .order(by: "due")
            .limit(to: max)
            .getDocuments()
        let learned = (learnedSnap?.documents ?? []).compactMap { try? $0.data(as: Flashcard.self) }

        let room = max - learned.count
        guard room > 0 else { return learned }
        let left = await newCardsLeftToday(uid: uid, now: now, perDay: newPerDay)
        guard left > 0 else { return learned }

        let freshSnap = try? await cardsCollection(uid: uid)
            .whereField("suspended", isEqualTo: false)
            .whereField("state", isEqualTo: 0)
            .whereField("due", isLessThanOrEqualTo: Timestamp(date: now))
            .order(by: "due")
            .limit(to: Swift.min(room, left))
            .getDocuments()
        let fresh = (freshSnap?.documents ?? []).compactMap { try? $0.data(as: Flashcard.self) }
        return learned + fresh
    }

    static let aheadLimit = 4

    /// Mirrors `fetchAheadCards`: cards not yet due, soonest first.
    static func fetchAheadCards(uid: String, now: Date, max: Int = aheadLimit) async -> [Flashcard] {
        let snap = try? await cardsCollection(uid: uid)
            .whereField("suspended", isEqualTo: false)
            .whereField("due", isGreaterThan: Timestamp(date: now))
            .order(by: "due")
            .limit(to: max)
            .getDocuments()
        return (snap?.documents ?? []).compactMap { try? $0.data(as: Flashcard.self) }
    }

    /// Mirrors `fetchNextDue`: the soonest card that is not yet due.
    static func fetchNextDue(uid: String, now: Date) async -> Flashcard? {
        await fetchAheadCards(uid: uid, now: now, max: 1).first
    }

    struct GradeResult {
        var next: Flashcard
        var reviewId: String
    }

    /// Mirrors `ReviewTelemetry` in src/lib/review.ts. Defaults match text
    /// mode exactly: no grader ran, so `llmJudgedCorrect` stays null, never
    /// false, which would read as "the grader said you were wrong" (see
    /// src/lib/types.ts on REVIEW_SCHEMA_VERSION).
    struct Telemetry {
        var mode = "text"
        var revealMs: Int?
        var llmJudgedCorrect: Bool?
        var userAnswerTranscript: String?
        var llmRationale: String?
        /// Everything the user said on the card, in order - not just the
        /// first utterance. Voice only.
        var userTurnTranscripts: [String]?
        /// What the grader says it heard as the answer. Voice only.
        var llmHeardAnswer: String?
        /// The answer-blind check on the transcript: attempt, gave_up or
        /// unavailable. Voice only.
        var witness: String?
        var afterRollback = false
        var replacesReviewId: String?
        var restartCount = 0
    }

    /// Mirrors `gradeCard`: advance the card and append the review,
    /// atomically.
    @discardableResult
    static func gradeCard(uid: String, card: Flashcard, rating: Rating, durationMs: Int, telemetry: Telemetry = Telemetry(), now: Date = Date()) -> GradeResult? {
        guard let cardId = card.id, let result = FSRSBridge.shared.next(card: card, now: now, rating: rating.rawValue) else {
            return nil
        }
        let after = result.after
        let log = result.log

        let cardRef = cardsCollection(uid: uid).document(cardId)
        let reviewRef = cardRef.collection("reviews").document()

        var review: [String: Any] = [
            "cardId": cardId,
            "noteId": card.noteId,
            "rating": rating.rawValue,
            "mode": telemetry.mode,
            "llmJudgedCorrect": telemetry.llmJudgedCorrect ?? NSNull(),
            "userAnswerTranscript": telemetry.userAnswerTranscript ?? NSNull(),
            "llmRationale": telemetry.llmRationale ?? NSNull(),
            "userTurnTranscripts": telemetry.userTurnTranscripts ?? NSNull(),
            "llmHeardAnswer": telemetry.llmHeardAnswer ?? NSNull(),
            "witness": telemetry.witness ?? NSNull(),
            "reviewedAt": Timestamp(date: now),
            "syncedAt": FieldValue.serverTimestamp(),
            "durationMs": durationMs,
            "revealMs": telemetry.revealMs ?? NSNull(),
            "cardEditedAt": card.updatedAt ?? NSNull(),
            "afterRollback": telemetry.afterRollback,
            "replacesReviewId": telemetry.replacesReviewId ?? NSNull(),
            "restartCount": telemetry.restartCount,
            "before": [
                "state": log.state,
                "due": Timestamp(date: log.due),
                "stability": log.stability,
                "difficulty": log.difficulty,
                "scheduled_days": log.scheduledDays,
                "learning_steps": log.learningSteps,
                "elapsed_days": log.elapsedDays,
                "last_elapsed_days": log.lastElapsedDays,
                "last_review": card.last_review ?? NSNull(),
            ],
            "after": afterFields(after),
            "scheduler": FSRSBridge.shared.schedulerSnapshot(),
            "schemaVersion": 2,
        ]

        var cardUpdate = afterFields(after)
        let wasNew = card.state == 0
        if wasNew { cardUpdate["introducedAt"] = Timestamp(date: now) }

        let batch = firestore().batch()
        batch.updateData(cardUpdate, forDocument: cardRef)
        batch.setData(review, forDocument: reviewRef)
        batch.commit()

        var next = card
        next.due = Timestamp(date: after.due)
        next.stability = after.stability
        next.difficulty = after.difficulty
        next.scheduled_days = after.scheduledDays
        next.learning_steps = after.learningSteps
        next.reps = after.reps
        next.lapses = after.lapses
        next.state = after.state

        return GradeResult(next: next, reviewId: reviewRef.documentID)
    }

    private static func afterFields(_ after: FSRSBridge.SchedulingState) -> [String: Any] {
        [
            "due": Timestamp(date: after.due),
            "stability": after.stability,
            "difficulty": after.difficulty,
            "scheduled_days": after.scheduledDays,
            "learning_steps": after.learningSteps,
            "reps": after.reps,
            "lapses": after.lapses,
            "state": after.state,
        ]
    }

    /// Mirrors `undoGrade`: restore the card's schedule and delete the
    /// review row. Text mode's Undo button uses this - same mechanics as
    /// voice's go-back (DESIGN.md section 3.2).
    /// Mirrors `formatInterval` in src/lib/fsrs.ts: "10m", "1d", "3.2mo".
    static func formatInterval(from: Date, to: Date) -> String {
        let minutes = (to.timeIntervalSince(from) / 60).rounded()
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(Int(minutes))m" }
        let hours = minutes / 60
        if hours < 24 { return "\(Int(hours.rounded()))h" }
        let days = hours / 24
        if days < 30 { return days < 10 ? "\(round1(days))d" : "\(Int(days.rounded()))d" }
        let months = days / 30.44
        if months < 12 { return "\(round1(months))mo" }
        return "\(round1(days / 365.25))y"
    }

    private static func round1(_ n: Double) -> String {
        String((n * 10).rounded() / 10)
    }

    static func undoGrade(uid: String, before: Flashcard, reviewId: String) {
        guard let cardId = before.id else { return }
        let cardRef = cardsCollection(uid: uid).document(cardId)
        var fields: [String: Any] = [
            "due": before.due,
            "stability": before.stability,
            "difficulty": before.difficulty,
            "scheduled_days": before.scheduled_days,
            "learning_steps": before.learning_steps,
            "reps": before.reps,
            "lapses": before.lapses,
            "state": before.state,
            "last_review": before.last_review ?? NSNull(),
        ]
        if before.state == 0 { fields["introducedAt"] = FieldValue.delete() }
        cardRef.updateData(fields)
        cardRef.collection("reviews").document(reviewId).delete()
    }
}
