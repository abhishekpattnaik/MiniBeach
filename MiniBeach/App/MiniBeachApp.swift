import SwiftUI

@main
struct MiniBeachApp: App {
    @State private var store = MacStore()
    /// The app always uses the real engine. The deterministic fake engine
    /// exists only in the test target.
    @State private var session = RemoteSession(makeEngine: { RootshellEngine() })

    init() {
        // The Simulator runs on a Mac, and in practice on the very Mac being
        // controlled. Input sent to that Mac comes straight back into the
        // Simulator: a typed key is delivered to the frontmost app, which is
        // the Simulator, which types it again, without end. Simulator runs
        // therefore start in view-only mode. This is a development guard
        // only; on an iPhone the app starts in trackpad mode.
        #if targetEnvironment(simulator)
        session.input.setMode(.viewOnly)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            HomeView(store: store, session: session)
        }
    }
}
