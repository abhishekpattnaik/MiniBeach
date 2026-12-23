import AppleScreenSharing
import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import os
import RemoteDesktopCore

/// The real engine: one connection attempt to the Mac's built-in Screen
/// Sharing service, driven through the `AppleScreenSharing` package of
/// Marionette, vendored under `Vendor/Marionette` at the commit recorded in
/// its README.
///
/// Citations below such as `ARDConnection.swift:166` name files under
/// `Vendor/Marionette/Packages` and are there so each choice can be checked
/// against the source it was taken from. The library's types that share a
/// name with one of MiniBeach's (`RemoteSession`, `FrameMailbox`,
/// `PointerButtons`, `DisconnectReason`) are always written with the
/// `RemoteDesktopCore.` prefix; the bare names mean MiniBeach's.
///
/// What this engine guarantees, in the order it matters:
///
/// 1. **Fail closed.** No picture is published, no pointer shape forwarded
///    and no input sent until the library reports both that the Mac proved
///    it holds the account's password (SRP, which is mutual) and that the
///    session is encrypted. The library is told to refuse anything less
///    itself, and its answer is checked again here. If either cannot be
///    confirmed the connection is closed and the attempt ends, with no retry
///    and no other sign-in method. See `run(target:prompts:)`.
/// 2. **One sign-in.** One TCP connection and one sign-in per engine. The
///    library would ask for the password again and reconnect up to twice
///    more after a refusal; both are switched off here.
/// 3. **Order.** Pictures are forwarded by one task in the order the library
///    made them; all input is sent by one task in the order it was queued.
/// 4. **Silence after the end.** Once `stop()` has returned, or the attempt
///    has reported its end, nothing more is delivered to the session.
///
/// Sign-in order: the engine reports `.connecting`, asks the session for
/// credentials, and only then lets the library open the TCP connection. The
/// library asks for credentials itself, but with the connection to the Mac
/// already open and outside all of its time limits
/// (`AppleScreenSharingBackend.swift:159-177`), so a Mac would be left
/// holding a half-open connection for as long as the user takes to type.
/// Asking first means the library's question is answered at once and the
/// Mac sees one short connection per attempt. The cost is that an
/// unreachable Mac is only discovered after the credentials were entered.
final class MarionetteEngine: RemoteDesktopEngine {
    /// Super for Command, Meta for Option, and the left Control and Shift
    /// keysyms. See `MarionetteKeyMapper.modifierKeysyms`.
    let modifierKeysyms: [MacModifier: UInt32] = MarionetteKeyMapper.modifierKeysyms

    private enum Stage {
        case idle
        case awaitingCredentials
        /// Opening the TCP connection.
        case opening
        /// TCP is open; the library's handshake and sign-in are running, or
        /// it is waiting for the first picture.
        case signingIn
        /// Signed in and verified. Pictures and input may flow.
        case established
    }

    private struct Lifecycle {
        var stage = Stage.idle
        /// How far the library says the attempt has got. For error text only.
        var step = MarionetteFailureContext.Step.opening
        /// True once the attempt can deliver nothing more: `stop()` was
        /// called or the end was reported.
        var ended = false
        var stopRequested = false
        var events: EngineEventSink?
        var frames: FrameMailbox?
        var input: InputQueue?
        var transport: MarionetteTransport?
        var prompts: MarionettePrompts?
        var session: (any RemoteDesktopCore.RemoteSession)?
        var connectTask: Task<Void, Never>?
        var eventsTask: Task<Void, Never>?
        var framesTask: Task<Void, Never>?
        var cursorTask: Task<Void, Never>?
        var senderTask: Task<Void, Never>?
        /// Ends the attempt if sign-in has not finished in time. Armed when
        /// TCP opens, cancelled when the library reports it is signed in.
        var signInDeadline: Task<Void, Never>?
        /// Ends the attempt if no picture reaches the session after sign-in.
        var firstPictureWatch: Task<Void, Never>?
        /// The display whose picture is shown and that input is aimed at.
        var display: DisplayID?
        var hasPublished = false
    }

    /// What has to be shut down when an attempt ends.
    private struct Teardown {
        let stage: Stage
        let transport: MarionetteTransport?
        let prompts: MarionettePrompts?
        let session: (any RemoteDesktopCore.RemoteSession)?
        let senderTask: Task<Void, Never>?
        let otherTasks: [Task<Void, Never>]
    }

    /// The library's back end. The app's is `AppleScreenSharingBackend`.
    private let backend: any RemoteDesktopBackend
    private let signInLimit: Duration
    private let firstPictureLimit: Duration
    /// Guards `Lifecycle`, and is held while a callback to the session is
    /// made. `stop()` takes the same lock, which is what makes "no callback
    /// after stop() returns" exact and not merely likely.
    private let lifecycle = OSAllocatedUnfairLock(uncheckedState: Lifecycle())
    /// Wakes the input sender. Holds at most one pending wake-up: the
    /// sender drains the whole queue each time, so more would be noise.
    private let wake: AsyncStream<Void>
    private let wakeContinuation: AsyncStream<Void>.Continuation
    /// When this engine last sent a pointer event (uptime ns). A time only.
    private let lastOwnPointerAt = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// How long the handshake and the sign-in may take once TCP is open.
    /// The library has limits of its own, twenty seconds for each of three
    /// steps (`AppleScreenSharingBackend.swift:17`, `:162`, `:185`, `:196`);
    /// this bounds them together. The whole exchange is a few short
    /// messages and a tenth of a second of arithmetic.
    static let signInLimit = Duration.seconds(30)
    /// After sign-in, how long the first picture may take to reach the
    /// session. The library waits up to twenty seconds for it before it
    /// hands the session over (`AppleScreenSharingBackend.swift:18`,
    /// `:261-273`), and replays it to this engine at once, so this only
    /// catches a session that was handed over without a usable picture.
    static let firstPictureLimit = Duration.seconds(15)
    /// How long `stop()` lets the final input and the library's own close
    /// take before the socket is closed regardless. The library gives queued
    /// messages one second to leave (`ARDSessionCore.swift:82`, `:1191`).
    private static let stopLimit = Duration.seconds(3)
    /// A pointer position the Mac reports this soon after the engine's own
    /// last pointer event is taken as that event coming back. See
    /// `isEchoOfOwnPointer(now:lastOwnPointerAt:)`.
    static let pointerEchoWindow: UInt64 = 1_000_000_000

