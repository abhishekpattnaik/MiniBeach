import SwiftUI

@main
struct MiniBeachApp: App {
    @State private var store = MiniBeachApp.launchStore()
    /// The app always uses the real engine. The deterministic fake engine
    /// exists only in the test target.
    ///
    /// No retry delays: automatic reconnection is switched off. Each
    /// reconnection is a new sign-in to the Mac with the credentials held in
    /// memory, and until the acceptance test has passed every sign-in is one
    /// the user starts. A dropped desktop is reported, and Reconnect starts
    /// the next attempt. See `RemoteSession.retryDelays`.
    @State private var session = MiniBeachApp.launchSession()

    /// The session the app runs with: the real engine and no retry delays.
    /// It is a function of its own so the unit tests can run the very
    /// session the app builds against a listener of their own, and fail if
    /// the retry delays here are ever made non-empty
    /// (`RemoteSession.reconnectsAutomatically`).
    @MainActor static func makeSession() -> RemoteSession {
        session(makeEngine: { MarionetteEngine() })
    }

    /// The one place the app's session is put together, so "no retry
    /// delays" is written once. Private: outside a Debug build the only way
    /// to it is `makeSession()`, with the real engine.
    @MainActor private static func session(makeEngine: @escaping @MainActor () -> RemoteDesktopEngine) -> RemoteSession {
        RemoteSession(retryDelays: [], makeEngine: makeEngine)
    }

    #if DEBUG
    /// Offline UI test mode only (see `OfflineUITestMode`): the app's
    /// session over the engines the mode supplies, which are the real
    /// engine over a stand-in back end. Everything else about the session,
    /// its absence of retry delays included, is `makeSession()`'s. Compiled
    /// out of a Release build.
    @MainActor static func makeOfflineTestSession(makeEngine: @escaping @MainActor () -> RemoteDesktopEngine) -> RemoteSession {
        session(makeEngine: makeEngine)
    }
    #endif

    /// The saved Mac this launch works with: the owner's.
    ///
    /// A Debug build launched with the offline UI test argument gets the
    /// made-up Mac of `OfflineUITestMode` instead, held in memory, and the
    /// owner's is not read. None of that exists in a Release build.
    @MainActor private static func launchStore() -> MacStore {
        #if DEBUG
        if let offline = OfflineUITest.mode { return offline.store }
        #endif
        return MacStore()
    }

    /// The session this launch works with: `makeSession()`.
    ///
    /// A Debug build launched with the offline UI test argument gets the
    /// session of `OfflineUITestMode` instead: the same engine and the same
    /// absence of retry delays, over a stand-in for the library's back end
    /// that connects to nothing. None of that exists in a Release build.
    @MainActor private static func launchSession() -> RemoteSession {
        #if DEBUG
        if let offline = OfflineUITest.mode { return offline.session }
        #endif
        return makeSession()
    }

    init() {
        // The Simulator runs on a Mac, and in practice on the very Mac being
        // controlled. Input sent to that Mac comes straight back into the
        // Simulator: a typed key is delivered to the frontmost app, which is
        // the Simulator, which types it again, without end. Simulator runs
        // therefore start in view-only mode. This is a development guard
        // only; on an iPhone the app starts in trackpad mode. Offline UI
        // test mode keeps the same start, and its tests switch to trackpad
        // mode with the toolbar button.
        #if targetEnvironment(simulator)
        session.input.setMode(.viewOnly)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            HomeView(store: store, session: session)
            #if DEBUG
                .modifier(OfflineUITestBanner())
            #endif
        }
    }
}
