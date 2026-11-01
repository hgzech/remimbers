import FirebaseAuth
import Foundation

/// Keeps one ephemeral Realtime token ready in memory so starting a voice
/// review doesn't wait on the Cloud Function round trip.
///
/// Memory only, and deliberately short-lived: the token expires within
/// minutes, so persisting it would just hand back a dead one. If a cached
/// token turns out stale anyway, RealtimeSession retries once with a fresh
/// one (`take(forceFresh: true)`), so a wrong guess about the lifetime costs
/// a second, not a failure.
@MainActor
final class RealtimeTokenCache {
    static let shared = RealtimeTokenCache()

    /// OpenAI's docs disagree on the default lifetime (one vs ten minutes),
    /// so stay under the shorter one.
    private let maxAge: TimeInterval = 50
    private var cached: (token: String, at: Date)?
    private var inFlight: Task<String, Error>?

    private var hasFreshToken: Bool {
        guard let cached else { return false }
        return Date().timeIntervalSince(cached.at) < maxAge
    }

    /// Fetch a token in the background if there isn't a fresh one already.
    func warm() {
        guard Auth.auth().currentUser != nil, !hasFreshToken, inFlight == nil else { return }
        inFlight = Task {
            defer { inFlight = nil }
            let token = try await RealtimeTokenClient.mintToken()
            cached = (token, Date())
            return token
        }
    }

    /// A token for one session. Tokens are used once, so it is removed.
    func take(forceFresh: Bool = false) async throws -> String {
        if forceFresh {
            cached = nil
        } else if hasFreshToken, let cached {
            self.cached = nil
            return cached.token
        } else if let inFlight, let token = try? await inFlight.value {
            cached = nil
            return token
        }
        return try await RealtimeTokenClient.mintToken()
    }
}