    /// The engine the app uses.
    convenience init() {
        var backend = AppleScreenSharingBackend()
        // What the person at the Mac would be told a request comes from, in
        // the one exchange that carries a viewer name (`SessionSelect.swift:95-98`).
        // No other setting of the back end is changed: its time limits stay
        // as they are, and nothing marked as for diagnostics or experiments
        // is touched (no login-type list, no viewer versions, no key log, no
        // trace sink).
        backend.viewerName = "MiniBeach"
        self.init(backend: backend)
    }

    /// The same engine over any implementation of the library's back end
    /// protocol (`Session.swift:224-234`). The unit tests pass a stand-in
    /// here to drive everything that happens after a sign-in without a Mac,
    /// and shorten the two time limits so they can be seen to act.
    init(backend: any RemoteDesktopBackend, signInLimit: Duration = MarionetteEngine.signInLimit,
         firstPictureLimit: Duration = MarionetteEngine.firstPictureLimit) {
        self.backend = backend
        self.signInLimit = signInLimit
        self.firstPictureLimit = firstPictureLimit
        (wake, wakeContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: RemoteDesktopEngine

    func start(target: EngineTarget, events: EngineEventSink, frames: FrameMailbox, input: InputQueue) {
        let accepted = lifecycle.withLockUnchecked { state -> Bool in
            guard state.stage == .idle, !state.ended else { return false }
            state.stage = .awaitingCredentials
            state.events = events
            state.frames = frames
            state.input = input
            events.engineDidChangePhase(.connecting)
            return true
        }
        guard accepted else { return }

        guard !target.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...Int(UInt16.max)).contains(target.port) else {
            end(.unreachable(detail: "The Mac's address is not valid."))
            return
        }

        // Made outside the lock because a sink is allowed to answer at
        // once. `start` and `stop` are both called by the session on the
        // main actor, so no `stop()` can land between the check above and
        // this call.
        let answered = OSAllocatedUnfairLock(initialState: false)
        events.engineNeedsCredentials(.macAccount) { [self] credentials in
            let first = answered.withLock { already -> Bool in
                defer { already = true }
                return !already
            }
            guard first else { return }
            guard let credentials else {
                end(.stopped)
                return
            }
            begin(target: target, credentials: credentials)
        }
    }

    func inputAvailable() {
        wakeContinuation.yield()
    }

    /// Asks the Mac for the whole picture again.
    ///
    /// The library sends a complete, non-incremental request in one place a
    /// caller can reach: when a suspended session is resumed
    /// (`ARDEngine.swift:1016-1020`, `:470-479`). `resume()` does nothing on
    /// a session that is not suspended (`ARDSessionCore.swift:1121`), so the
    /// two are called as a pair. That has side effects, which are the
    /// library's and are the same as when its own viewer returns from the
    /// background: everything the library believes is held on the Mac is
    /// released (`ARDSessionCore.swift:1123`), and input sent between the
    /// two calls is discarded (`ARDSessionCore.swift:420`). MiniBeach's
    /// session calls this only on returning to the foreground, when nothing
    /// is held.
    func requestFullRefresh() {
        let session = lifecycle.withLockUnchecked { state in
            state.stage == .established && !state.ended ? state.session : nil
        }
        guard let session else { return }
        Task(priority: .userInitiated) {
            await session.suspend()
            await session.resume()
        }
    }

    func stop() {
        let teardown = lifecycle.withLockUnchecked { state -> Teardown? in
            guard !state.stopRequested else { return nil }
            state.stopRequested = true
            // The end may already have been reported, in which case that
            // path has taken everything down.
            guard !state.ended else { return nil }
            state.ended = true
            return Self.takeTeardown(from: &state)
        }
        guard let teardown else { return }

        // Ends the sender's wait. It is not cancelled: it sends whatever is
        // still queued and then finishes (see `runSender`).
        wakeContinuation.finish()
        // Cancelling the connecting task makes the library give up and
        // close what it opened (`AppleScreenSharingBackend.swift:138-141`,
        // `:307-320`, `:555-560`); whatever it returns late is discarded in
        // `run`.
        for task in teardown.otherTasks { task.cancel() }
        teardown.prompts?.forget()

        guard teardown.stage == .established, let session = teardown.session, let sender = teardown.senderTask else {
            // Not signed in, so nothing may be sent. The socket is closed
            // directly, without waiting for the library to notice.
            teardown.transport?.closeNow()
            return
        }

        // Signed in: the releases of held buttons and keys are sent first,
        // in order, then the session is closed. `stop()` itself has already
        // returned by the time this runs.
        Self.close(session, transport: teardown.transport, after: sender)
    }

    /// Closes an established session the library's way, off the caller's
    /// thread, and makes sure the socket is shut afterwards.
    ///
    /// `sender`, when given, is waited for first: it is writing the last
    /// input. The library then releases whatever it believes is still held
    /// on the Mac and gives its queue a second to leave before it closes the
    /// connection (`ARDSessionCore.swift:1149`, `:1175`, `:1191`). The whole
    /// of it is bounded: a write to a Mac that has gone silent would
    /// otherwise hold the old connection open until TCP gives up.
    private static func close(_ session: any RemoteDesktopCore.RemoteSession, transport: MarionetteTransport?,
                              after sender: Task<Void, Never>?) {
        Task(priority: .userInitiated) {
            let limit = Task {
                do {
                    try await Task.sleep(for: stopLimit)
                    transport?.closeNow()
                } catch {}
            }
            await sender?.value
            await session.disconnect()
            limit.cancel()
            transport?.closeNow()
        }
    }

    // MARK: Lifecycle

    private var isEnded: Bool {
        lifecycle.withLockUnchecked { $0.ended }
    }

    /// Makes a callback to the session, unless the attempt has ended.
    ///
    /// The lock is held across the call. That is safe because the session's
    /// sink and mailbox only hop to the main queue and return; a sink must
    /// not call back into the engine from inside a callback.
    private func deliver(_ body: (EngineEventSink) -> Void) {
        lifecycle.withLockUnchecked { state in
            guard !state.ended, let events = state.events else { return }
            body(events)
        }
    }

    /// Reports the end of the attempt, once, and shuts everything down.
    /// Later calls, and any call after `stop()`, do nothing.
    ///
    /// With `while`, the attempt is ended only if the condition still holds.
    /// It is checked under the same lock that moves the attempt on, so a
    /// timer that fires as the attempt advances ends nothing.
    private func end(_ reason: EngineEndReason, while condition: ((Lifecycle) -> Bool)? = nil) {
        let teardown = lifecycle.withLockUnchecked { state -> Teardown? in
            guard !state.ended else { return nil }
            if let condition, !condition(state) { return nil }
            state.ended = true
            state.events?.engineDidEnd(reason)
            return Self.takeTeardown(from: &state)
        }
        guard let teardown else { return }
        wakeContinuation.finish()
        // Cancelled, so it does not send a final batch: this path is a
        // failure, and the engine sends nothing more of its own.
        teardown.senderTask?.cancel()
        for task in teardown.otherTasks { task.cancel() }
        teardown.prompts?.forget()
        if let session = teardown.session {
            // The session is still the library's to close, so that it lets
            // go of anything held on the Mac. One that ended by itself is
            // closed already.
            Self.close(session, transport: teardown.transport, after: nil)
        } else {
            teardown.transport?.closeNow()
        }
    }

    /// Empties the lifecycle of everything it holds.
    private static func takeTeardown(from state: inout Lifecycle) -> Teardown {
        let tasks = [state.connectTask, state.eventsTask, state.framesTask, state.cursorTask,
                     state.signInDeadline, state.firstPictureWatch].compactMap { $0 }
        let teardown = Teardown(stage: state.stage, transport: state.transport, prompts: state.prompts,
                                session: state.session, senderTask: state.senderTask, otherTasks: tasks)
        state.events = nil
        state.frames = nil
        state.input = nil
        state.transport = nil
        state.prompts = nil
        state.session = nil
        state.connectTask = nil
        state.eventsTask = nil
        state.framesTask = nil
        state.cursorTask = nil
        state.senderTask = nil
        state.signInDeadline = nil
        state.firstPictureWatch = nil
        return teardown
    }

    // MARK: Connecting

    private func begin(target: EngineTarget, credentials: MacCredentials) {
        // Nothing is sent for a name the Mac cannot have.
        guard !credentials.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            end(.authenticationFailed)
            return
        }
        // The sign-in carries a name of at most 255 bytes and a password of
        // at most 1024 (`SRPLogin.swift:120`, `:206`). The library treats a
        // longer one like a refused sign-in and asks again
        // (`AppleScreenSharingBackend.swift:205-207`); it is refused here,
        // before anything is opened, so that a refusal reported later can
        // only be the Mac's.
        guard credentials.username.utf8.count <= 255, credentials.password.utf8.count <= 1024 else {
            end(.incompatible(detail: "The name or password is longer than the Mac's sign-in can carry."))
            return
        }
        // The credentials live in this object until the library asks for
        // them, once, and nowhere else in the engine.
        let prompts = MarionettePrompts(credentials: credentials)
        lifecycle.withLockUnchecked { state in
            guard !state.ended, state.stage == .awaitingCredentials else { return }
            state.stage = .opening
            state.prompts = prompts
            // Typing the password may have taken a while and the session
            // shows "signing in" once it is submitted; what happens next is
            // opening the connection, so say so.
            state.events?.engineDidChangePhase(.connecting)
            state.connectTask = Task(priority: .userInitiated) { [self] in
                await run(target: target, prompts: prompts)
            }
        }
    }

