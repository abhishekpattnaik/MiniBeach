import CoreGraphics
import Foundation
import Observation
import os

/// What the user is told about the connection. Each case maps to different
/// UI, so they are never folded together.
enum SessionState: Equatable, Sendable {
    case idle
    case connecting
    case authenticating
    /// Waiting for the user to type credentials. `previousAttemptFailed` is
    /// true when the Mac has just rejected a name or password.
    case needsCredentials(kind: CredentialKind, previousAttemptFailed: Bool)
    /// Signed in, no pixels yet.
    case waitingForFirstFrame
    /// Pixels are arriving from the current connection.
    case live
    /// A live connection dropped (or the app came back to the foreground)
    /// and a new attempt is under way. The last frame may still be on
    /// screen but it is not live and input is not sent.
    case reconnecting(attempt: Int)
    case disconnected(DisconnectReason)
}

enum DisconnectReason: Equatable, Sendable {
    case userRequested
    case unreachable(detail: String)
    case localNetworkDenied
    case connectionLost(detail: String)
    /// The sign-in did not prove the Mac's identity. Nothing was opened.
    case serverNotAuthenticated
    /// The Mac would not encrypt the session. Nothing was opened.
    case streamNotEncrypted
    case incompatible(detail: String)
}

/// Lets the engine's decode thread wake the renderer without flooding
/// the main queue: however many rectangles arrive, at most one wake-up is
/// pending at a time.
final class FrameSignal: Sendable {
    private struct State {
        var pending = false
        var handler: (@Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `handler` runs on the main queue.
    func setHandler(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.handler = handler; $0.pending = false }
    }

    func raise() {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.pending, let handler = state.handler else { return nil }
            state.pending = true
            return handler
        }
        if let handler { DispatchQueue.main.async(execute: handler) }
    }

    /// Called by the renderer when it starts consuming changes, so the next
    /// change schedules a new wake-up.
    func acknowledge() {
        state.withLock { $0.pending = false }
    }
}

/// Owns the connection: which attempt is current, what state the user sees,
/// when to retry, and the ordered path that input takes to the network.
///
/// It publishes connection *status* only. Pictures go from the engine
/// straight into the `FrameMailbox` and are never routed through this object
/// or through SwiftUI state.
@MainActor
@Observable
final class RemoteSession {
    private(set) var state: SessionState = .idle
    private(set) var protection: StreamProtection = .undetermined
    /// Desktop size in framebuffer pixels; zero until the Mac reports it.
    private(set) var framebufferSize: CGSize = .zero
    /// Where the current attempt's pictures arrive. Replaced on every attempt.
    private(set) var frames: FrameMailbox?
    /// The Mac's pointer image, when the server supplies one.
    private(set) var cursor: RemoteCursorImage?

    @ObservationIgnored let input = InputController()
    @ObservationIgnored let frameSignal = FrameSignal()

    /// Identifies the current attempt. Every callback carries the generation
    /// it was created under and is dropped if a newer attempt has started.
    /// This is what stops a late callback from an old connection changing
    /// the state of a new one.
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private var engine: RemoteDesktopEngine?
    @ObservationIgnored private var target: EngineTarget?
    /// Held in memory for the life of the session so reconnecting does not
    /// ask again, with these exceptions: `enterBackground()` before a live
    /// desktop, a sign-in the Mac refused, and an attempt that ended because
    /// the Mac could not be verified or the stream was not encrypted. Never
    /// written to disk here; see `CredentialStore`.
    @ObservationIgnored private var credentials: MacCredentials?
    @ObservationIgnored private var pendingCredentialReply: (@Sendable (MacCredentials?) -> Void)?
    @ObservationIgnored private var lastCredentialKind: CredentialKind = .macAccount
    @ObservationIgnored private var isReconnecting = false
    @ObservationIgnored private var hasBeenLive = false
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var suspendedInBackground = false

    /// The current attempt's outbound input. The engine's sender is its
    /// only consumer, separate from decoding and rendering, so input is
    /// never stuck behind picture work.
    @ObservationIgnored private var inputQueue = InputQueue()
    @ObservationIgnored private let makeEngine: @MainActor () -> RemoteDesktopEngine
    /// Bounded: after the last delay the session gives up and says so.
    ///
    /// Empty switches automatic sign-in off altogether. A desktop that
    /// drops is reported at once, coming back to the foreground does not
    /// reconnect (see `enterBackground()`), and every further attempt
    /// starts from `connect`, `submitCredentials` or `retry`.
    @ObservationIgnored private let retryDelays: [Duration]

