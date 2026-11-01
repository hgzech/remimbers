import AVFoundation
import FirebaseAuth
import Foundation

/// Mirrors the state machine in `src/routes/Capture.tsx`.
@MainActor
final class CaptureViewModel: NSObject, ObservableObject {
    enum QueueStatus { case uploading, error(String) }

    @Published var recording = false
    @Published var starting = false
    @Published var micError: String?
    @Published var flash = false
    @Published var queue: [URL: QueueStatus] = [:]
    /// 0...1, from AVAudioRecorder's metering - lets the UI show that real
    /// signal is actually arriving, the way Voice Memos does.
    @Published var audioLevel: Double = 0

    private var recorder: AVAudioRecorder?
    private var pressStart = Date()
    private var tapArmed = false
    /// Length of the last recording when we stopped it, or -1 if unknown.
    private var lastRecordedDuration: TimeInterval = -1
    /// Anything shorter than this cannot hold a thought; it is a stray tap.
    private let minimumDuration: TimeInterval = 0.4
    private let holdThreshold: TimeInterval = 0.5
    /// Set when the press is released before the recorder has finished
    /// starting (a real fast tap easily beats the async mic-permission/
    /// session-setup round trip) - stop the instant it's ready instead of
    /// racing `recording`, which is only set true once setup completes.
    private var stopRequestedWhileStarting = false
    private var meterTask: Task<Void, Never>?

    var hasFailed: Bool { queue.values.contains { if case .error = $0 { return true }; return false } }
    var firstFailureMessage: String? {
        for case .error(let message) in queue.values { return message }
        return nil
    }
    var transcribing: Bool { queue.values.contains { if case .uploading = $0 { return true }; return false } }

    var status: (text: String, isError: Bool)? {
        if let micError { return (micError, true) }
        if recording { return ("Recording…", false) }
        if starting { return ("Starting mic…", false) }
        if transcribing { return ("Transcribing…", false) }
        if flash { return ("Captured", false) }
        return nil
    }

    /// Crash insurance: anything still on disk from a previous session -
    /// a dropped signal, a killed app mid-upload - retries the moment the
    /// app is open again.
    func resumePending() {
        for url in PendingCaptureStore.pending() {
            queue[url] = .uploading
            Task { await process(url) }
        }
    }

    /// `time` is the touch event's own timestamp, not "now": starting a
    /// Bluetooth mic blocks the main thread for ~0.5s, so the release is
    /// handled late, and measuring hold length at handling time made a quick
    /// tap look like a long hold (which stops the recording immediately).
    func onPressDown(at time: Date = Date()) {
        guard !recording, !starting else { return }
        // Set synchronously, before the async setup below even begins -
        // onPressUp must see this immediately, not after mic-permission and
        // audio-session setup have had a chance to run.
        starting = true
        pressStart = time
        lastRecordedDuration = -1
        tapArmed = false
        stopRequestedWhileStarting = false
        Task { await startRecording() }
    }

    func onPressUp(at time: Date = Date()) {
        guard recording || starting else {
            return
        }
        let heldFor = time.timeIntervalSince(pressStart)
        if !tapArmed {
            if heldFor < holdThreshold {
                tapArmed = true
                return
            }
            requestStop()
            return
        }
        tapArmed = false
        requestStop()
    }

    private func requestStop() {
        if starting {
            stopRequestedWhileStarting = true
        } else {
            stopRecording()
        }
    }

    func retryFailed() {
        for (url, status) in queue {
            if case .error = status { Task { await process(url) } }
        }
    }

    /// Give up on every failed recording - for one that can never succeed
    /// (e.g. the mic was off, so the audio is genuinely silent). Retrying
    /// that forever just reproduces the same error.
    func discardFailed() {
        for (url, status) in queue {
            if case .error = status {
                PendingCaptureStore.dequeue(url)
                queue.removeValue(forKey: url)
            }
        }
    }

    func save(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let uid = Auth.auth().currentUser?.uid else { return }
        Notes.add(uid: uid, rawText: trimmed, source: "text")
        flashCaptured()
    }

    private func startRecording() async {
        // `starting` was already set synchronously by onPressDown.
        micError = nil
        defer { starting = false }

        let granted = await requestMicPermission()
        guard granted else {
            micError = "Microphone access denied"
            return
        }

        let url = PendingCaptureStore.directory.appendingPathComponent("\(UUID().uuidString)-recording.m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]

        // Activating a Bluetooth mic blocks for ~0.5s; do it off the main
        // thread so the UI and touch handling stay live meanwhile.
        let begun: BegunRecording
        do {
            begun = try await Task.detached(priority: .userInitiated) {
                try Self.beginRecordingOffMain(url: url, settings: settings)
            }.value
        } catch {
            micError = "Could not start recording"
            return
        }

        guard begun.started else {
            micError = "Could not start recording"
            return
        }
        begun.recorder.delegate = self
        self.recorder = begun.recorder
        recording = true
        startMetering()

        // The press already ended while we were still setting up - stop now
        // rather than leaving a recording nobody asked to continue.
        if stopRequestedWhileStarting {
            stopRequestedWhileStarting = false
            stopRecording()
        }
    }

    private final class BegunRecording: @unchecked Sendable {
        let recorder: AVAudioRecorder
        let started: Bool
        init(recorder: AVAudioRecorder, started: Bool) {
            self.recorder = recorder
            self.started = started
        }
    }

    nonisolated private static func beginRecordingOffMain(url: URL, settings: [String: Any]) throws -> BegunRecording {
        let session = AVAudioSession.sharedInstance()
        // .allowBluetooth is required for a Bluetooth headset's mic (HFP)
        // to be used as input at all - without it iOS silently falls back
        // to the built-in mic regardless of what's connected.
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        let started = recorder.record()
        return BegunRecording(recorder: recorder, started: started)
    }

    private func stopRecording() {
        lastRecordedDuration = recorder?.currentTime ?? -1
        recorder?.stop()
        recording = false
        stopMetering()
        // Release the mic the instant we're done with it - matches the web
        // app's reasoning: iOS treats a held audio session as an active call.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                self.recorder?.updateMeters()
                let db = Double(self.recorder?.averagePower(forChannel: 0) ?? -160)
                // -50 dB (near silence) to 0 dB (full scale) mapped to 0...1.
                self.audioLevel = max(0, min(1, (db + 50) / 50))
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
    }

    private func stopMetering() {
        meterTask?.cancel()
        meterTask = nil
        audioLevel = 0
    }

    private func requestMicPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private func flashCaptured() {
        flash = true
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            flash = false
        }
    }

    private func process(_ url: URL) async {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        queue[url] = .uploading
        do {
            let languages: [String] = []
            let transcript = try await TranscribeClient.transcribe(fileURL: url, languages: languages)
            Notes.add(uid: uid, rawText: transcript, source: "voice")
            PendingCaptureStore.dequeue(url)
            queue.removeValue(forKey: url)
            flashCaptured()
        } catch {
            queue[url] = .error(error.localizedDescription)
        }
    }
}

extension CaptureViewModel: AVAudioRecorderDelegate {
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let url = recorder.url
        Task { @MainActor in
            // If the recorder ended on its own (interruption, route change)
            // the UI must not keep claiming it is still recording.
            if self.recording {
                self.recording = false
                self.stopMetering()
            }
            guard flag else {
                PendingCaptureStore.dequeue(url)
                return
            }
            if self.lastRecordedDuration >= 0, self.lastRecordedDuration < self.minimumDuration {
                PendingCaptureStore.dequeue(url)
                self.micError = "Too short - tap, speak, then tap again"
                return
            }
            await self.process(url)
        }
    }
}