    /// Called by the transport at the moment TCP opens, before the first
    /// handshake byte.
    private func connectionOpened() {
        lifecycle.withLockUnchecked { state in
            guard !state.ended, state.stage == .opening else { return }
            state.stage = .signingIn
            state.step = .negotiating
            state.events?.engineDidChangePhase(.authenticating)
            // A reason the session does not retry: the Mac answered, and
            // whether it saw part of a sign-in is not known.
            state.signInDeadline = Task(priority: .utility) { [weak self, signInLimit] in
                do { try await Task.sleep(for: signInLimit) } catch { return }
                self?.end(.incompatible(detail: "The Mac did not finish signing in in time.")) { $0.stage == .signingIn }
            }
        }
    }

    /// The library's own account of how far the attempt has got
    /// (`Session.swift:13-21`). Used for the wording of a failure and to
    /// stop the sign-in clock; never for a security decision.
    private func libraryProgressed(to phase: ConnectionPhase) {
        lifecycle.withLockUnchecked { state in
            guard !state.ended, state.stage == .signingIn else { return }
            switch phase {
            case .authenticating:
                state.step = .signingIn
            case .preparingDisplays:
                // Signed in and switched to encrypted records
                // (`AppleScreenSharingBackend.swift:223`). From here the
                // library's limit on the first picture applies.
                state.step = .awaitingPicture
                state.signInDeadline?.cancel()
                state.signInDeadline = nil
            case .openingTunnel, .reachingHost, .negotiating, .waitingForRemoteUser, .startingMedia:
                break
            }
        }
    }

