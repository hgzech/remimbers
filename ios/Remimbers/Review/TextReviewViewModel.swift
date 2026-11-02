import Foundation

/// Mirrors the `TextReview` component in `src/routes/Review.tsx`.
@MainActor
final class TextReviewViewModel: ObservableObject {
    @Published var queue: [Flashcard]?
    @Published var exhausted = false
    @Published var nextDue: Flashcard?
    @Published var reviewed = 0
    @Published var errorMessage: String?
    @Published var revealed = false

    private var shownAt = Date()
    private var revealedAt: Date?
    private var lastGrade: (card: Flashcard, reviewId: String, queue: [Flashcard])?
    private var pendingReplacement: (cardId: String, reviewId: String)?
    private var newCardsPerDay = 20

    var card: Flashcard? { queue?.first }
    var canUndo: Bool { lastGrade != nil }

    func start(uid: String) async {
        newCardsPerDay = await ReviewRepository.newCardsPerDay(uid: uid)
        let cards = await ReviewRepository.fetchDueCards(uid: uid, now: Date(), newPerDay: newCardsPerDay)
        showFrom(cards)
        await checkExhausted(uid: uid)
    }

    /// Reload what is due, e.g. after capturing or adding cards elsewhere.
    func refresh(uid: String) async {
        let cards = await ReviewRepository.fetchDueCards(uid: uid, now: Date(), newPerDay: newCardsPerDay)
        exhausted = false
        nextDue = nil
        lastGrade = nil
        showFrom(cards)
        await checkExhausted(uid: uid)
    }

    private func showFrom(_ cards: [Flashcard]) {
        shownAt = Date()
        revealedAt = nil
        revealed = false
        queue = cards
    }

    /// Local queue ran dry: ask the server once more, in case the deck had
    /// more than one screenful due, or a learning step has come round again.
    private func checkExhausted(uid: String) async {
        guard let queue, queue.isEmpty, !exhausted else { return }
        let more = await ReviewRepository.fetchDueCards(uid: uid, now: Date(), newPerDay: newCardsPerDay)
        if !more.isEmpty {
            showFrom(more)
            return
        }
        exhausted = true
        nextDue = await ReviewRepository.fetchNextDue(uid: uid, now: Date())
    }

    func reveal() {
        if revealedAt == nil { revealedAt = Date() }
        revealed = true
    }

    func grade(_ rating: Rating, uid: String) async {
        guard let card else { return }
        let now = Date()

        let replacing = pendingReplacement?.cardId == card.id ? pendingReplacement?.reviewId : nil
        pendingReplacement = nil

        let durationMs = Int(now.timeIntervalSince(shownAt) * 1000)
        guard let result = ReviewRepository.gradeCard(
            uid: uid, card: card, rating: rating, durationMs: durationMs, now: now
        ) else { return }

        reviewed += 1
        lastGrade = (card, result.reviewId, queue ?? [])
        _ = replacing // afterRollback flagging omitted for v1; same as web when nil

        let rest = Array((queue ?? []).dropFirst())
        let soon = result.next.due.dateValue().timeIntervalSince(now) * 1000 < FSRSBridge.shared.sessionHorizonMs
        showFrom(soon ? rest + [result.next] : rest)
        await checkExhausted(uid: uid)
    }

    func undo(uid: String) {
        guard let last = lastGrade else { return }
        lastGrade = nil
        ReviewRepository.undoGrade(uid: uid, before: last.card, reviewId: last.reviewId)
        pendingReplacement = (last.card.id ?? "", last.reviewId)
        reviewed = max(0, reviewed - 1)
        exhausted = false
        nextDue = nil
        showFrom(last.queue)
    }

    func reviewAhead(uid: String) async {
        let ahead = await ReviewRepository.fetchAheadCards(uid: uid, now: Date())
        guard !ahead.isEmpty else { return }
        exhausted = false
        nextDue = nil
        lastGrade = nil
        showFrom(ahead)
    }
}
