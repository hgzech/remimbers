import SwiftUI

/// Mirrors `src/auth/AuthGate.tsx`.
struct AuthGateView<Content: View>: View {
    @EnvironmentObject private var auth: AuthStore
    @ViewBuilder var content: () -> Content

    var body: some View {
        switch auth.access {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .signedOut:
            splash(tagline: "Catch the thought. Rehearse it later, out loud.") {
                Button(auth.signingIn ? "Waiting for Google…" : "Sign in with Google") {
                    Task { await auth.signIn() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(auth.signingIn)
            }

        case .notAllowed(let detail):
            splash(tagline: "\(auth.user?.email ?? "You") aren't on the invite list yet.", detail: detail) {
                Button("Sign out") { auth.signOutNow() }
            }

        case .blocked(let detail):
            splash(tagline: "Something went wrong signing in.", detail: detail) {
                HStack {
                    Button(auth.signingIn ? "Waiting for Google…" : "Try again") {
                        Task { await auth.signIn() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(auth.signingIn)

                    Button("Sign out") { auth.signOutNow() }
                }
            }

        case .ok:
            content()
        }
    }

    @ViewBuilder
    private func splash<Actions: View>(
        tagline: String,
        detail: String? = nil,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Text("remimbers").font(.largeTitle.bold())
            Text(tagline).multilineTextAlignment(.center).foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .padding()
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            actions()
            Spacer()
        }
        .padding(32)
    }
}