    private func run(target: EngineTarget, prompts: MarionettePrompts) async {
        // A stray space around a typed address would otherwise be looked up
        // as part of the name.
        let host = target.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let transport = MarionetteTransport(host: host, port: UInt16(clamping: target.port)) { [weak self] in
            self?.connectionOpened()
        }
        let registered = lifecycle.withLockUnchecked { state -> Bool in
            guard !state.ended else { return false }
            state.transport = transport
            return true
        }
        guard registered else { return }

        // The settings, each read from `Session.swift:126-183`:
        //
        // - `mode: .require(.standard)`: framebuffer updates over the one
        //   TCP connection. Never the default `.automatic`, which prefers
        //   the High Performance mode with its UDP media and virtual
        //   displays (`AppleScreenSharingBackend.swift:387-397`).
        // - `displays`: the default, the Mac's own displays. The only other
        //   choice names one display by an id that is not known before the
        //   connection exists (`Capabilities.swift:253-257`). See
        //   `runEvents` for what a Mac with several displays produces.
        // - `quality`: `.full` sends exact pixels, `.adaptive` the Mac's
        //   lossy tiles (`ARDEngine.swift:85`).
        // - No audio, no clipboard: with `wantsClipboard` false the Mac is
        //   not asked to watch its pasteboard and nothing of it is sent
        //   (`AppleScreenSharingBackend.swift:147`, `ARDConnection.swift:263-265`).
        // - `clientName` has no use in this back end; it is set so that no
        //   other product's name is carried anywhere.
        // - `requiresServerAuthentication` and `requiresEncryption`: see
        //   the security check below. Both are false by default.
        var options = SessionOptions()
        options.mode = .require(.standard)
        options.quality = target.quality == .lossless ? .full : .adaptive
        options.controlMode = .control
        options.wantsAudio = false
        options.wantsClipboard = false
        options.clientName = "MiniBeach"
        options.requiresServerAuthentication = true
        // Always, whatever the target says: this engine has no unencrypted
        // mode, and `EngineTarget.allowsUnencryptedStream` is not read here.
        options.requiresEncryption = true

        let request = ConnectionRequest(options: options, transport: transport, prompts: prompts) { [weak self] phase in
            self?.libraryProgressed(to: phase)
        }

        let session: any RemoteDesktopCore.RemoteSession
        do throws(ConnectionFailure) {
            session = try await backend.connect(request)
        } catch {
            transport.closeNow()
            let context = lifecycle.withLockUnchecked { state in
                MarionetteFailureContext(step: state.step,
                                         signInWasRefused: transport.refusedSecondStream || prompts.declinedRepeatSignIn,
                                         declinedSessionChoice: prompts.declinedSessionChoice,
                                         transportFailure: transport.failureSummary)
            }
            // After stop() this does nothing: a connect that fails late is
            // discarded.
            end(MarionetteFailureContext.endReason(for: error, context: context))
            return
        }
        guard !isEnded else {
            // Stopped while connecting: a session that arrives late is
            // closed and never used.
            await discard(session, transport)
            return
        }

        // The security check.
        //
        // What the library was told to refuse by itself, and where:
        //
        // - `requiresServerAuthentication` becomes "sign in with SRP only"
        //   (`AppleScreenSharingBackend.swift:154`). A Mac that does not
        //   offer SRP is refused after its list of sign-in methods has been
        //   read and before a method is chosen (`ARDConnection.swift:166-168`);
        //   only the protocol version line has been sent by then. With SRP,
        //   the Mac's own proof is checked before the sign-in counts
        //   (`ARDConnection.swift:332-341`, `SRPLogin.swift:243-248`).
        // - `requiresEncryption` (`AppleScreenSharingBackend.swift:156`;
        //   it is dropped for a transport that says it is a tunnel, which
        //   `MarionetteTransport` never does) removes the one sign-in that
        //   agrees no key (`ARDConnection.swift:159-164`) and refuses a Mac
        //   that will not start the encrypted record layer, before anything
        //   after the sign-in is sent (`ARDConnection.swift:250-253`).
        //
        // What has crossed the network unencrypted by now, in both
        // directions (`ARDConnection.swift:147-292`):
        //
        // - The protocol version lines and the Mac's list of sign-in methods.
        // - The SRP exchange (`SRPLogin.swift:22-29`): the choice of method
        //   and the first message in one write, carrying the account name;
        //   the Mac's salt, public value and iteration count; the viewer's
        //   public value and proof; the Mac's proof; the result. The
        //   password is never sent, and a listener gets nothing it could
        //   test password guesses against.
        // - ClientInit and ServerInit: the desktop size, pixel layout, the
        //   Mac's computer name and its list of supported messages
        //   (`Handshake.swift:207-214`). If someone else is using the Mac's
        //   screen, also the Mac's offer naming that user
        //   (`SessionSelect.swift:10-14`); see `MarionettePromptPolicy`.
        // - If that offer includes the session at the Mac's screen, which
        //   the library takes without asking
        //   (`AppleScreenSharingBackend.swift:474-478`): the viewer's answer,
        //   which is the command and the name "MiniBeach" and no credentials
        //   (`ARDConnection.swift:228`, `SessionSelect.swift:95-125`), and
        //   the Mac's verdict on it (`ARDConnection.swift:229`).
        // - The viewer's prelude (`ARDConnection.swift:256-271`): a viewer
        //   description, which carries Apple's viewer's version numbers and
        //   nothing about this device (`ClientMessages.swift:396-419`), the
        //   control mode, and the request to start encryption.
        // - Anything the Mac says between the prelude and its reply, which
        //   the library reads and steps over: a bell, a status code, or one
        //   of the notices it does not act on, among them one that carries
        //   information about the Mac's system (`ARDConnection.swift:389-391`,
        //   `ServerMessages.swift:103-116`). Status codes start once the
        //   Mac has seen the prelude (`ARDConnection.swift:256-258`).
        // - The Mac's reply to that request: one update holding the session
        //   key and IV, each wrapped under the key SRP produced
        //   (`ARDConnection.swift:387-410`, `RecordLayer.swift:21-30`).
        //
        // No picture data and no input cross unencrypted. Until the session
        // key has arrived the library accepts no rectangle but the one that
        // carries it, and ends the attempt on any other
        // (`ARDConnection.swift:397-400`). The first request for pixels is
        // made only after that (`ARDEngine.swift:80-100`, `:470-479`), when
        // everything the viewer sends is sealed (`ARDConnection.swift:283`,
        // `ARDOutbound.swift:152-155`) and everything it reads is opened
        // (`ARDConnection.swift:450-451`) as AES-128-CBC records with an
        // integrity check (`RecordLayer.swift:41-44`). A machine in the
        // middle could still put unrequested bytes on the wire before the
        // key; they would be refused as above and never shown.
        //
        // The library's answers are read back here, because nothing may be
        // shown on the strength of settings alone. (a) The sign-in was SRP,
        // so the Mac proved itself (`AppleScreenSharingBackend.swift:245`).
        // (b) The record layer is running (`ARDConnection.swift:290`). The
        // session was handed over only after its first picture arrived
        // (`AppleScreenSharingBackend.swift:254-321`), so that picture
        // exists inside the library; nothing of it has been taken yet.
        let info = session.info
        guard info.isServerAuthenticated else {
            end(.serverNotAuthenticated)
            await discard(session, transport)
            return
        }
        guard info.isEncrypted else {
            end(.streamNotEncrypted)
            await discard(session, transport)
            return
        }
        let protection = StreamProtection.encryptedByProtocol(detail: "AES-128 records, Mac verified by SRP")

        // Subscribed before the layout is read, so a change between the two
        // is not missed.
        let events = session.events()
        let cursor = session.cursor()
        guard let display = session.layout.displays.first else {
            end(.incompatible(detail: "The Mac did not say what its screen is."))
            await discard(session, transport)
            return
        }

        // Verified. From here pictures and input may flow.
        let opened = lifecycle.withLockUnchecked { state -> Bool in
            guard !state.ended, let input = state.input else { return false }
            state.stage = .established
            state.session = session
            state.display = display.id
            state.signInDeadline?.cancel()
            state.signInDeadline = nil
            // Before any picture: the session checks the protection again
            // when the first frame arrives.
            state.events?.engineDidDetermineProtection(protection)
            state.events?.engineDidChangePhase(.waitingForFirstFrame)
            state.eventsTask = Task(priority: .userInitiated) { [self] in
                await runEvents(events, of: session)
            }
            state.framesTask = Task(priority: .userInitiated) { [self] in
                await runFrames(of: session, display: display.id, after: nil)
            }
            state.cursorTask = Task(priority: .userInitiated) { [self] in
                await runCursor(cursor, of: session)
            }
            state.senderTask = Task(priority: .high) { [self] in
                await runSender(to: session, from: input)
            }
            // A reason the session does not retry, so the sign-in is not
            // repeated without the user.
            state.firstPictureWatch = Task(priority: .utility) { [weak self, firstPictureLimit] in
                do { try await Task.sleep(for: firstPictureLimit) } catch { return }
                self?.end(.incompatible(detail: "The Mac signed in but its screen did not arrive.")) { !$0.hasPublished }
            }
            return true
        }
        if !opened { await discard(session, transport) }
    }

