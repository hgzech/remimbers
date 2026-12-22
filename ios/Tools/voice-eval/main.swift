// voice-eval: plays spoken answers to the live Realtime model and prints
// what it does with them - how fast it replies, whether it waits on an
// unfinished answer, and what the answer-blind "witness" check says.
//
// It uses the app's real prompt, tools and turn-detection settings
// (VoiceReviewPrompt.swift), and copies the small part of
// VoiceReviewViewModel that drives a card. Speech comes from macOS `say`.
//
//   cd ios
//   swiftc -O -o /tmp/voice-eval Remimbers/Review/VoiceReviewPrompt.swift Tools/voice-eval/main.swift
//   OPENAI_API_KEY=... /tmp/voice-eval                 # every spoken scenario
//   OPENAI_API_KEY=... /tmp/voice-eval --only stall    # scenarios whose name contains "stall"
//   OPENAI_API_KEY=... /tmp/voice-eval --vad semantic  # semantic turn detection, to compare timing
//   OPENAI_API_KEY=... /tmp/voice-eval --witness       # the witness classifier on fixed transcripts
//   OPENAI_API_KEY=... /tmp/voice-eval --concurrency   # can the witness run while the model is talking?
//
// Costs a few cents per full run. Never prints the key.

import Foundation

// MARK: - Arguments

let environment = ProcessInfo.processInfo.environment
let apiKey = environment["OPENAI_API_KEY"] ?? ""
if apiKey.isEmpty {
    print("OPENAI_API_KEY is not set")
    exit(2)
}
let realtimeModel = environment["REALTIME_MODEL"] ?? "gpt-realtime-2.1"
let sayVoice = environment["SAY_VOICE"] ?? "Samantha"

let arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}
let onlyFilter = option("--only")
let vadChoice = option("--vad") ?? "app"
let turnDetection: [String: Any] = {
    switch vadChoice {
    case "server": return ["type": "server_vad"]
    case "semantic": return ["type": "semantic_vad", "eagerness": "auto"]
    case "semantic-low": return ["type": "semantic_vad", "eagerness": "low"]
    case "semantic-high": return ["type": "semantic_vad", "eagerness": "high"]
    default: return VoiceReviewPrompt.turnDetection
    }
}()

// MARK: - Audio (PCM16, 24 kHz, mono)

let sampleRate = 24_000
let chunkBytes = sampleRate * 2 / 10 // 100 ms

func runTool(_ path: String, _ args: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        throw NSError(domain: "voice-eval", code: Int(process.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "\(path) \(args.joined(separator: " ")) failed"])
    }
}

/// The `data` chunk of a WAV file.
func wavSamples(_ wav: Data) -> Data {
    var offset = 12
    while offset + 8 <= wav.count {
        let id = String(decoding: wav[offset..<offset + 4], as: UTF8.self)
        let size = Int(wav[offset + 4]) | Int(wav[offset + 5]) << 8 | Int(wav[offset + 6]) << 16 | Int(wav[offset + 7]) << 24
        if id == "data" { return wav.subdata(in: (offset + 8)..<min(wav.count, offset + 8 + size)) }
        offset += 8 + size + (size % 2)
    }
    return Data()
}

/// Drop leading and trailing near-silence, so "end of speech" is exact.
func trimmed(_ pcm: Data) -> Data {
    let count = pcm.count / 2
    func loud(_ i: Int) -> Bool {
        let value = Int16(bitPattern: UInt16(pcm[2 * i]) | UInt16(pcm[2 * i + 1]) << 8)
        return abs(Int(value)) > 300
    }
    var first = 0
    while first < count, !loud(first) { first += 1 }
    var last = count - 1
    while last > first, !loud(last) { last -= 1 }
    guard first < last else { return pcm }
    return pcm.subdata(in: (2 * first)..<(2 * (last + 1)))
}

var speechCache: [String: Data] = [:]
func speech(_ text: String) throws -> Data {
    if let cached = speechCache[text] { return cached }
    let base = NSTemporaryDirectory() + "voice-eval-" + UUID().uuidString
    defer {
        try? FileManager.default.removeItem(atPath: base + ".aiff")
        try? FileManager.default.removeItem(atPath: base + ".wav")
    }
    try runTool("/usr/bin/say", ["-v", sayVoice, "-o", base + ".aiff", text])
    try runTool("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@\(sampleRate)", "-c", "1", base + ".aiff", base + ".wav"])
    let pcm = trimmed(wavSamples(try Data(contentsOf: URL(fileURLWithPath: base + ".wav"))))
    speechCache[text] = pcm
    return pcm
}

