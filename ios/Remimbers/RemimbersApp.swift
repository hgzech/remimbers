import SwiftUI
import FirebaseCore

@main
struct RemimbersApp: App {
    init() {
        FirebaseApp.configure()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
