import AVFoundation
import Foundation

enum VoicePhase: Equatable {
    case idle, connecting, active, done
}

/// A snapshot of what `lastGrade` needs to put the session back exactly as
/// it stood before a grade, for go_back_to_previous_card.
private struct LastGrade {
    var card: Flashcard
    var reviewId: String
    var queue: [Flashcard]
    var requeued: Bool
    var turnUser: [String]
    var turnAssistant: [String]
}

/// Mirrors `src/routes/VoiceReview.tsx` in full: connect, ask, grade,
/// repeat, plus the restart_card/go_back_to_previous_card recovery tools
/// and opt-in feedback capture (DESIGN.md sections 3.2 and 4.5).
@MainActor
final class VoiceReviewViewModel: ObservableObject {
    @Published var phase: VoicePhase = .idle
    @Published var errorMessage: String?
    @Published var reviewed = 0
    @Published var remaining = 0
    @Published var nextDue: Flashcard?

    private var uid = ""
    // No language picker built yet on iOS (web default - src/lib/settings.ts
    // DEFAULT_LANGUAGES). The Realtime API rejects an empty array here.
    private var languages: [String] = ["en"]
    private var feedbackOptIn = false
    private var queue: [Flashcard] = []
    private var session: RealtimeSession?
    private var itemIds: [String] = []
    private var backInjected = false
    private var gradedCallIds = Set<String>()
    private var handledCallIds = Set<String>()
    private var cardShownAt = Date()

    private var turnUser: [String] = []
    private var turnAssistant: [String] = []
    private var lastGrade: LastGrade?
    private var pendingReplacement: (cardId: String, reviewId: String)?
    private var restarts: (cardId: String, count: Int)?

    func loadQueue(uid: String) async {
        self.uid = uid
        async let newPerDay = ReviewRepository.newCardsPerDay(uid: uid)
        async let optIn = ReviewRepository.feedbackOptIn(uid: uid)
        let (perDay, feedback) = await (newPerDay, optIn)
        feedbackOptIn = feedback
        queue = await ReviewRepository.fetchDueCards(uid: uid, now: Date(), newPerDay: perDay)
        remaining = queue.count
    }

    /// Reload what is due, e.g. after capturing or adding cards elsewhere.
    /// Never touches a session in progress; a finished one goes back to the
    /// start screen so another can be run.
    func refresh(uid: String) async {
        switch phase {
        case .connecting, .active:
            return
        case .done:
            phase = .idle
            reviewed = 0
            nextDue = nil
        case .idle:
            break
        }
        await loadQueue(uid: uid)
    }

    /// Starting requires a direct tap: iOS only grants microphone access
    /// inside a user-gesture call chain, same constraint Capture works
    /// around.
    func start() async {
        guard let card = queue.first else { return }
        errorMessage = nil
        phase = .connecting

        let granted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard granted else {
            errorMessage = "Microphone access denied"
            phase = .idle
            return
        }

        do {
            let newSession = try await RealtimeSession.create(
                tokenProvider: { forceFresh in
                    try await RealtimeTokenCache.shared.take(forceFresh: forceFresh)
                },
                onEvent: { [weak self] event in
                    Task { @MainActor in self?.handleEvent(event) }
                }
            )
            session = newSession

            var tools: [[String: Any]] = [VoiceReviewPrompt.recordGradeTool, VoiceReviewPrompt.restartTool, VoiceReviewPrompt.goBackTool]
            if feedbackOptIn { tools.append(VoiceReviewPrompt.recordFeedbackTool) }

            newSession.send([
                "type": "session.update",
                "session": [
                    "type": "realtime",
                    "instructions": VoiceReviewPrompt.buildSystemPrompt(feedbackOptIn: feedbackOptIn),
                    "tools": tools,
                    "audio": [
                        "input": [
                            "turn_detection": ["type": "server_vad"],
                            "transcription": ["model": "gpt-transcribe", "languages": languages],
                        ],
                    ],
                ],
            ])

            phase = .active
            injectCard(card)
        } catch {
            errorMessage = error.localizedDescription
            session?.close()
            session = nil
            phase = .idle
        }
    }

