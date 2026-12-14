import SwiftUI

@main
@MainActor
struct CouchSwipeApp: App {
    @StateObject private var store = CouchSwipeStore()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RemoteView()
                .environmentObject(store)
                .preferredColorScheme(store.themePreference.colorScheme)
                .onOpenURL(perform: store.handleIncomingURL)
                .onChange(of: phase, initial: true) { _, phase in store.handleScenePhase(phase) }
        }
    }
}
