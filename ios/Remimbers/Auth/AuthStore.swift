import FirebaseAuth
import FirebaseFirestore
import GoogleSignIn
import UIKit

enum Access: Equatable {
    case loading
    case signedOut
    case notAllowed(detail: String)
    case blocked(detail: String)
    case ok
}

/// Mirrors `src/auth/AuthProvider.tsx`: sign in with Google, then check
/// `allowlist/{email}` directly - the Firestore rules are the real guard,
/// this only decides what to show and whether to offer the Admin screen.
@MainActor
final class AuthStore: ObservableObject {
    @Published private(set) var user: User?
    @Published private(set) var access: Access = .loading
    @Published private(set) var isOwner = false
    @Published var signingIn = false

    private var handle: AuthStateDidChangeListenerHandle?

    init() {
        handle = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            Task { await self?.handleAuthChange(user) }
        }
    }

    private func handleAuthChange(_ user: User?) async {
        self.user = user
        isOwner = false

        guard let user, let email = user.email?.lowercased(), !email.isEmpty else {
            access = .signedOut
            return
        }

        do {
            let snap = try await firestore().collection("allowlist").document(email).getDocument()
            if snap.exists {
                isOwner = (snap.data()?["role"] as? String) == "owner"
                access = .ok
            } else {
                access = .notAllowed(detail: "No document \"allowlist/\(email)\" in the \"\(firestoreDatabaseID)\" database.")
            }
        } catch {
            let code = (error as NSError).code
            access = .blocked(detail: code == FirestoreErrorCode.permissionDenied.rawValue
                ? "Firestore denied the read of \"allowlist/\(email)\". The security rules probably were not deployed to this database."
                : "Could not read the allowlist: \(error.localizedDescription)")
        }
    }

    func signIn() async {
        guard !signingIn else { return }
        signingIn = true
        defer { signingIn = false }

        guard let rootVC = Self.topViewController() else {
            access = .blocked(detail: "Could not find a view controller to present sign-in from.")
            return
        }

        do {
            let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: rootVC)
            guard let idToken = result.user.idToken?.tokenString else {
                access = .blocked(detail: "Google sign-in returned no ID token.")
                return
            }
            let credential = GoogleAuthProvider.credential(
                withIDToken: idToken,
                accessToken: result.user.accessToken.tokenString
            )
            try await Auth.auth().signIn(with: credential)
        } catch let error as NSError where error.domain == "com.google.GIDSignIn" && error.code == -5 {
            // User cancelled the sign-in sheet - not an error worth showing.
        } catch {
            access = .blocked(detail: "Sign-in failed: \(error.localizedDescription)")
        }
    }

    func signOutNow() {
        try? Auth.auth().signOut()
        GIDSignIn.sharedInstance.signOut()
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        guard let root = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController else {
            return nil
        }

        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
}
