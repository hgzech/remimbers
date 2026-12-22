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

/// One thing the user said, as the server's turn detection cut it.
private struct UserTurn {
    let itemId: String
    /// nil until the transcriber has reported; "" when it heard no words.
    var transcript: String?
    var failed = false
}

/// Began as a mirror of `src/routes/VoiceReview.tsx`: connect, ask, grade,
/// repeat, plus the restart_card/go_back_to_previous_card recovery tools
/// and opt-in feedback capture (DESIGN.md sections 3.2 and 4.5).
///
/// It has since gone further than the web version on turn-taking. The
/// grader holds the card's answer while the user is still thinking, so:
/// - it may stay silent on an unfinished answer (wait_for_answer), and is
///   nudged to ask "Still thinking?" if the quiet goes on;
/// - no verdict stands, and no grade is saved, unless a second check that
///   never sees the answer (the "witness") finds an actual attempt in the
///   transcript of what the user said.
@MainActor
final class VoiceReviewViewModel: ObservableObject {
    @Published var phase: VoicePhase = .idle
    @Published var errorMessage: String?
    @Published var reviewed = 0
    @Published var remaining = 0
    @Published var nextDue: Flashcard?

    private var uid = ""
    // No language picker on iOS yet: this is read from the setting the web
    // app writes (src/lib/settings.ts), English when unset. The Realtime API
    // rejects an empty array here.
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

    // Turn-taking state. `cardEpoch` changes whenever the card in flight
    // is (re)started, so work that finishes late can tell it is stale.
    private var cardEpoch = 0
    private var userTurns: [UserTurn] = []
    private var userSpeaking = false
    private var activeResponseId: String?
    private var nudgeTask: Task<Void, Never>?
    private var nudged = false
    private var askedToWait = false
    private var lastVerdict: String?
    private var witnessTask: Task<VoiceReviewPrompt.Witness, Never>?
    private var witnessResponseIds = Set<String>()
    private var witnessWaiters: [String: CheckedContinuation<String?, Never>] = [:]

