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

    private var recorder: AVAudioRecorder?
    private var pressStart = Date()
    private var tapArmed = false
    private let holdThreshold: TimeInterval = 0.5

    var hasFailed: Bool { queue.values.contains { if case .error = $0 { return true }; return false } }
    var transcribing: Bool { queue.values.contains { if case .uploading = $0 { return true }; return false } }

    var status: (text: String, isError: Bool)? {
        if let micError { return (micError, true) }
        if recording { return ("Recording…", false) }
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

    func onPressDown() {
        guard !recording, !starting else { return }
        pressStart = Date()
        tapArmed = false
        Task { await startRecording() }
    }

    func onPressUp() {
        guard recording else { return }
        if !tapArmed {
            let heldFor = Date().timeIntervalSince(pressStart)
            if heldFor < holdThreshold {
                tapArmed = true
                return
            }
            stopRecording()
            return
        }
        tapArmed = false
        stopRecording()
    }

    func retryFailed() {
        for (url, status) in queue {
            if case .error = status { Task { await process(url) } }
        }
    }

    func save(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let uid = Auth.auth().currentUser?.uid else { return }
        Notes.add(uid: uid, rawText: trimmed, source: "text")
        flashCaptured()
    }

    private func startRecording() async {
        starting = true
        micError = nil
        defer { starting = false }

        let granted = await requestMicPermission()
        guard granted else {
            micError = "Microphone access denied"
            return
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            micError = "Microphone unavailable"
            return
        }

        let url = PendingCaptureStore.directory.appendingPathComponent("\(UUID().uuidString)-recording.m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]

        do {
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.delegate = self
            recorder.record()
            self.recorder = recorder
            recording = true
        } catch {
            micError = "Could not start recording"
        }
    }

    private func stopRecording() {
        recorder?.stop()
        recording = false
        // Release the mic the instant we're done with it - matches the web
        // app's reasoning: iOS treats a held audio session as an active call.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
            guard flag else {
                PendingCaptureStore.dequeue(url)
                return
            }
            await self.process(url)
        }
    }
}