    /// Shuts a session that is not going to be used. The socket is closed
    /// first, at once; the library is then told, so that it stops its own
    /// work on the session.
    private func discard(_ session: any RemoteDesktopCore.RemoteSession, _ transport: MarionetteTransport) async {
        transport.closeNow()
        await session.disconnect()
    }

    // MARK: Library events

    /// Follows the session's state and layout.
    ///
    /// The end of the session arrives here as a reason (`Errors.swift:105-122`).
    /// Only the reasons the library itself calls recoverable become
    /// `.connectionLost`, which MiniBeach's session answers by reconnecting
    /// and signing in again: the network dropped, or the Mac sent nothing
    /// for fifteen seconds (`ARDSessionCore.swift:307-314`, `:1311`). A Mac
    /// that closes the session (logout, shutdown, someone at the Mac ending
    /// it; `ARDEngine.swift:281`, `ARDSessionCore.swift:1310`), whether in
    /// good order or with a reset (`MarionetteByteStream.streamError(for:)`),
    /// and a stream that breaks the protocol are reported with a reason that
    /// is not retried.
    ///
    /// The library does not replay the end to a late subscriber
    /// (`Broadcaster.swift:33-52`, `ARDSessionCore.swift:360`). A session
    /// that ended before this task subscribed therefore shows up as a stream
    /// with nothing in it, and its reason is read from the session's state
    /// (`AppleScreenSharingBackend.swift:642`).
    ///
    /// Layout: with the default display choice a Mac with several displays
    /// is received as one framebuffer holding all of them, and the library
    /// lists each as a display of its own, the Mac's main display (the one
    /// with the menu bar) first (`ARDEngine.swift:540-573`). MiniBeach shows
    /// and controls that first display only. The others are still received,
    /// which costs bandwidth and memory, and the pointer cannot be moved onto
    /// them from the phone. When the display in first place becomes another
    /// one, its pictures are followed from then on.
    private func runEvents(_ events: AsyncStream<SessionEvent>, of session: any RemoteDesktopCore.RemoteSession) async {
        for await event in events {
            switch event {
            case .stateChanged(.disconnected(let reason)):
                let failure = lifecycle.withLockUnchecked { $0.transport?.failureSummary }
                end(Self.endReason(for: reason, transportFailure: failure))
                return

            case .layoutChanged(let layout):
                guard let main = layout.displays.first else { continue }
                lifecycle.withLockUnchecked { state in
                    guard !state.ended, state.stage == .established, state.display != main.id else { return }
                    state.display = main.id
                    // The new consumer starts only once the old one has
                    // returned, so two never publish at the same time.
                    let previous = state.framesTask
                    previous?.cancel()
                    state.framesTask = Task(priority: .userInitiated) { [self] in
                        await runFrames(of: session, display: main.id, after: previous)
                    }
                }

            case .stateChanged, .capabilitiesChanged, .notice:
                // Connected and suspended (see `requestFullRefresh`), the
                // capabilities this engine does not use, and notices such as
                // the bell and a locked screen.
                break
            }
        }
        // The stream has ended without a disconnect event having been seen
        // here. Either this task was cancelled because the attempt ended,
        // and what follows does nothing; or the session had ended before
        // the subscription was made, and its state still says why. With no
        // reason to be had, the end is reported as one that is not retried:
        // only what the library calls recoverable is.
        guard case .disconnected(let reason) = session.state else {
            end(.incompatible(detail: "The screen sharing session ended."))
            return
        }
        let failure = lifecycle.withLockUnchecked { $0.transport?.failureSummary }
        end(Self.endReason(for: reason, transportFailure: failure))
    }

    /// Why an established session ended, as the session is told. No text
    /// from the library or from the Mac is passed on.
    static func endReason(for reason: RemoteDesktopCore.DisconnectReason, transportFailure: String?) -> EngineEndReason {
        switch reason {
        case .connectionLost:
            .connectionLost(detail: transportFailure ?? "The Mac stopped responding.")
        case .mediaStalled:
            // Recoverable too, but belongs to the mode MiniBeach never asks for.
            .connectionLost(detail: "The Mac's picture stopped arriving.")
        case .remoteClosed:
            .incompatible(detail: "The Mac closed the screen sharing session.")
        case .protocolViolation:
            .incompatible(detail: "The screen sharing stream could not be read.")
        case .userInitiated:
            // Only this engine closes the session, and it reports the end
            // before it does.
            .incompatible(detail: "The screen sharing session ended.")
        }
    }

    // MARK: Pictures

    /// The one consumer of the library's pictures of one display.
    ///
    /// The library keeps the authoritative framebuffer and applies every
    /// update to it. After each update it copies what changed into a pixel
    /// buffer and publishes that (`ARDEngine.swift:487-515`,
    /// `Framebuffer.swift:135-152`); its mailbox holds only the newest one
    /// (`Frame.swift:44-49`). So when this task or the renderer is behind,
    /// presentations are skipped while the framebuffer has still received
    /// every update. The first element is the current picture
    /// (`Frame.swift:167-181`), which exists because the library does not
    /// hand a session over before its first update with pixels has ended
    /// (`ARDEngine.swift:506`, `AppleScreenSharingBackend.swift:254-321`).
    /// That update is the Mac's answer to a request for the whole
    /// framebuffer (`ARDEngine.swift:595`, `:476`). Which parts of it were
    /// painted cannot be seen from here: a first element is always marked
    /// as changed everywhere.
    private func runFrames(of session: any RemoteDesktopCore.RemoteSession, display: DisplayID,
                           after previous: Task<Void, Never>?) async {
        await previous?.value
        let mailbox = session.frames(for: display)
        var lastArrival: UInt64 = 0
        while !Task.isCancelled, let frame = await mailbox.next() {
            let arrivedAt = Diagnostics.now()
            // Counted per picture received here, not per protocol update:
            // pictures the library merged before this task took them are
            // not seen. Decoding happens inside the library and cannot be
            // timed from here, so that timing is left without samples.
            Diagnostics.shared.add(.updatesReceived)
            Diagnostics.shared.add(.rectanglesReceived, frame.damage.rectangles.count)
            if lastArrival != 0 { Diagnostics.shared.record(.updateInterval, from: lastArrival, to: arrivedAt) }
            lastArrival = arrivedAt
            publish(frame, arrivedAt: arrivedAt)
        }
    }