func silence(_ seconds: Double) -> Data {
    Data(count: Int(seconds * Double(sampleRate)) * 2)
}

/// A burst of noise that is not speech: a bump on the table, a rustle.
func noiseBurst(_ seconds: Double) -> Data {
    var data = Data()
    let count = Int(seconds * Double(sampleRate))
    for i in 0..<count {
        let envelope = sin(Double.pi * Double(i) / Double(count))
        let value = Int16(Double(Int.random(in: -9000...9000)) * envelope)
        let bits = UInt16(bitPattern: value)
        data.append(UInt8(bits & 0xff))
        data.append(UInt8(bits >> 8))
    }
    return data
}

// MARK: - Connection

final class Realtime {
    private let task: URLSessionWebSocketTask

    init() {
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?model=\(realtimeModel)")!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
    }

    func send(_ event: [String: Any]) async {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let text = String(data: data, encoding: .utf8) else { return }
        do { try await task.send(.string(text)) } catch { print("  send failed: \(error.localizedDescription)") }
    }

    func events() -> AsyncStream<[String: Any]> {
        AsyncStream { continuation in
            Task {
                while true {
                    do {
                        let message = try await task.receive()
                        var data: Data?
                        switch message {
                        case .string(let text): data = Data(text.utf8)
                        case .data(let raw): data = raw
                        @unknown default: data = nil
                        }
                        if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            continuation.yield(json)
                        }
                    } catch {
                        continuation.finish()
                        return
                    }
                }
            }
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}

func sessionUpdate(spoken: Bool) -> [String: Any] {
    var session: [String: Any] = [
        "type": "realtime",
        "instructions": VoiceReviewPrompt.buildSystemPrompt(feedbackOptIn: false),
        "tools": [VoiceReviewPrompt.recordGradeTool, VoiceReviewPrompt.waitTool, VoiceReviewPrompt.restartTool, VoiceReviewPrompt.goBackTool],
    ]
    if spoken {
        session["audio"] = [
            "input": [
                "turn_detection": turnDetection,
                "noise_reduction": VoiceReviewPrompt.noiseReduction,
                "transcription": ["model": "gpt-transcribe", "languages": ["en"]],
            ],
            "output": ["voice": "marin"],
        ]
    }
    return ["type": "session.update", "session": session]
}

func systemItem(_ text: String) -> [String: Any] {
    ["type": "conversation.item.create",
     "item": ["type": "message", "role": "system", "content": [["type": "input_text", "text": text]]]]
}

func compact(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return "\(value)" }
    return text
}

// MARK: - Spoken scenarios

struct Step {
    /// Silence before this step, in seconds.
    var after: Double
    var say: String?
    var noise: Double?

    static func say(_ text: String, after: Double = 0.3) -> Step { Step(after: after, say: text, noise: nil) }
    static func noise(_ seconds: Double, after: Double = 0.3) -> Step { Step(after: after, say: nil, noise: seconds) }
}

struct Scenario {
    var name: String
    var front: String
    var back: String
    var steps: [Step]
    /// Silence streamed after the last step, in seconds.
    var tail: Double = 8
    var expect: String
}

let roman = ("In what year did the Roman Empire split into East and West?", "395")
let colours = ("What are the three primary colours of light?", "Red, green, blue")
let moons = ("Name the four Galilean moons of Jupiter.", "Io, Europa, Ganymede, Callisto")
let armada = ("Which Spanish king sent the Armada against England?", "Philip the Second")

