import AVFoundation
import Foundation

enum VoicePhase: Equatable {
    case idle, connecting, active, done
}

enum VoiceState: Equatable {
    case idle, listening, thinking, speaking
}

/// Mirrors the core loop of `src/routes/VoiceReview.tsx` - connect, ask,
/// grade, repeat. Restart/go-back recovery and feedback capture are left
/// out of this pass (see VoiceReviewPrompt.swift).
@MainActor
final class VoiceReviewViewModel: ObservableObject {
    @Published var phase: VoicePhase = .idle
    @Published var voiceState: VoiceState = .idle
    @Published var muted = false
    @Published var errorMessage: String?
    @Published var reviewed = 0
    @Published var remaining = 0
    @Published var nextDue: Flashcard?

    private var uid = ""
    // No language picker built yet on iOS (web default - src/lib/settings.ts
    // DEFAULT_LANGUAGES). The Realtime API rejects an empty array here.
    private var languages: [String] = ["en"]
    private var queue: [Flashcard] = []
    private var session: RealtimeSession?
    private var itemIds: [String] = []
    private var backInjected = false
    private var gradedCallIds = Set<String>()
    private var cardShownAt = Date()

    func loadQueue(uid: String) async {
        self.uid = uid
        let newPerDay = await ReviewRepository.newCardsPerDay(uid: uid)
        queue = await ReviewRepository.fetchDueCards(uid: uid, now: Date(), newPerDay: newPerDay)
        remaining = queue.count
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
            let token = try await RealtimeTokenClient.mintToken()
            let newSession = try await RealtimeSession.create(token: token) { [weak self] event in
                Task { @MainActor in self?.handleEvent(event) }
            }
            session = newSession

            newSession.send([
                "type": "session.update",
                "session": [
                    "type": "realtime",
                    "instructions": VoiceReviewPrompt.systemPrompt,
                    "tools": [VoiceReviewPrompt.recordGradeTool],
                    "audio": [
                        "input": [
                            "turn_detection": ["type": "server_vad"],
                            "transcription": ["model": "gpt-transcribe", "languages": languages],
                        ],
                    ],
                ],
            ])

            phase = .active
            voiceState = .thinking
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

    private func injectCard(_ card: Flashcard) {
        guard session != nil else { return }
        cardShownAt = Date()
        backInjected = false
        sendSystemText(
            "New card. cardId: \"\(card.id ?? "")\"\n" +
            "Question (front): \(card.front)\n" +
            "Ask this question now. You have NOT been given the answer yet - it follows once you have asked."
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

    private func handleEvent(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }
        switch type {
        case "conversation.item.created":
            if let item = event["item"] as? [String: Any], item["type"] as? String == "message", let id = item["id"] as? String {
                itemIds.append(id)
            }
        case "input_audio_buffer.speech_started":
            voiceState = .listening
        case "input_audio_buffer.speech_stopped", "response.created":
            voiceState = .thinking
        case "response.done":
            voiceState = .listening
            handleResponseDone(event)
        case "error":
            let message = (event["error"] as? [String: Any])?["message"] as? String ?? "Realtime error"
            errorMessage = message
        default:
            if type.contains("audio"), type.contains("delta") { voiceState = .speaking }
        }
    }

    private func handleResponseDone(_ event: [String: Any]) {
        let output = ((event["response"] as? [String: Any])?["output"] as? [[String: Any]]) ?? []
        let calls = output.filter { $0["type"] as? String == "function_call" }

        var handled = false
        for call in calls where call["name"] as? String == "record_grade" {
            handleRecordGrade(call)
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
        let durationMs = Int(now.timeIntervalSince(cardShownAt) * 1000)
        guard let result = ReviewRepository.gradeCard(uid: uid, card: card, rating: rating, durationMs: durationMs, now: now) else { return }

        replyToTool(callId, ["ok": true])
        reviewed += 1

        let rest = Array(queue.dropFirst())
        let soon = result.next.due.dateValue().timeIntervalSince(now) * 1000 < FSRSBridge.shared.sessionHorizonMs
        queue = soon ? rest + [result.next] : rest
        remaining = queue.count

        clearHistory()

        if let next = queue.first {
            injectCard(next)
        } else {
            sendSystemText(
                "That was the final card of the session - there is no next question. " +
                "Say one short closing line and nothing more. Do not ask anything further and do not start another card."
            )
            session?.send(["type": "response.create"])
            Task { await finish() }
        }
    }

    func toggleMuted() {
        muted.toggle()
        session?.setMuted(muted)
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