    /// Hands one picture to the renderer without copying it.
    ///
    /// The picture is a pixel buffer from the library's pool, backed by an
    /// IOSurface, 32-bit BGRA (`SnapshotBuffers.swift:125-134`). The surface
    /// goes to the renderer as it is, and the buffer itself is the frame's
    /// owner. That is what keeps the library from writing into a surface the
    /// renderer may still read: the pool hands a buffer out again only when
    /// nothing holds it any more, and MiniBeach's mailbox holds the owner of
    /// the picture on screen and of the one waiting until the renderer has
    /// moved past them. The renderer takes a new picture only after its
    /// previous frame has left the GPU.
    ///
    /// The pool has three buffers of a size (`SnapshotBuffers.swift:21-23`,
    /// `Framebuffer.swift:28`). At rest two are held: the newest, by the
    /// library (`Frame.swift:189`) and by MiniBeach's mailbox, and the one
    /// before it, on screen. That leaves one to fill. All three are held only
    /// from the moment the library publishes a picture until this task has
    /// forwarded it, which replaces the waiting one. If the library wants a
    /// buffer in that moment it keeps the changes and tries again 20 ms
    /// later (`ARDEngine.swift:499-514`). This task does nothing but forward,
    /// so the wait is a task switch and at most one retry; a renderer that
    /// has stopped (the app in the background) holds one buffer, not more.
    private func publish(_ frame: DisplayFrame, arrivedAt: UInt64) {
        let width = frame.pixelSize.width, height = frame.pixelSize.height
        let surface = frame.surface.withUnsafeBackingIOSurfaceIfPresent { MarionetteSurface($0) }?.surface
        guard let surface, width > 0, height > 0, surface.width == width, surface.height == height,
              surface.pixelFormat == kCVPixelFormatType_32BGRA else {
            // A session that goes on taking input while its picture cannot
            // be shown must not be left running.
            end(.incompatible(detail: "This device could not show the Mac's screen."))
            return
        }
        lifecycle.withLockUnchecked { state in
            // A picture of a display that is no longer the one shown is
            // dropped: its consumer is on its way out.
            guard !state.ended, state.display == frame.display, let frames = state.frames else { return }
            state.hasPublished = true
            state.firstPictureWatch?.cancel()
            state.firstPictureWatch = nil
            // `appliedAt` is when the picture reached this engine. The
            // library does not say when its pixels were applied.
            frames.publish(FrameMailbox.Frame(surface: surface, width: width, height: height,
                                              owner: frame.surface, appliedAt: arrivedAt))
        }
    }

    // MARK: Pointer

    /// Forwards the Mac's pointer shape and the moves made at the Mac.
    ///
    /// In this mode the pointer is not painted into the pictures
    /// (`Cursor.swift:38-39`); the app draws it. The stream is latest-wins
    /// and starts with the current state (`ARDSessionCore.swift:361`,
    /// `:410`). The library also sends a state for every pointer event this
    /// engine sends (`ARDSessionCore.swift:563-565`), so a shape is forwarded
    /// only when it changed, and a position only when the count of moves
    /// made at the Mac did (`Cursor.swift:40-43`).
    private func runCursor(_ cursor: AsyncStream<CursorState>, of session: any RemoteDesktopCore.RemoteSession) async {
        enum Shown: Equatable {
            case nothingYet
            case hidden
            case shape(id: UInt64, scale: Double)
        }
        var shown = Shown.nothingYet
        var remoteMoves: UInt64 = 0
        for await state in cursor {
            guard let display = lifecycle.withLockUnchecked({ $0.ended ? nil : $0.display }).flatMap({ session.layout[$0] })
            else { continue }

            // Until the Mac has sent a shape there is nothing to forward and
            // the app draws its own arrow.
            let now: Shown
            if !state.isVisible {
                now = .hidden
            } else if let image = state.image {
                now = .shape(id: image.id, scale: display.scale)
            } else {
                now = .nothingYet
            }
            if now != shown {
                shown = now
                switch now {
                case .hidden:
                    deliver { $0.engineDidUpdateCursor(nil) }
                case .shape:
                    if let image = state.image.flatMap({ MarionetteCursor.image(from: $0, displayScale: display.scale) }) {
                        deliver { $0.engineDidUpdateCursor(image) }
                    }
                case .nothingYet:
                    break
                }
            }

            guard state.remoteMoves != remoteMoves else { continue }
            remoteMoves = state.remoteMoves
            // The Mac reports this viewer's own moves back as well. The
            // library drops a report that equals the last position it sent
            // (`ARDSessionCore.swift:673-676`), but while a finger is moving
            // the pointer the reports are of positions already left behind,
            // and following them would pull the pointer back.
            guard !Self.isEchoOfOwnPointer(now: Diagnostics.now(), lastOwnPointerAt: lastOwnPointerAt.withLock { $0 }),
                  let position = state.position,
                  let local = MarionetteCursor.position(position, in: display.frameInDesktop) else { continue }
            deliver { $0.engineDidMovePointer(x: local.x, y: local.y) }
        }
    }

    /// Whether a pointer position reported by the Mac is to be taken as the
    /// engine's own movement coming back. Times are uptime nanoseconds.
    static func isEchoOfOwnPointer(now: UInt64, lastOwnPointerAt: UInt64) -> Bool {
        lastOwnPointerAt != 0 && now >= lastOwnPointerAt && now - lastOwnPointerAt < pointerEchoWindow
    }

    // MARK: Input

    /// The only consumer of the attempt's input queue. It exists only once
    /// the security check has passed.
    ///
    /// Each wake-up drains the queue and hands every event to the library,
    /// in order. The library's `send` does not block: it seals each message
    /// and queues it for its one writer (`Input.swift:364-371`,
    /// `ARDOutbound.swift:147-165`). When the connection is backed up by
    /// more than 16 KiB the library itself replaces a waiting pointer move
    /// with the newer one and never drops a press, a release or a key
    /// (`ARDSessionCore.swift:577-611`).
    ///
    /// The first seconds: a Mac discards input for a while after a sign-in,
    /// so the library holds everything sent in the first 2.6 seconds after
    /// the handshake and then sends it in order (`ARDSessionCore.swift:47-51`,
    /// `:593-608`). A tap made the moment the desktop appears therefore
    /// takes effect late, not never.
    ///
    /// When `stop()` finishes the wake stream the loop ends and one last
    /// drain sends what is still queued: the releases of held buttons and
    /// keys. When the attempt ends for any other reason the task is
    /// cancelled instead, and sends nothing more.
    private func runSender(to session: any RemoteDesktopCore.RemoteSession, from input: InputQueue) async {
        var mapper = MarionetteInputMapper()
        for await _ in wake {
            sendQueued(from: input, to: session, mapper: &mapper)
        }
        if !Task.isCancelled {
            sendQueued(from: input, to: session, mapper: &mapper)
        }
    }