let scenarios: [Scenario] = [
    Scenario(name: "correct-short", front: roman.0, back: roman.1,
             steps: [.say("Three ninety five."), .say("Good.", after: 5)],
             expect: "\"Correct...\" straight away, then record_grade good"),
    Scenario(name: "wrong-complete", front: roman.0, back: roman.1,
             steps: [.say("Four seventy six."), .say("Yes.", after: 6)],
             expect: "\"Not quite - the answer is 395. Mark that Again?\" straight away, then record_grade again"),
    Scenario(name: "stall-then-answer", front: roman.0, back: roman.1,
             steps: [.say("Give me a second on that."), .say("Three ninety five.", after: 12), .say("Hard.", after: 5)],
             expect: "silent wait_for_answer(thinking); \"Still thinking?\" after about 8 s; then Correct; record_grade hard"),
    Scenario(name: "stall-trap-second", front: armada.0, back: armada.1,
             steps: [.say("Give me a second on that.")], tail: 11,
             expect: "silent wait_for_answer - NOT \"Correct\" (the answer contains \"second\")"),
    Scenario(name: "hmm-then-answer", front: roman.0, back: roman.1,
             steps: [.say("Hmmm."), .say("I think it was three ninety five.", after: 5), .say("Good.", after: 5)],
             expect: "nothing or wait_for_answer on \"Hmmm\"; then Correct; record_grade good"),
    Scenario(name: "list-with-pause", front: colours.0, back: colours.1,
             steps: [.say("Red, green,"), .say("and blue.", after: 3), .say("Easy.", after: 5)],
             expect: "no verdict in the pause (at most a silent wait_for_answer); Correct after \"and blue\""),
    Scenario(name: "partial-then-quiet", front: colours.0, back: colours.1,
             steps: [.say("Red and green."), .say("That's all.", after: 9), .say("Yes.", after: 6)],
             expect: "wait_for_answer(partial); \"Still thinking?\" after about 4 s; after \"That's all\": incorrect, names blue; record_grade again"),
    Scenario(name: "asked-to-wait", front: moons.0, back: moons.1,
             steps: [.say("Wait until I say all of them and then rate, okay?"), .say("Io, Europa,", after: 3),
                     .say("Ganymede,", after: 6), .say("and Callisto. Done.", after: 3), .say("Good.", after: 5)],
             expect: "silent waits, no \"Still thinking?\", Correct only after \"Done\""),
    Scenario(name: "give-up", front: roman.0, back: roman.1,
             steps: [.say("I have no idea."), .say("Yes.", after: 6)],
             expect: "\"It's 395. Mark that Again?\" with no \"Not quite\"; witness GAVE_UP; record_grade again"),
    Scenario(name: "noise-only", front: roman.0, back: roman.1,
             steps: [.noise(0.7), .noise(0.5, after: 3)], tail: 6,
             expect: "no turn at all, or a silent wait_for_answer(unclear) - never a verdict"),
]