    private func sendSystemText(_ text: String) {
        session?.send([
            "type": "conversation.item.create",
            "item": ["type": "message", "role": "system", "content": [["type": "input_text", "text": text]]],
        ])
    }

    /// Start a card by injecting ONLY the front (DESIGN.md section 4.2) -
    /// the back follows once the model has actually asked the question, so
    /// it cannot skip ahead to grading on the spot.
    private func injectCard(_ card: Flashcard, justGraded: Bool = false) {
        guard session != nil else { return }
        cardShownAt = Date()
        backInjected = false
        turnUser = []
        turnAssistant = []

        let ambiguity = justGraded
            ? "\nThe previous card was graded a moment ago. If, BEFORE answering " +
              "this question, the user says something went wrong, they may mean " +
              "either card: ask once, \"This one, or the last one?\"" +
              (feedbackOptIn ? " (adding \"- and what went wrong?\")" : "") +
              ", then call restart_card or go_back_to_previous_card to match their " +
              "answer - their answer is the confirmation. Once they have answered " +
              "this question, restart_card is the default again."
            : ""

        sendSystemText(
            "New card. cardId: \"\(card.id ?? "")\"\n" +
            "Question (front): \(card.front)\n" +
            "Ask this question now. You have NOT been given the answer yet - it follows once you have asked." +
            ambiguity
        )
        session?.send(["type": "response.create"])
    }

    /// Drop the finished card's messages (DESIGN.md section 4.2 - the
    /// Realtime API resubmits full context every turn).
    private func clearHistory() {
        for id in itemIds {
            session?.send(["type": "conversation.item.delete", "item_id": id])
        }
        itemIds = []
    }

    private func replyToTool(_ callId: String, _ output: [String: Any], respond: Bool = false) {
        session?.send([
            "type": "conversation.item.create",
            "item": ["type": "function_call_output", "call_id": callId, "output": (try? String(data: JSONSerialization.data(withJSONObject: output), encoding: .utf8)) ?? "{}"],
        ])
        if respond { session?.send(["type": "response.create"]) }
    }

    /// Answer a tool call that is being deliberately not acted on, without
    /// giving the model a turn - the call that IS acted on gives it one.
    private func refuseTool(_ item: [String: Any], _ error: String) {
        guard let callId = item["call_id"] as? String, !handledCallIds.contains(callId) else { return }
        handledCallIds.insert(callId)
        gradedCallIds.insert(callId)
        replyToTool(callId, ["ok": false, "error": error])
    }

    private func fileFeedback(kind: String, transcript: String, card: Flashcard?, reviewId: String?, turnUser: [String], turnAssistant: [String]) {
        guard feedbackOptIn else { return }
        FeedbackRepository.log(
            uid: uid,
            transcript: transcript.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: kind,
            cardId: card?.id,
            reviewId: reviewId,
            cardFront: card?.front,
            cardBack: card?.back,
            userTranscript: turnUser.isEmpty ? nil : turnUser.joined(separator: "\n"),
            assistantTranscript: turnAssistant.isEmpty ? nil : turnAssistant.joined(separator: "\n"),
            realtimeModel: "gpt-realtime-2.1",
            transcribeModel: "gpt-transcribe",
            promptVersion: "2026-10-20.1+fb"
        )
    }

