import FirebaseFirestore

/// The project has two Firestore databases: an accidental `(default)` in
/// nam5, and this one, in europe-west3, which everything actually uses.
/// Mirrors `DATABASE_ID` in the web app's `src/lib/firebase.ts`.
let firestoreDatabaseID = "remimbers"

func firestore() -> Firestore {
    Firestore.firestore(database: firestoreDatabaseID)
}

/// Base URL for the Cloud Functions the app calls directly over HTTPS,
/// the same way the web app's `src/lib/functions.ts` does - no Functions
/// SDK, just a bearer token from the signed-in user.
let functionsBaseURL = "https://europe-west1-remimbers.cloudfunctions.net"