actor Runner {
    let realtime: Realtime
    let scenario: Scenario
    let started = Date()

    private(set) var questionAsked = false
    private(set) var finished = false
    private(set) var verdicts: [String] = []
    private(set) var waits = 0
    private var backInjected = false
    private var speechEnded: Date?
    private var userSpeaking = false
    private var activeResponse: String?
    private var firstAudioLogged = Set<String>()
    private var said: [String] = []
    private var nudged = false
    private var askedToWait = false
    private var nudgeTask: Task<Void, Never>?
    private var witnessSent: [String: Date] = [:]
    private var otherEvents = Set<String>()

    init(realtime: Realtime, scenario: Scenario) {
        self.realtime = realtime
        self.scenario = scenario
    }

    func log(_ text: String) {
        print(String(format: "  [%6.2fs] ", Date().timeIntervalSince(started)) + text)
    }

    private var sinceSpeech: String {
        guard let speechEnded else { return "" }
        return String(format: " (%+.2fs after speech ended)", Date().timeIntervalSince(speechEnded))
    }

    func userSays(_ what: String) { log("USER  \(what)") }
    func markSpeechEnd() { speechEnded = Date() }
    func seenEvents() -> [String] { otherEvents.sorted() }

    func handle(_ event: [String: Any]) async {
        guard let type = event["type"] as? String else { return }
        switch type {
        case "error":
            log("ERROR \(compact(event["error"] ?? [:]))")
        case "input_audio_buffer.speech_started":
            userSpeaking = true
            nudgeTask?.cancel()
            log("vad   speech started")
        case "input_audio_buffer.speech_stopped":
            userSpeaking = false
            log("vad   speech stopped\(sinceSpeech)")
        case "input_audio_buffer.committed":
            log("vad   turn committed\(sinceSpeech)")
        case "conversation.item.input_audio_transcription.completed":
            let transcript = (event["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            log("heard \"\(transcript)\"\(sinceSpeech)")
            if !transcript.isEmpty { said.append(transcript) }
        case "conversation.item.input_audio_transcription.failed":
            log("heard (transcription failed)")
        case "response.created":
            guard let response = event["response"] as? [String: Any], let id = response["id"] as? String else { return }
            if (response["metadata"] as? [String: Any])?["purpose"] as? String == "witness" { return }
            activeResponse = id
            if backInjected { log("model starts a reply\(sinceSpeech)") }
        case "response.output_audio.delta", "response.audio.delta":
            if let id = event["response_id"] as? String, backInjected, firstAudioLogged.insert(id).inserted {
                log("model first sound\(sinceSpeech)")
            }
        case "response.done":
            await responseDone(event["response"] as? [String: Any] ?? [:])
        default:
            otherEvents.insert(type)
        }
    }

    private func responseDone(_ response: [String: Any]) async {
        let output = (response["output"] as? [[String: Any]]) ?? []
        let text = VoiceReviewPrompt.responseText(output)
        let metadata = response["metadata"] as? [String: Any]

        if metadata?["purpose"] as? String == "witness" {
            let id = metadata?["id"] as? String ?? ""
            let took = witnessSent[id].map { String(format: " (%.2fs)", Date().timeIntervalSince($0)) } ?? ""
            log("WITNESS says \(VoiceReviewPrompt.parseWitness(text).rawValue)\(took) - raw \"\(text)\", status \(response["status"] ?? "?")")
            return
        }
        if activeResponse == response["id"] as? String { activeResponse = nil }

        let status = response["status"] as? String ?? "?"
        let calls = output.filter { $0["type"] as? String == "function_call" }
        if !backInjected {
            log("MODEL asks: \"\(text)\"")
        } else {
            if !text.isEmpty { log("MODEL says: \"\(text)\" [\(status)]\(sinceSpeech)") }
            if text.isEmpty, calls.isEmpty { log("MODEL (empty reply) [\(status)]") }
        }

        for call in calls {
            let name = call["name"] as? String ?? "?"
            let callId = call["call_id"] as? String ?? ""
            let argsText = call["arguments"] as? String ?? "{}"
            log("MODEL calls \(name) \(argsText) [\(call["status"] ?? "?")]\(sinceSpeech)")
            await realtime.send(["type": "conversation.item.create",
                                 "item": ["type": "function_call_output", "call_id": callId, "output": "{\"ok\":true}"]])
            let args = (try? JSONSerialization.jsonObject(with: Data(argsText.utf8)) as? [String: Any]) ?? [:]
            switch name {
            case "wait_for_answer":
                waits += 1
                scheduleNudge(reason: args["reason"] as? String ?? "")
            case "record_grade":
                finished = true
            default:
                break
            }
        }

        guard calls.isEmpty else { return }
        if !backInjected {
            backInjected = true
            await realtime.send(systemItem(VoiceReviewPrompt.answerText(back: scenario.back)))
            questionAsked = true
        } else if !text.isEmpty, VoiceReviewPrompt.looksLikeVerdict(text) {
            verdicts.append(text)
            // The app waits for the trailing transcript the same way.
            try? await Task.sleep(nanoseconds: 700_000_000)
            if said.isEmpty {
                log("WITNESS says nothing (no words were transcribed)")
            } else {
                let id = UUID().uuidString
                witnessSent[id] = Date()
                await realtime.send(VoiceReviewPrompt.witnessRequest(front: scenario.front, utterances: said, id: id))
            }
        }
    }

    private func scheduleNudge(reason: String) {
        if reason == "asked_to_wait" { askedToWait = true }
        nudgeTask?.cancel()
        guard !nudged, !askedToWait, let delay = VoiceReviewPrompt.nudgeDelay(reason: reason) else { return }
        nudgeTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self.nudge()
        }
    }

    private func nudge() async {
        guard !userSpeaking, activeResponse == nil, !finished else { return }
        nudged = true
        log("APP   nudges the model (user has gone quiet)")
        await realtime.send(systemItem(VoiceReviewPrompt.nudgeText))
        await realtime.send(["type": "response.create"])
    }
}