    private func sendQueued(from input: InputQueue, to session: any RemoteDesktopCore.RemoteSession,
                            mapper: inout MarionetteInputMapper) {
        while true {
            let batch = input.drain()
            guard !batch.events.isEmpty else { return }
            guard let id = lifecycle.withLockUnchecked({ $0.display }) else { return }
            // Read for every batch: positions are only taken for the layout
            // that is current (see `MarionetteInputTarget.layoutGeneration`).
            let layout = session.layout
            let display = layout[id]
            let target = MarionetteInputTarget(display: id, size: display?.pixelSize, scale: display?.scale ?? 1,
                                               layoutGeneration: layout.generation)
            var sent = 0
            var movedPointer = false
            for event in batch.events {
                let translated = mapper.map(event, target: target)
                for libraryEvent in translated { session.input.send(libraryEvent) }
                if !translated.isEmpty { sent += 1 }
                switch event {
                case .pointerMove, .buttonChange: movedPointer = true
                case .scroll, .key: break
                }
            }
            if movedPointer { lastOwnPointerAt.withLock { $0 = Diagnostics.now() } }
            Diagnostics.shared.record(.enqueueToSend, from: batch.oldestEnqueuedAt)
            Diagnostics.shared.add(.inputEventsSent, sent)
        }
    }
}

/// Carries a surface out of the closure that exposes it. The surface is one
/// the library has finished writing (`Frame.swift:210-218`), and from here
/// on it is only read.
private struct MarionetteSurface: @unchecked Sendable {
    let surface: IOSurface
    init(_ surface: IOSurface) { self.surface = surface }
}

// MARK: - Sign-in questions

/// How the library's questions during a connection attempt are answered
/// (`Prompts.swift:4-11`, `:139-149`).
enum MarionettePromptPolicy {
    /// - Credentials: answered for the first request only. A request with a
    ///   higher attempt number means the Mac refused the first answer
    ///   (`Prompts.swift:38-39`); answering it would be a second sign-in, so
    ///   it is cancelled. `credentials` is nil once they have been given.
    /// - Session choice: asked when another account is using the Mac's
    ///   screen (`Prompts.swift:117-137`). The two choices the library puts
    ///   to its caller are to ask that person for permission, which puts a
    ///   request on their screen and waits up to ten minutes for them
    ///   (`AppleScreenSharingBackend.swift:456`), or to log in to a separate
    ///   session of one's own, which is not the Mac's desktop and sends the
    ///   credentials a second time (`ARDConnection.swift:219-228`). MiniBeach
    ///   is for the owner signing in as the user who is at the Mac, where
    ///   this question does not arise, so both are declined and the attempt
    ///   ends. (If a Mac offers the session at its screen outright, the
    ///   library takes it without asking: `AppleScreenSharingBackend.swift:474-478`.
    ///   That shares the existing desktop, which is what MiniBeach wants.)
    /// - The rest belong to SSH tunnels, which MiniBeach does not use.
    static func response(to prompt: SessionPrompt, credentials: MacCredentials?) -> PromptResponse {
        switch prompt {
        case .credentials(let request):
            guard request.attempt == 1, let credentials else { return .cancel }
            return .credentials(username: credentials.username, password: credentials.password)
        case .sessionSelect, .hostKey, .keyPassphrase, .keyboardInteractive:
            return .cancel
        }
    }
}

/// Answers the library's questions for one attempt, and remembers which of
/// them it declined so the engine can say why the attempt ended.
///
/// It holds the credentials from the moment the user submitted them until
/// the library asks, and gives them out once. Nothing here is logged.
final class MarionettePrompts: PromptHandler {
    private struct State {
        var credentials: MacCredentials?
        var declinedRepeatSignIn = false
        var declinedSessionChoice = false
    }
    private let state: OSAllocatedUnfairLock<State>

    init(credentials: MacCredentials) {
        state = OSAllocatedUnfairLock(initialState: State(credentials: credentials))
    }

    /// True if the library asked for credentials again after a refusal.
    var declinedRepeatSignIn: Bool { state.withLock { $0.declinedRepeatSignIn } }
    /// True if the Mac asked how to share a screen someone else is using.
    var declinedSessionChoice: Bool { state.withLock { $0.declinedSessionChoice } }

    func resolve(_ prompt: SessionPrompt) async -> PromptResponse {
        state.withLock { state in
            let response = MarionettePromptPolicy.response(to: prompt, credentials: state.credentials)
            switch prompt {
            case .credentials(let request):
                state.credentials = nil
                if request.attempt > 1 { state.declinedRepeatSignIn = true }
            case .sessionSelect:
                state.declinedSessionChoice = true
            case .hostKey, .keyPassphrase, .keyboardInteractive:
                break
            }
            return response
        }
    }

    /// Drops the credentials if the library never asked for them.
    func forget() {
        state.withLock { $0.credentials = nil }
    }
}

// MARK: - Failures

/// What the engine knows about an attempt when the library reports that it
/// failed, and the translation of that failure for the session.
struct MarionetteFailureContext: Sendable, Equatable {
    /// How far the attempt had got.
    enum Step: Sendable, Equatable {
        /// The TCP connection had not opened.
        case opening
        /// TCP was open; the library was checking that a Mac answers.
        case negotiating
        /// The sign-in exchange, or the switch to encryption after it.
        case signingIn
        /// Signed in and encrypted; waiting for the first picture.
        case awaitingPicture
    }

    var step: Step
    /// The library asked for a second connection or for the credentials
    /// again, which it does only after the Mac refused the sign-in
    /// (`AppleScreenSharingBackend.swift:199-207`).
    var signInWasRefused = false
    var declinedSessionChoice = false
    /// The transport's own account of what went wrong, if anything did.
    var transportFailure: String?