    func loadQueue(uid: String) async {
        self.uid = uid
        async let newPerDay = ReviewRepository.newCardsPerDay(uid: uid)
        async let optIn = ReviewRepository.feedbackOptIn(uid: uid)
        async let spoken = ReviewRepository.languages(uid: uid)
        let (perDay, feedback, langs) = await (newPerDay, optIn, spoken)
        feedbackOptIn = feedback
        languages = langs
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

            var tools: [[String: Any]] = [VoiceReviewPrompt.recordGradeTool, VoiceReviewPrompt.waitTool, VoiceReviewPrompt.restartTool, VoiceReviewPrompt.goBackTool]
            if feedbackOptIn { tools.append(VoiceReviewPrompt.recordFeedbackTool) }

            newSession.send([
                "type": "session.update",
                "session": [
                    "type": "realtime",
                    "instructions": VoiceReviewPrompt.buildSystemPrompt(feedbackOptIn: feedbackOptIn),
                    "tools": tools,
                    "audio": [
                        "input": [
                            "turn_detection": VoiceReviewPrompt.turnDetection,
                            "noise_reduction": VoiceReviewPrompt.noiseReduction,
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
    private func injectCard(_ card: Flashcard, justGraded: Bool = false, preface: String? = nil) {
        guard session != nil else { return }
        cardShownAt = Date()
        backInjected = false
        turnUser = []
        turnAssistant = []
        resetTurnTaking()

        sendSystemText(VoiceReviewPrompt.questionText(
            cardId: card.id ?? "", front: card.front, preface: preface,
            justGraded: justGraded, feedbackOptIn: feedbackOptIn
        ))
        session?.send(["type": "response.create"])
    }

    /// A fresh start for everything that tracks the answer in flight.
    private func resetTurnTaking() {
        cardEpoch += 1
        userTurns = []
        nudgeTask?.cancel()
        nudgeTask = nil
        nudged = false
        askedToWait = false
        lastVerdict = nil
        witnessTask = nil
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
            promptVersion: VoiceReviewPrompt.promptVersion + (feedbackOptIn ? "+fb" : "")
        )
    }

    private func handleEvent(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }
        switch type {
        case "conversation.item.created", "conversation.item.added":
            if let item = event["item"] as? [String: Any], item["type"] as? String == "message",
               let id = item["id"] as? String, !itemIds.contains(id) {
                itemIds.append(id)
            }
        case "input_audio_buffer.speech_started":
            userSpeaking = true
            nudgeTask?.cancel()
        case "input_audio_buffer.speech_stopped":
            userSpeaking = false
        case "input_audio_buffer.committed":
            if let id = event["item_id"] as? String, !userTurns.contains(where: { $0.itemId == id }) {
                userTurns.append(UserTurn(itemId: id))
            }
        case "conversation.item.input_audio_transcription.completed":
            let transcript = (event["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            settleTurn(event["item_id"] as? String, transcript: transcript, failed: false)
            if !transcript.isEmpty { turnUser.append(transcript) }
        case "conversation.item.input_audio_transcription.failed":
            settleTurn(event["item_id"] as? String, transcript: "", failed: true)
        case "response.created":
            guard let response = event["response"] as? [String: Any], let id = response["id"] as? String else { break }
            if (response["metadata"] as? [String: Any])?["purpose"] as? String == "witness" {
                witnessResponseIds.insert(id)
            } else {
                activeResponseId = id
            }
        case "response.done":
            let response = event["response"] as? [String: Any] ?? [:]
            let id = response["id"] as? String ?? ""
            let metadata = response["metadata"] as? [String: Any]
            if witnessResponseIds.remove(id) != nil || metadata?["purpose"] as? String == "witness" {
                let text = VoiceReviewPrompt.responseText((response["output"] as? [[String: Any]]) ?? [])
                if let key = metadata?["id"] as? String {
                    witnessWaiters.removeValue(forKey: key)?.resume(returning: text.isEmpty ? nil : text)
                }
                break
            }
            if activeResponseId == id { activeResponseId = nil }
            handleResponseDone(event)
        case "error":
            let error = event["error"] as? [String: Any]
            // Errors answering our own housekeeping events (the witness
            // check, cutting a reply short) are not the user's problem.
            if let source = error?["event_id"] as? String {
                if source.hasPrefix("witness-") {
                    witnessWaiters.removeValue(forKey: String(source.dropFirst("witness-".count)))?.resume(returning: nil)
                    break
                }
                if source.hasPrefix("quiet-") { break }
            }
            errorMessage = error?["message"] as? String ?? "Realtime error"
        default:
            break
        }
    }

    private func settleTurn(_ itemId: String?, transcript: String, failed: Bool) {
        guard let itemId else { return }
        if let index = userTurns.firstIndex(where: { $0.itemId == itemId }) {
            userTurns[index].transcript = transcript
            userTurns[index].failed = failed
        } else {
            userTurns.append(UserTurn(itemId: itemId, transcript: transcript, failed: failed))
        }
    }

    private func handleResponseDone(_ event: [String: Any]) {
        let output = ((event["response"] as? [String: Any])?["output"] as? [[String: Any]]) ?? []

        let spoken = VoiceReviewPrompt.responseText(output)
        if !spoken.isEmpty { turnAssistant.append(spoken) }

        // A call that was cut off mid-generation has no usable arguments.
        let calls = output.filter {
            $0["type"] as? String == "function_call" && ($0["status"] as? String ?? "completed") == "completed"
        }
        let recovery = calls.first { $0["name"] as? String == "restart_card" }
            ?? calls.first { $0["name"] as? String == "go_back_to_previous_card" }

        var handled = false
        for call in calls {
            guard let name = call["name"] as? String,
                  ["record_grade", "wait_for_answer", "restart_card", "go_back_to_previous_card", "record_feedback"].contains(name)
            else { continue }

            if let recovery, !(call["call_id"] as? String == recovery["call_id"] as? String) {
                refuseTool(call, "Not done: a recovery tool was called in the same turn, and only that was acted on.")
            } else {
                switch name {
                case "record_grade": handleRecordGrade(call)
                case "wait_for_answer": handleWait(call)
                case "restart_card": handleRestart(call)
                case "go_back_to_previous_card": handleGoBack(call)
                default: handleRecordFeedback(call)
                }
            }
            handled = true
        }

        guard !handled, let card = queue.first else { return }
        if !backInjected {
            backInjected = true
            sendSystemText(VoiceReviewPrompt.answerText(back: card.back))
        } else if !spoken.isEmpty, VoiceReviewPrompt.looksLikeVerdict(spoken) {
            verdictSpoken(spoken, card: card)
        }
    }

    // MARK: - Waiting on an unfinished answer

    /// The model chose to keep listening. It gets no turn from this - the
    /// user's next words give it one - but if the quiet goes on, it is asked
    /// to check in, once per card.
    private func handleWait(_ item: [String: Any]) {
        guard let callId = item["call_id"] as? String, !handledCallIds.contains(callId) else { return }
        handledCallIds.insert(callId)
        replyToTool(callId, ["ok": true])

        let argsString = item["arguments"] as? String ?? "{}"
        let args = (try? JSONSerialization.jsonObject(with: Data(argsString.utf8)) as? [String: Any]) ?? [:]
        let reason = args["reason"] as? String ?? ""
        // "Wait until I'm done" holds for the rest of the card, whatever
        // reason the later waits give.
        if reason == "asked_to_wait" { askedToWait = true }
        nudgeTask?.cancel()
        guard !nudged, !askedToWait, let delay = VoiceReviewPrompt.nudgeDelay(reason: reason) else { return }

        let epoch = cardEpoch
        nudgeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, epoch == self.cardEpoch, self.phase == .active,
                  !self.userSpeaking, self.activeResponseId == nil
            else { return }
            self.nudged = true
            self.sendSystemText(VoiceReviewPrompt.nudgeText)
            self.session?.send(["type": "response.create"])
        }
    }

    // MARK: - The witness: did the user actually answer?

    /// What the user said on this card that the transcriber made words of.
    private var said: [String] {
        userTurns.compactMap { $0.transcript }.filter { !$0.isEmpty }
    }

    /// Check the transcript for an actual attempt, without the card's
    /// answer in sight. Runs at most once per (re)start of a card; the
    /// result is reused by record_grade.
    private func witness(for card: Flashcard) -> Task<VoiceReviewPrompt.Witness, Never> {
        if let witnessTask { return witnessTask }
        let epoch = cardEpoch
        let task = Task { [weak self] () -> VoiceReviewPrompt.Witness in
            guard let self else { return .unavailable }
            // The transcript of the last thing said trails the model's reply.
            let deadline = Date().addingTimeInterval(1.5)
            while self.userTurns.contains(where: { $0.transcript == nil }), Date() < deadline, epoch == self.cardEpoch {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard epoch == self.cardEpoch else { return .unavailable }

            let said = self.said
            if said.isEmpty {
                // "Nothing" only when every turn is accounted for and empty.
                // Anything less certain lets the verdict through, flagged.
                let unsure = self.userTurns.isEmpty || self.userTurns.contains { $0.transcript == nil || $0.failed }
                return unsure ? .unavailable : .nothing
            }
            guard let reply = await self.askWitness(front: card.front, utterances: said) else { return .unavailable }
            return VoiceReviewPrompt.parseWitness(reply)
        }
        witnessTask = task
        return task
    }

    private func askWitness(front: String, utterances: [String]) async -> String? {
        guard let session else { return nil }
        let id = UUID().uuidString
        var request = VoiceReviewPrompt.witnessRequest(front: front, utterances: utterances, id: id)
        request["event_id"] = "witness-\(id)"
        return await withCheckedContinuation { continuation in
            witnessWaiters[id] = continuation
            session.send(request)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.witnessWaiters.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
    }

    /// The model has pronounced a verdict. Check, while it is still being
    /// spoken, that the user said something to pronounce on.
    private func verdictSpoken(_ spoken: String, card: Flashcard) {
        lastVerdict = spoken
        let epoch = cardEpoch
        let check = witness(for: card)
        Task { [weak self] in
            let result = await check.value
            guard let self, epoch == self.cardEpoch, self.phase == .active else { return }
            let correct = VoiceReviewPrompt.saysCorrect(spoken)
            if !result.supports(correct: correct) {
                self.rejectVerdict(witness: result, leaked: !correct)
            }
        }
    }

    /// Take back a verdict given on something that was not an answer.
    /// Nothing has been logged for the card, so nothing is undone.
    ///
    /// `leaked` says whether the verdict gave the answer away. If not
    /// ("Correct..."), the card simply carries on. If it did, the card
    /// cannot be fairly answered now, so it goes to the back of the queue
    /// ungraded.
    private func rejectVerdict(witness: VoiceReviewPrompt.Witness, leaked: Bool) {
        guard let card = queue.first, session != nil else { return }

        if activeResponseId != nil {
            session?.send(["type": "response.cancel", "event_id": "quiet-cancel-\(cardEpoch)"])
        }
        session?.send(["type": "output_audio_buffer.clear", "event_id": "quiet-clear-\(cardEpoch)"])

        fileFeedback(
            kind: "witness",
            transcript: "auto: verdict without an answer (\(witness.rawValue)\(leaked ? ", answer given away" : "")): \(lastVerdict ?? "")",
            card: card, reviewId: nil, turnUser: turnUser, turnAssistant: turnAssistant
        )
        restarts = (card.id ?? "", restarts?.cardId == card.id ? restarts!.count + 1 : 1)

        clearHistory()
        if !leaked {
            resumeCard(card)
        } else if queue.count > 1 {
            queue = Array(queue.dropFirst()) + [card]
            restarts = nil
            injectCard(queue[0], preface: "Sorry - I jumped in too early. We'll come back to that one.")
        } else {
            injectCard(card, preface: "Sorry - I jumped in too early. Let's try that one again.")
        }
    }

    /// Put the card back to "asked, not yet answered" without asking it
    /// again: the model's memory of the discarded exchange is gone, so it
    /// is handed the card afresh, both halves, and told where things stand.
    private func resumeCard(_ card: Flashcard) {
        resetTurnTaking()
        backInjected = true
        sendSystemText(VoiceReviewPrompt.resumeText(cardId: card.id ?? "", front: card.front, back: card.back))
        session?.send(["type": "response.create"])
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

        // No grade is saved on the grader's word alone: the witness has to
        // have found an answer in what the user said. Usually this was
        // settled while the verdict was being spoken, so nothing waits here.
        nudgeTask?.cancel()
        let judgedCorrect = args["judgedCorrect"] as? Bool
        let epoch = cardEpoch
        let check = witness(for: card)
        Task { [weak self] in
            let result = await check.value
            guard let self else { return }
            guard epoch == self.cardEpoch, self.phase == .active, self.queue.first?.id == card.id else {
                self.replyToTool(callId, ["ok": false, "error": "Not logged: this card was started over."])
                return
            }
            guard result.supports(correct: judgedCorrect ?? false) else {
                self.replyToTool(callId, ["ok": false, "error": "Not logged: the user gave no answer on this card."])
                self.rejectVerdict(witness: result, leaked: !(judgedCorrect ?? false))
                return
            }
            self.commitGrade(callId: callId, card: card, rating: rating, args: args, witness: result)
        }
    }

    private func commitGrade(callId: String, card: Flashcard, rating: Rating, args: [String: Any], witness: VoiceReviewPrompt.Witness) {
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
            // The FIRST thing the user said on this card (see review.ts) -
            // which may be "give me a second". The whole of it is below.
            userAnswerTranscript: turnUserBefore.first,
            llmRationale: args["rationale"] as? String,
            userTurnTranscripts: turnUserBefore,
            llmHeardAnswer: args["heardAnswer"] as? String,
            witness: witness.rawValue,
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
            resetTurnTaking()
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
        nudgeTask?.cancel()
        for (_, waiter) in witnessWaiters { waiter.resume(returning: nil) }
        witnessWaiters = [:]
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
