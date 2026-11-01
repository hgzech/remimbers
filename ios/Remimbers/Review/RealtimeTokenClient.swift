import FirebaseAuth
import Foundation

/// Mirrors `mintToken` in `src/lib/realtime.ts`: ask the existing
/// `/realtimeToken` Cloud Function for a short-lived client secret, the
/// same way `TranscribeClient` calls `/transcribe`.
enum RealtimeTokenClient {
    static func mintToken() async throws -> String {
        guard let user = Auth.auth().currentUser else { throw TranscribeError.notSignedIn }

        var request = URLRequest(url: URL(string: "\(functionsBaseURL)/realtimeToken")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = try await user.getIDToken()
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw TranscribeError.server(status: status, body: String(data: data, encoding: .utf8) ?? "")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let realtimeToken = json?["token"] as? String else {
            throw TranscribeError.server(status: status, body: "no token in response")
        }
        return realtimeToken
    }
}
