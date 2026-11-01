import FirebaseAuth
import Foundation

enum TranscribeError: Error, LocalizedError {
    case notSignedIn
    case server(status: Int, body: String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "not signed in"
        case .server(let status, let body): return "transcribe \(status): \(body.prefix(300))"
        }
    }
}

/// Mirrors `transcribeAudio` in `src/lib/functions.ts`: POST the raw
/// recording with the user's ID token, no Functions SDK involved.
enum TranscribeClient {
    static func transcribe(fileURL: URL, languages: [String]) async throws -> String {
        guard let user = Auth.auth().currentUser else { throw TranscribeError.notSignedIn }

        var components = URLComponents(string: "\(functionsBaseURL)/transcribe")!
        if !languages.isEmpty {
            components.queryItems = [URLQueryItem(name: "languages", value: languages.joined(separator: ","))]
        }

        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        let token = try await user.getIDToken()
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try Data(contentsOf: fileURL)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw TranscribeError.server(status: status, body: String(data: data, encoding: .utf8) ?? "")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["text"] as? String) ?? ""
    }
}