    private func handleEvent(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }
        switch type {
        case "conversation.item.created":
            if let item = event["item"] as? [String: Any], item["type"] as? String == "message", let id = item["id"] as? String {
                itemIds.append(id)
            }
        case "conversation.item.input_audio_transcription.completed":
            if let transcript = event["transcript"] as? String, !transcript.trimmingCharacters(in: .whitespaces).isEmpty {
                turnUser.append(transcript.trimmingCharacters(in: .whitespaces))
            }
        case "response.done":
            handleResponseDone(event)
        case "error":
            let message = (event["error"] as? [String: Any])?["message"] as? String ?? "Realtime error"
            errorMessage = message
        default:
            break
        }
    }

    private func handleResponseDone(_ event: [String: Any]) {
        let output = ((event["response"] as? [String: Any])?["output"] as? [[String: Any]]) ?? []

        for item in output {
            for part in (item["content"] as? [[String: Any]]) ?? [] {
                if let spoken = part["transcript"] as? String, !spoken.trimmingCharacters(in: .whitespaces).isEmpty {
                    turnAssistant.append(spoken.trimmingCharacters(in: .whitespaces))
                }
            }
        }

        let calls = output.filter { $0["type"] as? String == "function_call" }
        let recovery = calls.first { $0["name"] as? String == "restart_card" }
            ?? calls.first { $0["name"] as? String == "go_back_to_previous_card" }

        var handled = false
        for call in calls {
            guard let name = call["name"] as? String,
                  ["record_grade", "restart_card", "go_back_to_previous_card", "record_feedback"].contains(name)
            else { continue }

            if let recovery, !(call["call_id"] as? String == recovery["call_id"] as? String) {
                refuseTool(call, "Not done: a recovery tool was called in the same turn, and only that was acted on.")
            } else {
                switch name {
                case "record_grade": handleRecordGrade(call)
                case "restart_card": handleRestart(call)
                case "go_back_to_previous_card": handleGoBack(call)
                default: handleRecordFeedback(call)
                }
            }
            handled = true
        }

        guard !handled, backInjected == false, let card = queue.first else { return }
        backInjected = true
        sendSystemText(
            "The correct answer (back) for the card you just asked is: \(card.back)\n" +
            "Keep it to yourself until the user has answered, then judge their spoken answer against it and follow the rating rules."
        )
    }

    private func handleRecordGrade(_ item: [String: Any]) {
        guard let callId = item["call_id"] as? String, !gradedCallIds.contains(callId) else { return }
        gradedCallIds.insert(callId)
        guard let card = queue.first else { return }

        let argsString = item["arguments"] as? String ?? "{}"
        let args = (try? JSONSerialization.jsonObject(with: Data(argsString.utf8)) as? [String: Any]) ?? [:]
        let ratingName = (args["rating"] as? String ?? "").lowercased()
        let ratingMap: [String: Rating] = ["again": .again, "hard": .hard, "good": .good, "easy": .easy]
        guard let rating = ratingMap[ratingName] else {
            replyToTool(callId, [
                "ok": false,
                "error": "No valid rating. Nothing was logged. Ask the user for a rating (Again, Hard, Good or Easy), wait for their spoken reply, then call record_grade again with what they said.",
            ], respond: true)
            return
        }

        let now = Date()

        let replacing = pendingReplacement?.cardId == card.id ? pendingReplacement?.reviewId : nil
        pendingReplacement = nil
        let restartCount = restarts?.cardId == card.id ? restarts!.count : 0
        restarts = nil

        let queueBefore = queue
        let turnUserBefore = turnUser
        let turnAssistantBefore = turnAssistant

        let telemetry = ReviewRepository.Telemetry(
            mode: "voice",
            revealMs: nil,
            llmJudgedCorrect: args["judgedCorrect"] as? Bool,
            // The FIRST thing the user said on this card - the retrieval attempt,
            // not whatever utterance happened to arrive last (see review.ts).
            userAnswerTranscript: turnUserBefore.first,
            llmRationale: args["rationale"] as? String,
            afterRollback: replacing != nil,
            replacesReviewId: replacing,
            restartCount: restartCount
        )

        let durationMs = Int(now.timeIntervalSince(cardShownAt) * 1000)
        guard let result = ReviewRepository.gradeCard(uid: uid, card: card, rating: rating, durationMs: durationMs, telemetry: telemetry, now: now) else { return }

        replyToTool(callId, ["ok": true])
        reviewed += 1

        let t = now
        let rest = Array(queue.dropFirst())
        let soon = result.next.due.dateValue().timeIntervalSince(t) * 1000 < FSRSBridge.shared.sessionHorizonMs
        let nextQueue = soon ? rest + [result.next] : rest

        lastGrade = LastGrade(card: card, reviewId: result.reviewId, queue: queueBefore, requeued: soon, turnUser: turnUserBefore, turnAssistant: turnAssistantBefore)

        queue = nextQueue
        remaining = queue.count

        clearHistory()

        if let next = queue.first {
            injectCard(next, justGraded: true)
        } else {
            sendSystemText(
                "That was the final card of the session - there is no next question. " +
                "Say one short closing line and nothing more. Do not ask anything further and do not start another card."
            )
            session?.send(["type": "response.create"])
            Task { await finish() }
        }
    }

    /// Start the card in flight again from its question - the default
    /// recovery. Nothing has been logged for it yet, so nothing is undone.
    private func handleRestart(_ item: [String: Any]) {
        guard let callId = item["call_id"] as? String, !handledCallIds.contains(callId) else { return }
        handledCallIds.insert(callId)

        guard let card = queue.first else {
            replyToTool(callId, ["ok": false, "error": "There is no card in flight to restart."])
            return
        }

        if feedbackOptIn {
            let argsString = item["arguments"] as? String ?? "{}"
            let args = (try? JSONSerialization.jsonObject(with: Data(argsString.utf8)) as? [String: Any]) ?? [:]
            fileFeedback(kind: "restart", transcript: args["feedback"] as? String ?? "", card: card, reviewId: nil, turnUser: turnUser, turnAssistant: turnAssistant)
        }

        restarts = (card.id ?? "", restarts?.cardId == card.id ? restarts!.count + 1 : 1)

        replyToTool(callId, ["ok": true])
        clearHistory()
        injectCard(card)
    }

    /// Undo the previous grade and put that card back at the head of the
    /// queue - only on the user's explicit say-so.
    private func handleGoBack(_ item: [String: Any]) {
        guard let callId = item["call_id"] as? String, !handledCallIds.contains(callId) else { return }
        handledCallIds.insert(callId)

        guard let last = lastGrade else {
            replyToTool(callId, [
                "ok": false,
                "error": "There is no previous card in this session to go back to. Tell the user briefly and carry on with the card you are on.",
            ], respond: true)
            return
        }
        lastGrade = nil

        ReviewRepository.undoGrade(uid: uid, before: last.card, reviewId: last.reviewId)

        if feedbackOptIn {
            let argsString = item["arguments"] as? String ?? "{}"
            let args = (try? JSONSerialization.jsonObject(with: Data(argsString.utf8)) as? [String: Any]) ?? [:]
            fileFeedback(kind: "rollback", transcript: args["feedback"] as? String ?? "", card: last.card, reviewId: last.reviewId, turnUser: last.turnUser, turnAssistant: last.turnAssistant)
        }

        queue = last.queue
        remaining = queue.count
        reviewed = max(0, reviewed - 1)

        pendingReplacement = (last.card.id ?? "", last.reviewId)
        restarts = nil

        replyToTool(callId, ["ok": true])
        clearHistory()
        injectCard(last.card)
    }

    /// Standalone feedback: the card in flight is untouched, nothing is
    /// redone.
    private func handleRecordFeedback(_ item: [String: Any]) {
        guard let callId = item["call_id"] as? String, !handledCallIds.contains(callId) else { return }
        handledCallIds.insert(callId)

        let argsString = item["arguments"] as? String ?? "{}"
        let args = (try? JSONSerialization.jsonObject(with: Data(argsString.utf8)) as? [String: Any]) ?? [:]
        fileFeedback(kind: "standalone", transcript: args["transcript"] as? String ?? "", card: queue.first, reviewId: nil, turnUser: turnUser, turnAssistant: turnAssistant)

        replyToTool(callId, ["ok": true])
        sendSystemText(
            "Logged. Carry on with the card you are on - do not re-read the question unless the user asks you to, and do not start a new card."
        )
        session?.send(["type": "response.create"])
    }

    func endSession() {
        Task { await finish(immediate: true) }
    }

    private func finish(immediate: Bool = false) async {
        if !immediate {
            session?.setMuted(true)
            await session?.waitForAudioIdle()
        }
        session?.close()
        session = nil
        nextDue = await ReviewRepository.fetchNextDue(uid: uid, now: Date())
        phase = .done
    }
}