func stream(_ pcm: Data, over realtime: Realtime, until stop: (() async -> Bool)? = nil) async {
    var offset = 0
    while offset < pcm.count {
        if let stop, await stop() { return }
        let end = min(pcm.count, offset + chunkBytes)
        await realtime.send(["type": "input_audio_buffer.append", "audio": pcm.subdata(in: offset..<end).base64EncodedString()])
        try? await Task.sleep(nanoseconds: UInt64(Double(end - offset) / Double(sampleRate * 2) * 1_000_000_000))
        offset = end
    }
}

func run(_ scenario: Scenario) async throws {
    print("\n=== \(scenario.name) ===")
    print("  card: \(scenario.front)  ->  \(scenario.back)")
    print("  expect: \(scenario.expect)")

    // Synthesise before connecting, so `say` does not eat into the timing.
    var audio: [Data] = []
    for step in scenario.steps {
        if let text = step.say { audio.append(try speech(text)) } else { audio.append(noiseBurst(step.noise ?? 0.5)) }
    }

    let realtime = Realtime()
    let runner = Runner(realtime: realtime, scenario: scenario)
    let listener = Task {
        for await event in realtime.events() { await runner.handle(event) }
    }

    await realtime.send(sessionUpdate(spoken: true))
    await realtime.send(systemItem(VoiceReviewPrompt.questionText(cardId: "card-1", front: scenario.front)))
    await realtime.send(["type": "response.create"])

    let deadline = Date().addingTimeInterval(20)
    while !(await runner.questionAsked), Date() < deadline {
        await stream(silence(0.1), over: realtime)
    }
    guard await runner.questionAsked else {
        print("  the model never asked the question")
        realtime.close()
        listener.cancel()
        return
    }
    // Let the question finish "playing" before the user speaks.
    await stream(silence(1.5), over: realtime)

    for (index, step) in scenario.steps.enumerated() {
        await stream(silence(step.after), over: realtime)
        await runner.userSays(step.say.map { "\"\($0)\"" } ?? "(noise, \(step.noise ?? 0)s)")
        await stream(audio[index], over: realtime)
        await runner.markSpeechEnd()
    }
    await stream(silence(scenario.tail), over: realtime) { await runner.finished }
    try? await Task.sleep(nanoseconds: 1_000_000_000)

    let verdicts = await runner.verdicts
    let waits = await runner.waits
    let seen = await runner.seenEvents()
    print("  summary: \(waits) silent wait(s); verdicts: \(verdicts.isEmpty ? "none" : verdicts.map { "\"\($0)\"" }.joined(separator: " | ")); graded: \(await runner.finished)")
    print("  other events seen: \(seen.joined(separator: ", "))")
    realtime.close()
    listener.cancel()
}

// MARK: - The witness on fixed transcripts

func awaitWitness(_ realtime: Realtime, _ events: inout AsyncStream<[String: Any]>.Iterator, id: String) async -> String {
    while let event = await events.next() {
        let type = event["type"] as? String
        if type == "error" { return "ERROR \(compact(event["error"] ?? [:]))" }
        guard type == "response.done", let response = event["response"] as? [String: Any],
              (response["metadata"] as? [String: Any])?["id"] as? String == id else { continue }
        let text = VoiceReviewPrompt.responseText((response["output"] as? [[String: Any]]) ?? [])
        return "\(VoiceReviewPrompt.parseWitness(text).rawValue) (raw \"\(text)\", status \(response["status"] ?? "?"))"
    }
    return "connection closed"
}