    /// True when this session would start a sign-in by itself: after a live
    /// desktop drops, or on coming back to the foreground. False exactly
    /// when it was made with no retry delays. Read-only, and here so that
    /// the app's own session can be checked directly (`MiniBeachApp.makeSession()`).
    var reconnectsAutomatically: Bool { !retryDelays.isEmpty }

    #if DEBUG
    /// Offline UI test mode only (see `OfflineUITestMode`): sees each input
    /// event at the moment it is queued for the engine. Nil in the normal
    /// app, and compiled out of a Release build.
    @ObservationIgnored var debugInputTap: ((RemoteInputEvent) -> Void)?
    #endif

    init(retryDelays: [Duration] = [.milliseconds(300), .seconds(1), .seconds(2), .seconds(4), .seconds(8)],
         makeEngine: @escaping @MainActor () -> RemoteDesktopEngine) {
        self.retryDelays = retryDelays
        self.makeEngine = makeEngine
        input.send = { [weak self] event, touchTime in self?.send(event, touchTime: touchTime) }
    }

    var isLive: Bool { state == .live }

    // MARK: User actions

    /// Connect on the Home screen.
    ///
    /// It acts only when no attempt is under way: before the first one, or
    /// after one has ended. Called at any other time it does nothing, so a
    /// tap that is delivered twice cannot end a sign-in that has just begun
    /// and start a second one on top of it. An attempt under way is ended
    /// with `disconnect()`, which the Cancel and Close buttons call.
    func connect(to target: EngineTarget, credentials: MacCredentials?) {
        switch state {
        case .idle, .disconnected:
            break
        case .connecting, .authenticating, .needsCredentials, .waitingForFirstFrame, .live, .reconnecting:
            return
        }
        self.target = target
        self.credentials = credentials
        reconnectAttempt = 0
        hasBeenLive = false
        suspendedInBackground = false
        startAttempt(isReconnect: false)
    }

    /// Supplies credentials typed by the user. If an engine is waiting for
    /// them they are handed over; if the previous attempt ended (wrong
    /// password) a fresh attempt starts with them.
    func submitCredentials(_ newCredentials: MacCredentials) {
        guard case .needsCredentials = state else { return }
        credentials = newCredentials
        if let reply = pendingCredentialReply {
            pendingCredentialReply = nil
            state = .authenticating
            reply(newCredentials)
        } else {
            startAttempt(isReconnect: false)
        }
    }

    /// Cancel while connecting, or Disconnect while live. Takes effect
    /// immediately: the state changes now and the old attempt can no longer
    /// report anything.
    func disconnect() {
        endCurrentAttempt()
        suspendedInBackground = false
        credentials = nil
        state = .disconnected(.userRequested)
    }

    /// Retry or Reconnect on a card that reports the end of an attempt.
    ///
    /// It acts only when the session is disconnected, which is the only
    /// state those buttons are shown in. Called at any other time it does
    /// nothing, so a button action that is delivered twice cannot end a
    /// sign-in that is under way and start another on top of it.
    func retry() {
        guard target != nil, case .disconnected = state else { return }
        reconnectAttempt = 0
        startAttempt(isReconnect: false)
    }

    /// The app is leaving the foreground. Held buttons and modifiers are
    /// released and the connection is closed cleanly; iOS would suspend the
    /// app and kill the socket shortly anyway, leaving a frozen frame.
    ///
    /// Credentials are kept for the return only if they have already
    /// produced a live desktop. An attempt cut off before that may have
    /// been part-way through signing in, and a sign-in the user started
    /// once is not sent a second time without them: on return the app asks.
    ///
    /// With no retry delays the session does not reconnect on return
    /// either, because that would be a sign-in nobody asked for. It ends
    /// here and says so, and the user reconnects with a tap.
    func enterBackground() {
        switch state {
        case .live, .waitingForFirstFrame, .reconnecting, .connecting, .authenticating:
            if !hasBeenLive { credentials = nil }
            endCurrentAttempt()
            guard !retryDelays.isEmpty else {
                state = .disconnected(.connectionLost(detail: "MiniBeach closed the connection when it left the foreground."))
                return
            }
            suspendedInBackground = true
            state = .reconnecting(attempt: 0)
        case .idle, .needsCredentials, .disconnected:
            break
        }
    }

