import AVFoundation
import Foundation
import WebRTC

/// Mirrors `createRealtimeSession` in `src/lib/realtime.ts`: mic track out,
/// one `oai-events` data channel for JSON both ways, one SDP exchange to
/// establish the call against OpenAI's Realtime API.
///
/// `waitForAudioIdle` is simplified for the core-loop pass - a fixed delay
/// rather than tapping the remote track's actual audio level, which the web
/// version does to avoid cutting the model's closing line off mid-word.
final class RealtimeSession: NSObject {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()

    /// Configure the audio session explicitly before WebRTC touches it.
    /// Left to WebRTC's own automatic negotiation, a CoreAudio HAL call can
    /// race with AVAudioSession activation on the Simulator and deadlock
    /// ("SetProperty: RPC timeout. Apparently deadlocked.").
    private static func configureAudioSession() {
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        try? rtcSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
        try? rtcSession.setActive(true)
    }

    private let peerConnection: RTCPeerConnection
    private let dataChannel: RTCDataChannel
    private let micTrack: RTCAudioTrack
    private var onEvent: (([String: Any]) -> Void)?
    private var openContinuation: CheckedContinuation<Void, Error>?

    private init(peerConnection: RTCPeerConnection, dataChannel: RTCDataChannel, micTrack: RTCAudioTrack) {
        self.peerConnection = peerConnection
        self.dataChannel = dataChannel
        self.micTrack = micTrack
        super.init()
    }

    /// `tokenProvider(forceFresh)` supplies the ephemeral token. It starts
    /// running immediately, in parallel with building the peer connection
    /// and the offer, and is only awaited when the offer is ready to send.
    static func create(
        tokenProvider: @escaping (_ forceFresh: Bool) async throws -> String,
        onEvent: @escaping ([String: Any]) -> Void
    ) async throws -> RealtimeSession {
        let firstToken = Task { try await tokenProvider(false) }
        configureAudioSession()

        let config = RTCConfiguration()
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: nil) else {
            throw NSError(domain: "RealtimeSession", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create peer connection"])
        }

        let audioSource = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let micTrack = factory.audioTrack(with: audioSource, trackId: "mic0")
        pc.add(micTrack, streamIds: ["stream0"])

        let dcConfig = RTCDataChannelConfiguration()
        guard let dc = pc.dataChannel(forLabel: "oai-events", configuration: dcConfig) else {
            throw NSError(domain: "RealtimeSession", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create data channel"])
        }

        let session = RealtimeSession(peerConnection: pc, dataChannel: dc, micTrack: micTrack)
        session.onEvent = onEvent
        pc.delegate = session
        dc.delegate = session

        do {
            try await session.negotiate(firstToken: firstToken, tokenProvider: tokenProvider)
        } catch {
            session.close()
            throw error
        }
        try await session.waitForDataChannelOpen()
        session.startPreferringSpeaker()
        return session
    }

    private func postOffer(_ sdp: String, token: String) async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/realtime/calls")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(sdp.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func negotiate(
        firstToken: Task<String, Error>,
        tokenProvider: @escaping (_ forceFresh: Bool) async throws -> String
    ) async throws {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            peerConnection.offer(for: constraints) { sdp, error in
                if let sdp { continuation.resume(returning: sdp) }
                else { continuation.resume(throwing: error ?? NSError(domain: "RealtimeSession", code: 3)) }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peerConnection.setLocalDescription(offer) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }

        var (data, status) = try await postOffer(offer.sdp, token: try await firstToken.value)
        if status == 401 {
            // A pre-fetched token can be stale by the time it is used.
            (data, status) = try await postOffer(offer.sdp, token: try await tokenProvider(true))
        }
        guard (200...299).contains(status) else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "RealtimeSession", code: status, userInfo: [NSLocalizedDescriptionKey: "realtime call failed \(status): \(detail.prefix(300))"])
        }
        let answerSDP = String(data: data, encoding: .utf8) ?? ""
        let answer = RTCSessionDescription(type: .answer, sdp: answerSDP)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peerConnection.setRemoteDescription(answer) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    private func waitForDataChannelOpen() async throws {
        if dataChannel.readyState == .open { return }
        try await withCheckedThrowingContinuation { continuation in
            self.openContinuation = continuation
        }
    }

    private var routeObserver: NSObjectProtocol?

    /// A voice-chat session defaults to the earpiece, and WebRTC re-applies
    /// that when audio starts, so `.defaultToSpeaker` alone doesn't hold.
    /// Move to the loudspeaker whenever the output is the earpiece; leave
    /// AirPods and wired headphones alone.
    private func startPreferringSpeaker() {
        useSpeakerIfOnEarpiece()
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.useSpeakerIfOnEarpiece()
        }
    }

    private func useSpeakerIfOnEarpiece() {
        let rtcSession = RTCAudioSession.sharedInstance()
        guard rtcSession.currentRoute.outputs.contains(where: { $0.portType == .builtInReceiver }) else { return }
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        try? rtcSession.overrideOutputAudioPort(.speaker)
    }

    func send(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        dataChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func setMuted(_ muted: Bool) {
        micTrack.isEnabled = !muted
    }

    /// Simplified: a fixed pause rather than tapping the remote track's
    /// level, long enough for a short closing line to finish playing.
    func waitForAudioIdle() async {
        try? await Task.sleep(nanoseconds: 3_000_000_000)
    }

    func close() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        micTrack.isEnabled = false
        dataChannel.close()
        peerConnection.close()
    }
}

extension RealtimeSession: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .open {
            openContinuation?.resume()
            openContinuation = nil
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary,
              let json = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any]
        else { return }
        onEvent?(json)
    }
}

extension RealtimeSession: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