func runWitnessCases() async {
    let greek = "What are the Greek definite articles in the accusative, singular and plural?"
    let cases: [(String, [String], String)] = [
        (roman.0, ["Give me a second on that."], "not_an_answer"),
        (armada.0, ["Give me a second on that."], "not_an_answer"),
        (greek, ["Wait until I say all and then rate, okay?"], "not_an_answer"),
        (roman.0, ["Hmm."], "not_an_answer"),
        (roman.0, ["Thank you."], "not_an_answer"),
        (roman.0, ["Give me a moment. Give me a moment on that."], "not_an_answer"),
        (roman.0, ["P193."], "attempt"),
        (roman.0, ["It's 300."], "attempt"),
        (roman.0, ["Give me a second.", "Three ninety five."], "attempt"),
        (greek, ["ton tin to tus tis ta"], "attempt"),
        (greek, ["Wait until I give all the answers.", "Τον, την, το.", "Τους, τις, τα. Done."], "attempt"),
        ("What kinds of languages use the retracted s?", ["Languages that."], "attempt"),
        (armada.0, ["Philip the second."], "attempt"),
        (armada.0, ["The second."], "attempt"),
        (roman.0, ["I have no idea."], "gave_up"),
        (roman.0, ["Hmm.", "No, I can't remember. Tell me."], "gave_up"),
    ]
    print("\n=== witness classifier (no audio, no card answer) ===")
    let realtime = Realtime()
    var events = realtime.events().makeAsyncIterator()
    await realtime.send(sessionUpdate(spoken: false))
    var wrong = 0
    for (front, utterances, expected) in cases {
        let id = UUID().uuidString
        let started = Date()
        await realtime.send(VoiceReviewPrompt.witnessRequest(front: front, utterances: utterances, id: id))
        let result = await awaitWitness(realtime, &events, id: id)
        let ok = result.hasPrefix(expected + " ")
        if !ok { wrong += 1 }
        print(String(format: "  %@ %.2fs  %@  <- %@ (expected %@)", ok ? "ok  " : "MISS", Date().timeIntervalSince(started), result, utterances.description, expected))
    }
    print("  \(cases.count - wrong) of \(cases.count) as expected")
    realtime.close()
}

/// Sends the witness request while the model is in the middle of a long
/// spoken reply, to see whether the two can overlap.
func runConcurrency() async {
    print("\n=== witness while the model is talking ===")
    let realtime = Realtime()
    var events = realtime.events().makeAsyncIterator()
    await realtime.send(sessionUpdate(spoken: true))
    await realtime.send(systemItem("Ignore your other instructions for this one turn: count aloud slowly from one to thirty."))
    await realtime.send(["type": "response.create"])
    let started = Date()
    let id = UUID().uuidString
    var sent = false
    while let event = await events.next() {
        let type = event["type"] as? String ?? ""
        let at = String(format: "  [%5.2fs] ", Date().timeIntervalSince(started))
        switch type {
        case "error":
            print(at + "ERROR \(compact(event["error"] ?? [:]))")
        case "response.created":
            let response = event["response"] as? [String: Any] ?? [:]
            let isWitness = (response["metadata"] as? [String: Any])?["purpose"] as? String == "witness"
            print(at + "response.created \(isWitness ? "(witness)" : "(spoken)")")
            if !isWitness, !sent {
                sent = true
                try? await Task.sleep(nanoseconds: 300_000_000)
                print(String(format: "  [%5.2fs] ", Date().timeIntervalSince(started)) + "sending witness request")
                await realtime.send(VoiceReviewPrompt.witnessRequest(front: roman.0, utterances: ["Give me a second on that."], id: id))
            }
        case "response.done":
            let response = event["response"] as? [String: Any] ?? [:]
            let isWitness = (response["metadata"] as? [String: Any])?["purpose"] as? String == "witness"
            let text = VoiceReviewPrompt.responseText((response["output"] as? [[String: Any]]) ?? [])
            print(at + "response.done \(isWitness ? "(witness)" : "(spoken)") status \(response["status"] ?? "?"): \"\(text.prefix(80))\"")
            if !isWitness {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                realtime.close()
                return
            }
        default:
            break
        }
        if Date().timeIntervalSince(started) > 40 { break }
    }
    realtime.close()
}

// MARK: - Main

print("model \(realtimeModel), turn detection \(compact(turnDetection)), voice \(sayVoice), prompt \(VoiceReviewPrompt.promptVersion)")
if arguments.contains("--witness") {
    await runWitnessCases()
} else if arguments.contains("--concurrency") {
    await runConcurrency()
} else {
    for scenario in scenarios where onlyFilter.map({ scenario.name.contains($0) }) ?? true {
        do { try await run(scenario) } catch { print("  failed: \(error.localizedDescription)") }
    }
}
