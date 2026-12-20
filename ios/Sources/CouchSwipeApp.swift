import SwiftUI

@main
struct CouchSwipeApp: App {
    @StateObject private var store = CouchSwipeStore()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RemoteView()
                .monochromeTheme(glass: store.glassOpacity)
                .environmentObject(store)
                .preferredColorScheme(store.themePreference.colorScheme)
                .onOpenURL(perform: store.handleIncomingURL)
                .onChange(of: phase, initial: true) { _, phase in store.handleScenePhase(phase) }
        }
    }
}