    /// Turns the library's failure (`Errors.swift:27-64`) into the reason
    /// the session is told.
    ///
    /// The session reconnects by itself after `.unreachable` and
    /// `.connectionLost`, signing in again with the credentials it holds.
    /// So `.unreachable` is used only when the connection never opened. The
    /// library also says "unreachable", and "timed out reaching the host",
    /// for a connection that closed or failed part-way through the sign-in
    /// (`AppleScreenSharingBackend.swift:432-437`, `:574`,
    /// `ARDSessionCore.swift:1325-1326`); the Mac had answered then, and
    /// what it made of the interrupted sign-in is not known, so that is
    /// reported with a reason that is not retried.
    ///
    /// No text from the library or from the Mac is passed on.
    static func endReason(for failure: ConnectionFailure, context: MarionetteFailureContext) -> EngineEndReason {
        switch failure {
        case .authenticationFailed:
            return .authenticationFailed

        case .cancelled:
            // The library reports a declined question as "cancelled"
            // (`AppleScreenSharingBackend.swift:174-177`, `:485-487`), and
            // also the refused request for a second connection
            // (`MarionetteTransport.openStream`). A cancellation by `stop()`
            // never gets this far: the attempt has already ended.
            if context.signInWasRefused { return .authenticationFailed }
            if context.declinedSessionChoice {
                return .incompatible(detail: "Another user is using this Mac's screen. MiniBeach connects only as the user who is logged in at the Mac.")
            }
            return .incompatible(detail: "The connection attempt ended \(context.step.when).")

        case .localNetworkDenied:
            return .localNetworkDenied

        case .unreachable, .timedOut(phase: .reachingHost):
            if context.step == .opening {
                return .unreachable(detail: context.transportFailure ?? "The Mac did not answer in time.")
            }
            return .incompatible(detail: "The connection to the Mac ended \(context.step.when).")

        case .timedOut(phase: .preparingDisplays):
            return .incompatible(detail: "The Mac signed in but its screen did not arrive.")

        case .timedOut:
            return .incompatible(detail: "The Mac stopped answering \(context.step.when).")

        case .serverNotAuthenticated, .identityUnverifiable:
            return .serverNotAuthenticated

        case .notEncrypted:
            return .streamNotEncrypted

        case .unsupportedServer(let detail):
            // The library's sentence for "this server offers no sign-in that
            // proves who it is" (`ARDConnection.swift:167`), matched as it is
            // written at the pinned commit. It is the library's own text; the
            // list of methods the server sent follows it and is not read.
            if detail.hasPrefix("the server offers no login that proves its identity") {
                return .serverNotAuthenticated
            }
            return .incompatible(detail: "This Mac's Screen Sharing is not one MiniBeach can use.")

        case .otherProtocol:
            return .incompatible(detail: "The computer that answered is not a Mac with Screen Sharing.")

        case .permissionDenied:
            return .incompatible(detail: "The Mac refused the connection.")

        case .protocolViolation:
            return .incompatible(detail: "The Mac's Screen Sharing reply was not understood (\(context.step.when)).")

        case .busy, .modeUnavailable, .tunnelFailed, .hostKeyRejected:
            // Failures of the High Performance mode and of SSH tunnels,
            // neither of which this engine asks for.
            return .incompatible(detail: "The Mac could not start the screen sharing session.")
        }
    }
}

extension MarionetteFailureContext.Step {
    /// The step in words, to finish a sentence with.
    var when: String {
        switch self {
        case .opening: "before it opened"
        case .negotiating: "before sign-in began"
        case .signingIn: "during sign-in"
        case .awaitingPicture: "after sign-in, before the screen arrived"
        }
    }
}

// MARK: - Pointer image

enum MarionetteCursor {
    /// The largest pointer edge drawn, in Mac pixels. The library accepts
    /// shapes up to 256 on a side (`CursorCache.swift:17-19`).
    private static let maximumEdge = 1024

    /// The Mac's pointer shape as an image in the desktop's own pixels.
    ///
    /// The library gives tightly packed 32-bit BGRA with premultiplied
    /// alpha, `width * 4` bytes a row, and says how many image pixels make a
    /// point (`Cursor.swift:10-16`). A Mac sends the same point-sized shape
    /// whatever the display's density (`CursorCache.swift:69-70`), while the
    /// app draws the image as so many pixels of the desktop. The shape is
    /// therefore scaled to the display's pixels per point, and the hotspot
    /// with it.
    static func image(from shape: CursorImage, displayScale: Double) -> RemoteCursorImage? {
        let width = shape.pixelSize.width, height = shape.pixelSize.height
        guard width > 0, height > 0, width <= maximumEdge, height <= maximumEdge,
              shape.bgraPixels.count == width * height * 4,
              let provider = CGDataProvider(data: shape.bgraPixels as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                      | CGImageAlphaInfo.premultipliedFirst.rawValue)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let source = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo,
                                   provider: provider, decode: nil, shouldInterpolate: true,
                                   intent: .defaultIntent) else { return nil }

        let factor = scaleFactor(imageScale: shape.scale, displayScale: displayScale)
        let hotspot = CGPoint(x: shape.hotspot.x * factor, y: shape.hotspot.y * factor)
        let scaledWidth = Int((Double(width) * factor).rounded()), scaledHeight = Int((Double(height) * factor).rounded())
        guard factor != 1, scaledWidth > 0, scaledHeight > 0, scaledWidth <= maximumEdge, scaledHeight <= maximumEdge,
              let context = CGContext(data: nil, width: scaledWidth, height: scaledHeight, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else {
            return RemoteCursorImage(image: source, hotspot: CGPoint(x: shape.hotspot.x, y: shape.hotspot.y))
        }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: scaledWidth, height: scaledHeight))
        guard let scaled = context.makeImage() else {
            return RemoteCursorImage(image: source, hotspot: CGPoint(x: shape.hotspot.x, y: shape.hotspot.y))
        }
        return RemoteCursorImage(image: scaled, hotspot: hotspot)
    }

    /// Desktop pixels per image pixel. One when either figure is unusable.
    static func scaleFactor(imageScale: Double, displayScale: Double) -> Double {
        guard imageScale.isFinite, displayScale.isFinite, imageScale > 0, displayScale > 0 else { return 1 }
        return min(max(displayScale / imageScale, 0.25), 4)
    }

    /// A position on the Mac's desktop as a pixel of one display, or nil
    /// when the pointer is on another display.
    static func position(_ position: PixelPoint, in frame: PixelRect) -> (x: Int, y: Int)? {
        guard position.x.isFinite, position.y.isFinite, frame.contains(position) else { return nil }
        return (Int(position.x.rounded(.down)) - frame.x, Int(position.y.rounded(.down)) - frame.y)
    }
}