    /// Back in the foreground: reconnect visibly. A new connection always
    /// begins with a full, non-incremental update, which rebuilds a valid
    /// desktop from scratch.
    ///
    /// A session that never reached a live desktop has nothing to reconnect
    /// to. It starts again as a first attempt: it asks for credentials, and
    /// a failure is reported instead of being retried.
    func enterForeground() {
        guard suspendedInBackground else { return }
        suspendedInBackground = false
        reconnectAttempt = 0
        startAttempt(isReconnect: hasBeenLive)
    }

    // MARK: Input path

    /// Queues one input event. Input is accepted only while live: nothing
    /// is ever sent at a frame that is not the Mac's current desktop.
    private func send(_ event: RemoteInputEvent, touchTime: UInt64?) {
        guard state == .live, let engine else { return }
        enqueue(event)
        if let touchTime { Diagnostics.shared.record(.touchToEnqueue, from: touchTime) }
        engine.inputAvailable()
    }

    /// The one way onto the current attempt's queue.
    private func enqueue(_ event: RemoteInputEvent) {
        #if DEBUG
        debugInputTap?(event)
        #endif
        inputQueue.enqueue(event)
    }

    // MARK: Attempts

    private func startAttempt(isReconnect: Bool) {
        guard let target else { return }
        endCurrentAttempt()
        isReconnecting = isReconnect
        protection = .undetermined
        state = isReconnect ? .reconnecting(attempt: reconnectAttempt) : .connecting

        let attempt = generation
        let relay = EngineRelay(generation: attempt, session: self)
        let signal = frameSignal
        let mailbox = FrameMailbox(
            onChange: { signal.raise() },
            onResize: { width, height in relay.hop { $0.framebufferSize = CGSize(width: width, height: height) } },
            onFirstFrame: { relay.hop { $0.firstFrameArrived() } })
        frames = mailbox

        let newEngine = makeEngine()
        engine = newEngine
        input.modifierKeysyms = newEngine.modifierKeysyms
        newEngine.start(target: target, events: relay, frames: mailbox, input: inputQueue)
    }

    /// Invalidates the current attempt: bumps the generation so its
    /// callbacks are ignored, queues the release of anything held on the
    /// Mac, and stops the engine, which writes those releases before it
    /// closes. The next attempt gets a fresh queue, so nothing queued for
    /// this connection can reach the next one.
    private func endCurrentAttempt() {
        reconnectTask?.cancel()
        reconnectTask = nil
        pendingCredentialReply?(nil)
        pendingCredentialReply = nil

        if state == .live {
            for release in input.releaseAllHeld() { enqueue(release) }
        }
        input.resetForNewConnection()
        engine?.stop()
        engine = nil
        inputQueue = InputQueue()
        cursor = nil
        generation += 1
    }

    /// The desktop opens and input is enabled here and nowhere else. The
    /// engine already refuses to publish a picture unless the Mac was
    /// authenticated and the session is encrypted; this is a second,
    /// independent check of the same condition, so a mistake in an engine
    /// cannot by itself put an unprotected desktop on screen.
    private func firstFrameArrived() {
        let encrypted: Bool
        if case .encryptedByProtocol = protection { encrypted = true } else { encrypted = false }
        guard encrypted || target?.allowsUnencryptedStream == true else {
            credentials = nil       // no Retry on this card; see `handleEnd`
            endCurrentAttempt()
            frames = nil
            state = .disconnected(.streamNotEncrypted)
            return
        }
        isReconnecting = false
        hasBeenLive = true
        reconnectAttempt = 0
        state = .live
    }

