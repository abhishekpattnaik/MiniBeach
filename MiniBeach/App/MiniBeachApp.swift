import SwiftUI

@main
struct MiniBeachApp: App {
    @State private var store = MacStore()
    /// The app always uses the real engine. The deterministic fake engine
    /// exists only in the test target.
    @State private var session = RemoteSession(makeEngine: { RootshellEngine() })

    var body: some Scene {
        WindowGroup {
            HomeView(store: store, session: session)
        }
    }
}