    private func scheduleReconnect(after reason: EngineEndReason) {
        guard reconnectAttempt < retryDelays.count else {
            endCurrentAttempt()
            state = .disconnected(Self.disconnectReason(for: reason))
            return
        }
        let delay = retryDelays[reconnectAttempt]
        reconnectAttempt += 1
        endCurrentAttempt()
        isReconnecting = true
        state = .reconnecting(attempt: reconnectAttempt)
        let scheduledGeneration = generation
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.generation == scheduledGeneration else { return }
            self.startAttempt(isReconnect: true)
        }
    }

    private static func disconnectReason(for reason: EngineEndReason) -> DisconnectReason {
        switch reason {
        case .stopped: .userRequested
        case .authenticationFailed: .incompatible(detail: "Sign-in failed")
        case .localNetworkDenied: .localNetworkDenied
        case .streamNotEncrypted: .streamNotEncrypted
        case .serverNotAuthenticated: .serverNotAuthenticated
        case .unreachable(let detail): .unreachable(detail: detail)
        case .connectionLost(let detail): .connectionLost(detail: detail)
        case .incompatible(let detail): .incompatible(detail: detail)
        }
    }

    // MARK: Engine callbacks (already checked against the generation)

    fileprivate func handlePhase(_ phase: EnginePhase) {
        // While reconnecting the user keeps seeing "Reconnecting" until
        // pixels arrive; the intermediate steps are not separate news.
        guard !isReconnecting else { return }
        switch phase {
        case .connecting: state = .connecting
        case .authenticating: state = .authenticating
        case .waitingForFirstFrame: state = .waitingForFirstFrame
        }
    }

    fileprivate func handleCredentialRequest(_ kind: CredentialKind,
                                             reply: @escaping @Sendable (MacCredentials?) -> Void) {
        lastCredentialKind = kind
        if let credentials {
            reply(credentials)
        } else {
            pendingCredentialReply = reply
            state = .needsCredentials(kind: kind, previousAttemptFailed: false)
        }
    }

    fileprivate func handleEnd(_ reason: EngineEndReason) {
        switch reason {
        case .stopped:
            break
        case .authenticationFailed:
            // Straight back to credential entry, with the rejected ones
            // forgotten so they are never retried automatically.
            credentials = nil
            endCurrentAttempt()
            state = .needsCredentials(kind: lastCredentialKind, previousAttemptFailed: true)
        case .connectionLost, .unreachable:
            if hasBeenLive || isReconnecting {
                scheduleReconnect(after: reason)
            } else {
                endCurrentAttempt()
                state = .disconnected(Self.disconnectReason(for: reason))
            }
        case .streamNotEncrypted, .serverNotAuthenticated:
            // These two cards offer no Retry, so the credentials have no
            // further use and are not kept while the card is on screen.
            credentials = nil
            endCurrentAttempt()
            state = .disconnected(Self.disconnectReason(for: reason))
        case .localNetworkDenied, .incompatible:
            endCurrentAttempt()
            state = .disconnected(Self.disconnectReason(for: reason))
        }
    }

    fileprivate func handleCursor(_ newCursor: RemoteCursorImage?) {
        cursor = newCursor
    }

    fileprivate func handlePointerMoved(x: Int, y: Int) {
        // Ignore echoes of the app's own movement while a finger is driving.
        guard !input.isDragging else { return }
        input.pointerMovedRemotely(to: CGPoint(x: x, y: y))
    }

    fileprivate func handleProtection(_ newProtection: StreamProtection) {
        protection = newProtection
    }
}

/// Carries engine callbacks from any thread to the main actor, in order, and
/// drops them if they belong to an attempt that is no longer current.
private final class EngineRelay: EngineEventSink, @unchecked Sendable {
    private let generation: Int
    private weak var session: RemoteSession?     // only read on the main queue

    init(generation: Int, session: RemoteSession) {
        self.generation = generation
        self.session = session
    }

    /// `DispatchQueue.main.async` (not `Task`) because it guarantees the
    /// callbacks run in the order they were issued.
    func hop(_ body: @escaping @MainActor @Sendable (RemoteSession) -> Void) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                guard let session, session.generation == generation else { return }
                body(session)
            }
        }
    }

    func engineDidChangePhase(_ phase: EnginePhase) {
        hop { $0.handlePhase(phase) }
    }

    func engineDidDetermineProtection(_ protection: StreamProtection) {
        hop { $0.handleProtection(protection) }
    }

    func engineNeedsCredentials(_ kind: CredentialKind, reply: @escaping @Sendable (MacCredentials?) -> Void) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                guard let session, session.generation == generation else {
                    reply(nil)      // an abandoned attempt must not wait forever
                    return
                }
                session.handleCredentialRequest(kind, reply: reply)
            }
        }
    }

    func engineDidUpdateCursor(_ cursor: RemoteCursorImage?) {
        hop { $0.handleCursor(cursor) }
    }

    func engineDidMovePointer(x: Int, y: Int) {
        hop { $0.handlePointerMoved(x: x, y: y) }
    }

    func engineDidEnd(_ reason: EngineEndReason) {
        hop { $0.handleEnd(reason) }
    }
}
