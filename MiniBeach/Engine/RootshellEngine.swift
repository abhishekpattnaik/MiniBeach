import CoreGraphics
import Foundation
import IOSurface
import os
import RFBProtocol
import RFBRendering
import RFBTransport

/// The real engine: one connection attempt to the Mac's built-in Screen
/// Sharing service, driven through the lower layers of the rootshell-vnc
/// package (pinned to 0.1.61).
///
/// Only the package's `RFBProtocol`, `RFBTransport` and `RFBRendering`
/// products are linked. Its `rootshellVNC` facade is not: that layer brings
/// its own UI, Keychain storage, automatic reconnection and clipboard
/// handling, none of which MiniBeach wants. Citations below such as
/// `VNCConfiguration.swift:503` name files of that package at the pinned
/// version, and are there so each choice can be checked against the source
/// it was taken from.
///
/// What this engine guarantees, in the order it matters:
///
/// 1. **Fail closed.** No picture is published, no pointer shape forwarded
///    and no input sent until the library's own state says both that the
///    sign-in was the mutually authenticating one (security type 36) and
///    that the session stream is encrypted. If either cannot be confirmed
///    the connection is closed and the attempt ends, with no retry and no
///    other sign-in method. See `run(target:credentials:)`.
/// 2. **Order.** Every picture update is applied on one serial queue in the
///    order the Mac sent it; all input is written by one task in the order
///    it was queued.
/// 3. **Silence after the end.** Once `stop()` has returned, or the attempt
///    has reported its end, nothing more is delivered to the session.
///
/// Sign-in order: the engine reports `.connecting`, asks the session for
/// credentials, and only then opens the TCP connection. The library needs
/// the name and password before it starts and has no way to ask later, so
/// the alternative would be to hold an open, half-finished connection to the
/// Mac for as long as the user takes to type. Asking first means the Mac
/// sees exactly one short connection per attempt. The cost is that an
/// unreachable Mac is only discovered after the credentials were entered.
final class RootshellEngine: RemoteDesktopEngine {
    /// The keysyms the library's own viewer sends to a Mac for each
    /// modifier: `KeyboardInputHandler.swift:460-473` builds the list
    /// (Control_L, the Option keysym, Shift_L, Super_L for Command), and
    /// `KeyboardInputHandler.swift:429-433` chooses Meta_L for Option on an
    /// Apple server.
    let modifierKeysyms: [MacModifier: UInt32] = [
        .command: Keysym.superLeft,
        .option: Keysym.metaLeft,
        .control: Keysym.controlLeft,
        .shift: Keysym.shiftLeft,
    ]

    private enum Stage {
        case idle
        case awaitingCredentials
        /// Opening the TCP connection.
        case opening
        /// TCP is open; the protocol handshake and sign-in are running.
        case signingIn
        /// Signed in and verified. Pictures and input may flow.
        case established
    }

    private struct Lifecycle {
        var stage = Stage.idle
        /// True once the attempt can deliver nothing more: `stop()` was
        /// called or the end was reported.
        var ended = false
        var stopRequested = false
        var events: EngineEventSink?
        var frames: FrameMailbox?
        var input: InputQueue?
        var transport: TransportSession?
        var stream: NetworkByteStream?
        var runTask: Task<Void, Never>?
        var eventTask: Task<Void, Never>?
        var senderTask: Task<Void, Never>?
        /// Ends the attempt if sign-in has not finished in time. Armed when
        /// TCP opens, cancelled when the security check has passed.
        var handshakeDeadline: Task<Void, Never>?
        /// Current desktop size, for clamping pointer positions.
        var framebufferWidth = 0
        var framebufferHeight = 0
    }

    /// What has to be shut down when an attempt ends.
    private struct Teardown {
        let stage: Stage
        let transport: TransportSession?
        let stream: NetworkByteStream?
        let runTask: Task<Void, Never>?
        let eventTask: Task<Void, Never>?
        let senderTask: Task<Void, Never>?
        let handshakeDeadline: Task<Void, Never>?
    }

    private struct Update: Sendable {
        let rects: [(FramebufferRect, Data)]
        /// Which of the library's two delivery paths it came by; the credit
        /// has to be returned through the matching call.
        let viaEventStream: Bool
        let arrivedAt: UInt64
    }

    /// Everything the decode queue owns. Touched only on `decodeQueue`.
    private final class Picture: @unchecked Sendable {
        var transport: TransportSession?
        var renderer: FramebufferRenderer?
        /// Size of the framebuffer the renderer draws into.
        var width = 0
        var height = 0
        /// False while updates are still ones the library read before the
        /// cipher was switched on. See `handle(_:)`.
        var showsUpdates = false
        /// Parts of the desktop the Mac has not painted yet since the
        /// framebuffer was created or resized. Nothing is published while
        /// this is non-empty.
        var unpainted: [CGRect] = []
        /// Rectangles that arrived before the desktop size was known.
        var held: [(FramebufferRect, Data)] = []
        var heldBytes = 0
        /// Surfaces the mailbox reserved the last time one was filled.
        var previouslyReserved: [FramebufferPresentationSurface] = []
        var needsPublish = false
        var newestChangeAt: UInt64 = 0
        var publishRetries = 0
        var publishRetryPending = false
        var lastArrival: UInt64 = 0
        /// True once a picture from this attempt has reached the mailbox.
        var hasPublished = false
        /// True on the adaptive quality, where the Mac pushes changes by
        /// itself and cannot be asked for a complete picture. See `apply`.
        var changeDriven = false
    }

    /// Guards `Lifecycle`, and is held while a callback to the session is
    /// made. `stop()` takes the same lock, which is what makes "no callback
    /// after stop() returns" exact and not merely likely.
    private let lifecycle = OSAllocatedUnfairLock(uncheckedState: Lifecycle())
    /// The one serial queue all picture work runs on.
    private let decodeQueue = DispatchQueue(label: "MiniBeach.engine.decode", qos: .userInitiated)
    private let picture = Picture()
    /// Wakes the input sender. Holds at most one pending wake-up: the
    /// sender drains the whole queue each time, so more would be noise.
    private let wake: AsyncStream<Void>
    private let wakeContinuation: AsyncStream<Void>.Continuation

    /// The pixel layout asked for in SetPixelFormat and decoded with. The
    /// framebuffer and the renderer must use the same one.
    private static let pixelFormat = PixelFormat.bgra8888
    /// A desktop larger than this is refused. ServerInit arrives before the
    /// stream is encrypted, so its size is not yet trustworthy, and it sizes
    /// a memory allocation. 8K (7680 x 4320) is about half of this.
    private static let maximumPixelCount = 64_000_000
    private static let maximumDimension = 16_384
    /// Limits on rectangles kept while the desktop size is unknown, the
    /// same as the library's viewer uses (`VNCSession.swift:1356-1357`).
    private static let maximumHeldRects = 512
    private static let maximumHeldBytes = 64 * 1024 * 1024
    private static let publishRetryDelay = DispatchTimeInterval.milliseconds(16)
    private static let maximumPublishRetries = 30
    /// How long `stop()` lets the final input flush take before closing
    /// the socket anyway.
    private static let stopFlushLimit = Duration.seconds(2)
    /// How long the handshake, the sign-in and the encryption exchange may
    /// take once TCP is open. The library puts no limit on any of its reads,
    /// so without this a Mac that accepts the connection and then says
    /// nothing would leave the attempt at "signing in" for good. The whole
    /// exchange is a few short messages; this is far more than it needs.
    private static let handshakeLimit = Duration.seconds(30)
    /// After sign-in, how long the Mac may send nothing at all while the
    /// first complete picture is still outstanding, and how long that
    /// picture may take in total. Both in nanoseconds. The first is measured
    /// from the last bytes received, so a large picture arriving slowly is
    /// not mistaken for silence.
    private static let firstPictureQuietLimit: UInt64 = 15_000_000_000
    private static let firstPictureLimit: UInt64 = 120_000_000_000
    private static let firstPictureCheckInterval = DispatchTimeInterval.seconds(2)

    init() {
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

        // The library reads variables with this prefix from the process
        // environment, and one of them overrides the security policy
        // (`ConnectionStateMachine.swift:278`). The policy is the heart of
        // this engine, so it does not run where one is set.
        if ProcessInfo.processInfo.environment.keys.contains(where: { $0.hasPrefix("ROOTSHELL_VNC_") }) {
            end(.incompatible(detail: "A diagnostic override is set for this app, so it will not connect."))
            return
        }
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

    /// On a session using the Mac's own change-driven updates (the adaptive
    /// quality), the library renews that subscription; otherwise it sends a
    /// full, non-incremental request (`TransportSession.swift:1806-1816`).
    /// The library's viewer makes the same call when it returns to the
    /// foreground (`VNCSession.swift:4978`).
    func requestFullRefresh() {
        let transport = lifecycle.withLockUnchecked { state in
            state.stage == .established && !state.ended ? state.transport : nil
        }
        guard let transport else { return }
        Task(priority: .userInitiated) {
            try? await transport.requestFramebufferUpdate(incremental: false)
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

        // Ends the sender's wait. It is not cancelled: it finishes the
        // write it is in, then writes whatever is still queued (see
        // `runSender`).
        wakeContinuation.finish()
        teardown.runTask?.cancel()
        teardown.eventTask?.cancel()
        teardown.handshakeDeadline?.cancel()
        releasePicture()

        guard teardown.stage == .established, let sender = teardown.senderTask else {
            // Not signed in, so nothing may be sent. The socket is closed
            // directly because the library's own connect cannot be
            // interrupted while it is doing its sign-in arithmetic; when it
            // finishes it finds the connection gone, and `run` discards the
            // result.
            teardown.stream?.closeNow()
            if let transport = teardown.transport {
                Task(priority: .userInitiated) { await transport.disconnect() }
            }
            return
        }

        // Signed in: the releases of held buttons and keys are written
        // first, in order, then the connection is closed. `stop()` itself
        // has already returned by the time this runs.
        let stream = teardown.stream
        let transport = teardown.transport
        Task(priority: .userInitiated) {
            // A write to a Mac that has gone silent would otherwise hold
            // the old connection open until TCP gives up.
            let watchdog = Task {
                do {
                    try await Task.sleep(for: Self.stopFlushLimit)
                    stream?.closeNow()
                } catch {}
            }
            await sender.value
            watchdog.cancel()
            await transport?.disconnect()
            stream?.closeNow()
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
    private func deliver(_ body: (EngineEventSink, FrameMailbox) -> Void) {
        lifecycle.withLockUnchecked { state in
            guard !state.ended, let events = state.events, let frames = state.frames else { return }
            body(events, frames)
        }
    }

    /// Reports the end of the attempt, once, and shuts everything down.
    /// Later calls, and any call after `stop()`, do nothing.
    ///
    /// With `onlyDuring`, the attempt is ended only if it is still at that
    /// stage. The check is made under the same lock that moves the stage on,
    /// so a timer that fires as the attempt advances ends nothing.
    private func end(_ reason: EngineEndReason, onlyDuring required: Stage? = nil) {
        let teardown = lifecycle.withLockUnchecked { state -> Teardown? in
            guard !state.ended else { return nil }
            if let required, state.stage != required { return nil }
            state.ended = true
            state.events?.engineDidEnd(reason)
            return Self.takeTeardown(from: &state)
        }
        guard let teardown else { return }
        wakeContinuation.finish()
        // Cancelled, so it does not write a final batch: this path is a
        // failure, and nothing more is sent on a connection that failed.
        teardown.senderTask?.cancel()
        teardown.runTask?.cancel()
        teardown.eventTask?.cancel()
        teardown.handshakeDeadline?.cancel()
        teardown.stream?.closeNow()
        releasePicture()
        if let transport = teardown.transport {
            Task(priority: .userInitiated) { await transport.disconnect() }
        }
    }

    /// Empties the lifecycle of everything it holds. Dropping the transport
    /// here is also what frees the library's copy of the credentials, which
    /// it keeps for as long as the transport object lives.
    private static func takeTeardown(from state: inout Lifecycle) -> Teardown {
        let teardown = Teardown(stage: state.stage, transport: state.transport, stream: state.stream,
                                runTask: state.runTask, eventTask: state.eventTask, senderTask: state.senderTask,
                                handshakeDeadline: state.handshakeDeadline)
        state.events = nil
        state.frames = nil
        state.input = nil
        state.transport = nil
        state.stream = nil
        state.runTask = nil
        state.eventTask = nil
        state.senderTask = nil
        state.handshakeDeadline = nil
        return teardown
    }

    private func releasePicture() {
        decodeQueue.async { [self] in
            picture.transport = nil
            picture.renderer = nil
            picture.held = []
            picture.heldBytes = 0
            picture.previouslyReserved = []
            picture.needsPublish = false
        }
    }

    // MARK: Connecting

    private func begin(target: EngineTarget, credentials: MacCredentials) {
        // With no name the library would sign in as an invented user
        // called "user" (`TransportSession.swift:2319`). Nothing is sent.
        guard !credentials.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            end(.authenticationFailed)
            return
        }
        lifecycle.withLockUnchecked { state in
            guard !state.ended, state.stage == .awaitingCredentials else { return }
            state.stage = .opening
            // Typing the password may have taken a while and the session
            // shows "signing in" once it is submitted; what happens next is
            // opening the connection, so say so.
            state.events?.engineDidChangePhase(.connecting)
            // The credentials live in this task's closure and in the
            // transport it creates, and nowhere else in the engine.
            state.runTask = Task(priority: .userInitiated) { [self] in
                await run(target: target, credentials: credentials)
            }
        }
    }

    /// Called by the byte stream at the moment TCP opens, before the first
    /// handshake byte.
    private func connectionOpened() {
        lifecycle.withLockUnchecked { state in
            guard !state.ended, state.stage == .opening else { return }
            state.stage = .signingIn
            state.events?.engineDidChangePhase(.authenticating)
            // A reason the session does not retry: the Mac answered, and
            // whether it saw part of a sign-in is not known.
            state.handshakeDeadline = Task(priority: .utility) { [weak self] in
                do { try await Task.sleep(for: Self.handshakeLimit) } catch { return }
                self?.end(.incompatible(detail: "The Mac did not finish signing in in time."),
                          onlyDuring: .signingIn)
            }
        }
    }

    private func run(target: EngineTarget, credentials: MacCredentials) async {
        // A stray space around a typed address would otherwise be looked up
        // as part of the name.
        let host = target.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(clamping: target.port)
        let stream = NetworkByteStream(host: host, port: port) { [weak self] in
            self?.connectionOpened()
        }
        // `host` and `port` are only used by the library for its UDP media
        // path and for TLS, neither of which this configuration reaches; the
        // connection itself is `stream`. Because the stream does not report
        // its peer address, the library has no address to put in a log line.
        let transport = TransportSession(
            host: host,
            port: port,
            password: credentials.password,
            username: credentials.username,
            preferredPixelFormat: Self.pixelFormat,
            preferredEncodings: Self.encodings(for: target.quality),
            // True keeps the session on plain request-and-reply updates
            // with lossless encodings; false lets the Mac push changes with
            // its adaptive encoding.
            preferFullQualityVideo: target.quality == .lossless,
            displayCount: 1,
            requestsVirtualDisplays: false,
            streamResolution: .original,
            // The Mac sends the pointer as a separate shape and leaves it
            // out of the picture; the app draws it.
            serverRendersCursor: false,
            connection: stream,
            datagramProvider: nil,
            // Type 36 and nothing else. Never `.automatic`, which prefers
            // weaker methods on a Mac (`ConnectionStateMachine.swift:312-317`).
            securityPolicy: .appleSRP,
            appleSessionPreference: .shareConsole)

        let registered = lifecycle.withLockUnchecked { state -> Bool in
            guard !state.ended else { return false }
            state.transport = transport
            state.stream = stream
            return true
        }
        guard registered else { return }

        do {
            try await transport.connect()
        } catch {
            let stage = lifecycle.withLockUnchecked { $0.stage }
            stream.closeNow()
            await transport.disconnect()
            // After stop() this does nothing: a connect that completes or
            // fails late is discarded.
            end(Self.endReason(for: error, stage: stage, transportFailure: stream.failureSummary))
            return
        }
        guard !isEnded else {
            stream.closeNow()
            await transport.disconnect()
            return
        }

        // The security check. It runs here because this is the first point
        // at which the library can answer both questions.
        //
        // What has crossed the network unencrypted by now, in both
        // directions: the protocol version; the list of sign-in methods and
        // the choice of type 36; the SRP exchange, which carries the account
        // name in the clear but not the password, nor anything an
        // eavesdropper could test password guesses against; the sign-in
        // result; ClientInit and ServerInit (the desktop size, pixel layout,
        // the Mac's computer name and its list of supported commands); and
        // one write from the library holding the viewer description, pixel
        // format, encoding list, the request for encryption and the first
        // update request. The Mac's answer to that write is its first update,
        // which carries the session key wrapped under the key SRP produced.
        //
        // One exposure cannot be closed from here. The library puts the
        // first update request in that same write
        // (`TransportSession.swift:3938-3944`, `3962-3969`), and it asks for
        // encryption only if ServerInit lists the command
        // (`TransportSession.swift:3986-3993`), a field nothing has
        // authenticated yet. A Mac that does not list it, or lists it and
        // then declines, can therefore answer with one update of picture
        // data in the clear before this check closes the connection. That
        // update is never decoded or shown (see `handle(_:)`), but it has
        // been on the network. No input has been sent at this point.
        //
        // (a) Mutual authentication. `connect()` returning means the sign-in
        // result was success and, on the type 36 path, that the Mac's own
        // proof matched (`AppleSRPAuthenticator.swift:75-77`); the selected
        // type is read back to be sure that was the path taken.
        let info = await transport.handshakeInfo
        guard info.selectedSecurityType == .appleSRP else {
            stream.closeNow()
            await transport.disconnect()
            end(.serverNotAuthenticated)
            return
        }

        // (b) Encryption. `connect()` does not return until the Mac has
        // either delivered the session key or declined
        // (`TransportSession.swift:1211-1224`), and when the key came the
        // cipher is already installed (`TransportSession.swift:3496-3500`).
        // So the answer is final here, and a Mac that declined is not given
        // time to change its mind: the attempt is closed at once. Only the
        // exact value the library reports for the whole-stream cipher
        // (`TransportSession.swift:1644-1646`) is accepted as encrypted. The
        // library's own notice, `SessionEvent.standardStreamEncrypted`, comes
        // through its event stream afterwards; it is not needed for this
        // decision, and is used in `runEvents` to mark exactly where the
        // encrypted updates begin.
        let protection: StreamProtection
        if case .appleComCryption(cipherMode: nil, keyLength: 128?, mediaSRTP: false) = info.contentEncryption {
            protection = .encryptedByProtocol(detail: "AES-128")
        } else {
            protection = .notEncryptedByProtocol
        }
        let encrypted = protection != .notEncryptedByProtocol
        guard encrypted || target.allowsUnencryptedStream else {
            stream.closeNow()
            await transport.disconnect()
            deliver { events, _ in events.engineDidDetermineProtection(protection) }
            end(.streamNotEncrypted)
            return
        }

        // Verified. From here pictures and input may flow.
        let opened = lifecycle.withLockUnchecked { state -> Bool in
            guard !state.ended, let input = state.input else { return false }
            state.stage = .established
            state.handshakeDeadline?.cancel()
            state.handshakeDeadline = nil
            // Queued before the tasks below exist, so it is ahead of every
            // update on the decode queue. On an encrypted stream nothing is
            // shown until the library marks where encryption began.
            decodeQueue.async { [self] in
                picture.transport = transport
                picture.showsUpdates = !encrypted
                picture.changeDriven = target.quality == .adaptive
            }
            // Before any picture: the session checks the protection again
            // when the first frame arrives.
            state.events?.engineDidDetermineProtection(protection)
            state.events?.engineDidChangePhase(.waitingForFirstFrame)
            state.eventTask = Task(priority: .userInitiated) { [self] in
                await runEvents(of: transport)
            }
            state.senderTask = Task(priority: .high) { [self] in
                await runSender(transport: transport, input: input)
            }
            return true
        }
        guard opened else {
            stream.closeNow()
            await transport.disconnect()
            return
        }
        watchForFirstPicture(since: Diagnostics.now(), on: stream)
        // Only when an unencrypted stream was explicitly allowed. Otherwise
        // the sink is installed by `runEvents`, once the library has marked
        // where encryption began.
        if !encrypted { await installUpdateSink(on: transport) }
    }

    /// Ends an attempt that signed in but is not being sent a picture.
    ///
    /// Nothing else bounds this wait: the library has no read timeout, and
    /// TCP keepalive stays quiet for as long as the Mac's network stack
    /// answers. Checked on the decode queue every couple of seconds until
    /// the first picture has been published or the attempt has ended. The
    /// reason is one the session does not retry, so the sign-in is not
    /// repeated without the user.
    private func watchForFirstPicture(since start: UInt64, on stream: NetworkByteStream) {
        decodeQueue.asyncAfter(deadline: .now() + Self.firstPictureCheckInterval) { [self] in
            guard !isEnded, picture.transport != nil, !picture.hasPublished else { return }
            // Read in this order, so `now` is never the earlier of the two.
            let lastHeard = max(start, stream.lastReceivedAt)
            let now = Diagnostics.now()
            guard now - lastHeard < Self.firstPictureQuietLimit, now - start < Self.firstPictureLimit else {
                fail(.incompatible(detail: "The Mac signed in but its screen did not arrive."))
                return
            }
            watchForFirstPicture(since: start, on: stream)
        }
    }

    /// From here on updates go straight from the library's read loop to the
    /// decode queue, without passing through the event stream.
    private func installUpdateSink(on transport: TransportSession) async {
        await transport.setFramebufferUpdateSink { [weak self] rects in
            guard let self else { return false }
            self.enqueue(rects, viaEventStream: false)
            return true
        }
    }

    /// The encoding list, built to match what the library's viewer
    /// advertises (`VNCConfiguration.swift:503-613`, starting from its
    /// default `[.copyRect, .raw]` at `VNCConfiguration.swift:414`).
    ///
    /// - `.lossless` mirrors its Full Quality mode
    ///   (`VNCConfiguration.swift:551-562`): CopyRect, Zlib, ZRLE, Raw.
    /// - `.adaptive` mirrors its Standard mode
    ///   (`VNCConfiguration.swift:531-550`): Apple's adaptive DCT first,
    ///   with Tight, ZRLE and Zlib behind it.
    ///
    /// Both then get the pseudo-encodings of `VNCConfiguration.swift:567-593`:
    /// desktop size (two forms), Apple's display layout (1105), Apple's
    /// cached pointer shape (1104) and pointer position (1100), and the two
    /// portable pointer shapes.
    ///
    /// Two things are deliberately absent. The HEVC encoding (1010), which
    /// is what would start the High Performance UDP path. And encoding 1103,
    /// which carries the session key: the transport adds it itself, together
    /// with the encryption request (`TransportSession.swift:3928-3944`).
    /// Listing it here would also let a Mac that was not asked to encrypt
    /// start a media stream with it (`TransportSession.swift:3179-3185`).
    private static func encodings(for quality: StreamQuality) -> [Encoding] {
        var list: [Encoding]
        switch quality {
        case .lossless:
            list = [.copyRect, .zlib, .zrle, .raw]
        case .adaptive:
            list = [
                .appleMultiVariantScreenshare, .tight, .lastRect, .zrle, .zlib, .copyRect,
                .unknown(1105), .unknown(1101), .unknown(1100), .unknown(1104),
                .raw, .unknown(-23),
                .serverDisplayInfo,
            ]
        }
        for encoding in [Encoding.desktopSize, .extendedDesktopSize,
                         .unknown(1105), .unknown(1104), .unknown(1100),
                         .cursor, .xCursor] where !list.contains(encoding) {
            list.append(encoding)
        }
        return list
    }

    // MARK: Library events

    /// Reads the library's event stream. It starts only after the security
    /// check, so events the library queued during the handshake are seen
    /// here, in order, and none of them is acted on earlier.
    ///
    /// Until `standardStreamEncrypted` appears, every update comes through
    /// this stream, so the stream's order says exactly which updates the
    /// library read before the cipher was on (those ahead of the notice) and
    /// which after. Each event that matters becomes a job on the decode
    /// queue in that same order, and the direct sink is installed only after
    /// the notice, so no later update can get ahead of it.
    private func runEvents(of transport: TransportSession) async {
        var lastError: VNCProtocolError?
        for await event in transport.events {
            if isEnded { return }
            switch event {
            case .serverInit(let serverInit):
                let width = Int(serverInit.framebufferWidth)
                let height = Int(serverInit.framebufferHeight)
                decodeQueue.async { [self] in sizeAnnounced(width: width, height: height) }

            case .appleDisplayLayout(let displays):
                decodeQueue.async { [self] in layoutAnnounced(displays) }

            case .framebufferUpdate(let rects):
                // Updates from before the sink was installed, and later the
                // ones that come with a display layout, take this path.
                enqueue(rects, viaEventStream: true)

            case .standardStreamEncrypted:
                // "Every update after the one that carried the key is
                // encrypted" (`TransportSession.swift:226-229`).
                decodeQueue.async { [self] in picture.showsUpdates = true }
                await installUpdateSink(on: transport)

            case .error(let error):
                lastError = error

            case .appleUserClosedConnection:
                // Someone at the Mac ended the session. Reported as a
                // reason the session does not retry.
                end(.incompatible(detail: "Screen sharing was ended from the Mac."))
                return

            case .disconnected:
                let failure = lifecycle.withLockUnchecked { $0.stream?.failureSummary }
                end(Self.endReason(for: lastError ?? VNCProtocolError.connectionClosed,
                                   stage: .established, transportFailure: failure))
                return

            default:
                // State changes, bell, clipboard, session state and the
                // media events of modes this engine never enters.
                break
            }
        }
        end(.connectionLost(detail: "The connection ended."))
    }

    // MARK: Pictures (everything below runs on `decodeQueue`)

    private func enqueue(_ rects: [(FramebufferRect, Data)], viaEventStream: Bool) {
        let update = Update(rects: rects, viaEventStream: viaEventStream, arrivedAt: Diagnostics.now())
        decodeQueue.async { [self] in handle(update) }
    }

    /// One update from the Mac.
    ///
    /// Order: the library delivers an update either through the sink or
    /// through its event stream, and never lets a sink update overtake a
    /// stream update that has not been acknowledged. Both paths end in
    /// `decodeQueue.async`, and the acknowledgement of a stream update is
    /// only sent from inside its own job here, so the queue sees updates in
    /// the order the Mac sent them.
    ///
    /// Credit: the library allows a bounded number of updates to be
    /// outstanding and stops asking the Mac for more until one is
    /// acknowledged. The credit is returned as soon as the update has been
    /// applied, before the picture is copied for display, so the next
    /// update can be on its way while this one is shown, and the backlog
    /// of undecoded data stays bounded.
    private func handle(_ update: Update) {
        guard !isEnded, let transport = picture.transport else { return }

        Diagnostics.shared.add(.updatesReceived)
        Diagnostics.shared.add(.rectanglesReceived, update.rects.count)
        Diagnostics.shared.add(.bytesReceived, update.rects.reduce(0) { $0 + $1.1.count })
        if picture.lastArrival != 0 {
            Diagnostics.shared.record(.updateInterval, from: picture.lastArrival, to: update.arrivedAt)
        }
        picture.lastArrival = update.arrivedAt

        var rects = update.rects
        if !picture.showsUpdates {
            // This update was read before the cipher was switched on. In
            // practice it is the single update that carries the session
            // key. Nothing in it is protected, so nothing in it is shown: no
            // picture and no pointer shape. A picture in it means the Mac
            // sent screen contents in the clear, and decoding the rest of
            // the stream without it would be wrong anyway, so the attempt
            // ends. Only a size change is kept, because the encrypted
            // updates that follow are drawn at that size.
            //
            // Known limit: a pointer shape dropped here is also missing
            // from the renderer's shape cache, which is filled only by
            // `applyBatch` (`FramebufferRenderer.swift:189-200`). If the Mac
            // later selects that shape by its number alone, no shape change
            // is produced and the app keeps drawing the previous pointer
            // until the Mac sends a shape in full. Caching it instead would
            // mean showing a bitmap that arrived unprotected.
            guard !rects.contains(where: { $0.0.encoding.isFramebufferContent }) else {
                fail(.incompatible(detail: "The Mac sent picture data before encryption was turned on."))
                return
            }
            rects = rects.filter { $0.0.isSuccessfulDesktopResize }
        }

        if picture.renderer == nil {
            if let resize = rects.last(where: { $0.0.isSuccessfulDesktopResize })?.0 {
                guard install(width: Int(resize.width), height: Int(resize.height)) else { return }
                requestWholeDesktop(from: transport)
            } else {
                // The size is not known yet: it comes with ServerInit, or
                // with a display layout when ServerInit left it open. The
                // rectangles are kept, in order, and the credit is returned
                // so the Mac can send the update that carries the size.
                guard hold(rects) else { return }
                returnCredit(for: update, to: transport)
                return
            }
        }
        apply(rects, creditFor: update)
    }

    private func sizeAnnounced(width: Int, height: Int) {
        guard !isEnded, picture.transport != nil, picture.renderer == nil, width > 0, height > 0 else { return }
        guard install(width: width, height: height) else { return }
        apply([], creditFor: nil)
    }

    /// ServerInit may report a zero size and leave the geometry to Apple's
    /// display layout. The library then adopts the bounding box of the
    /// displays (`TransportSession.swift:5084-5144`); so does this.
    private func layoutAnnounced(_ displays: [AppleDisplayInfo]) {
        guard !isEnded, let transport = picture.transport, picture.renderer == nil else { return }
        let valid = displays.filter { $0.width > 0 && $0.height > 0 }
        guard let first = valid.first else { return }
        var minX = Int64(first.originX), minY = Int64(first.originY)
        var maxX = minX + Int64(first.width), maxY = minY + Int64(first.height)
        for display in valid.dropFirst() {
            minX = min(minX, Int64(display.originX))
            minY = min(minY, Int64(display.originY))
            maxX = max(maxX, Int64(display.originX) + Int64(display.width))
            maxY = max(maxY, Int64(display.originY) + Int64(display.height))
        }
        guard install(width: Int(clamping: maxX - minX), height: Int(clamping: maxY - minY)) else { return }
        requestWholeDesktop(from: transport)
        apply([], creditFor: nil)
    }

    /// Asks the Mac for the whole desktop, not only what changed.
    ///
    /// Used whenever the desktop size was learned or changed after
    /// ServerInit. Nothing is published until every part of the desktop has
    /// been painted, and the library's own requests cannot be relied on for
    /// that: its one complete request carries ServerInit's size, which is
    /// empty when ServerInit left the size open, and every request after it
    /// asks only for changes (`ConnectionStateMachine.swift:200-224`).
    private func requestWholeDesktop(from transport: TransportSession) {
        Task(priority: .userInitiated) {
            try? await transport.requestFramebufferUpdate(incremental: false)
        }
    }

    private static func isAcceptableSize(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maximumDimension && height <= maximumDimension
            && width * height <= maximumPixelCount
    }

    /// Creates the framebuffer and its renderer. Returns false, having
    /// ended the attempt, if the size cannot be used.
    private func install(width: Int, height: Int) -> Bool {
        guard Self.isAcceptableSize(width: width, height: height) else {
            fail(.incompatible(detail: "The Mac reported a screen size this app cannot show."))
            return false
        }
        let framebuffer = Framebuffer(width: width, height: height, pixelFormat: Self.pixelFormat)
        picture.renderer = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: Self.pixelFormat)
        sizeChanged(width: width, height: height)
        return true
    }

    private func sizeChanged(width: Int, height: Int) {
        picture.width = width
        picture.height = height
        picture.unpainted = [CGRect(x: 0, y: 0, width: width, height: height)]
        lifecycle.withLockUnchecked { state in
            state.framebufferWidth = width
            state.framebufferHeight = height
        }
    }

    /// Keeps rectangles until the size is known. Returns false, having
    /// ended the attempt, if the Mac sends more than a bounded amount.
    private func hold(_ rects: [(FramebufferRect, Data)]) -> Bool {
        let bytes = rects.reduce(0) { $0 + FramebufferRect.wireSize + $1.1.count }
        guard picture.held.count + rects.count <= Self.maximumHeldRects,
              picture.heldBytes + bytes <= Self.maximumHeldBytes else {
            fail(.incompatible(detail: "The Mac sent a picture without saying how large its screen is."))
            return false
        }
        picture.held.append(contentsOf: rects)
        picture.heldBytes += bytes
        return true
    }

    private func returnCredit(for update: Update, to transport: TransportSession) {
        let viaEventStream = update.viaEventStream
        Task(priority: .userInitiated) {
            // A failure here means the connection is going away, which the
            // event stream reports.
            if viaEventStream {
                try? await transport.finishFramebufferUpdate()
            } else {
                try? await transport.finishDirectFramebufferUpdate()
            }
        }
    }

    /// Applies rectangles to the framebuffer in wire order, the way the
    /// library's own pipeline does (`StandardFramebufferPipeline.swift:469-495`):
    /// `applyBatch` without a snapshot, then the credit, then a display
    /// surface.
    private func apply(_ newRects: [(FramebufferRect, Data)], creditFor update: Update?) {
        guard let renderer = picture.renderer, let transport = picture.transport else { return }
        let started = Diagnostics.now()

        var rects = newRects
        if !picture.held.isEmpty {
            rects = picture.held + newRects
            picture.held = []
            picture.heldBytes = 0
        }
        // Only rectangles that belong to the picture or the pointer go to
        // `applyBatch`. The transport passes every other rectangle along
        // too, with an empty payload when it does not know the number
        // (`TransportSession.swift:3346-3369`), and `applyBatch` reports
        // one it has no case for as a rectangle it failed to apply
        // (`FramebufferRenderer.swift:214-226`). Those it does know are
        // ignored there anyway (`FramebufferRenderer.swift:202-212`), so
        // leaving them all out changes nothing in the picture, and keeps a
        // piece of metadata this version does not know from ending the
        // session below.
        rects.removeAll { !Self.belongsToPicture($0.0) }

        // `applyBatch` resizes the framebuffer itself when it meets a size
        // change; the size is checked first because it sizes an allocation.
        for (rect, _) in rects where rect.isSuccessfulDesktopResize {
            guard Self.isAcceptableSize(width: Int(rect.width), height: Int(rect.height)) else {
                fail(.incompatible(detail: "The Mac reported a screen size this app cannot show."))
                return
            }
        }

        let result = renderer.applyBatch(rects, snapshot: false)
        if let update { returnCredit(for: update, to: transport) }

        // These encodings carry state from one rectangle to the next, so one
        // that could not be decoded leaves the picture wrong from here on.
        // The attempt ends with a reason the session does not retry: the
        // stream is encrypted and checked, so this is not line noise, and
        // signing in again by itself would most likely meet it again.
        guard result.issues.isEmpty else {
            fail(.incompatible(detail: "A screen update could not be decoded."))
            return
        }

        var changed = false
        var resized = false
        for (rect, payload) in rects {
            if rect.isSuccessfulDesktopResize {
                // An announcement that repeats the current size leaves the
                // framebuffer as it is. A new size reallocates it: what it
                // holds is then not the Mac's desktop until the Mac has
                // painted all of it again.
                let width = Int(rect.width), height = Int(rect.height)
                guard width != picture.width || height != picture.height else { continue }
                sizeChanged(width: width, height: height)
                changed = true
                resized = true
            } else if Self.establishesPixels(rect, payload) {
                paint(rect)
                changed = true
            } else if Self.changesPicture(rect, payload) {
                changed = true
            }
        }
        if resized {
            if picture.changeDriven {
                // On the adaptive quality the same call only renews the
                // Mac's change subscription (`TransportSession.swift:1806-1813`),
                // so a complete picture at the new size cannot be asked for
                // and publishing would stop for as long as any part of the
                // desktop stayed unchanged. The attempt ends as a dropped
                // connection instead; a new one starts with a whole picture.
                fail(.connectionLost(detail: "The Mac's screen size changed."))
                return
            }
            // Ask for the whole desktop at the new size, so the repaint does
            // not depend on the Mac sending one unprompted.
            requestWholeDesktop(from: transport)
        }

        if let cursor = result.cursorUpdate {
            let image: RemoteCursorImage?
            switch cursor {
            case .shape(let shape):
                image = RemoteCursorImage(image: shape.image, hotspot: CGPoint(x: shape.hotspotX, y: shape.hotspotY))
            case .hidden:
                image = nil
            }
            deliver { events, _ in events.engineDidUpdateCursor(image) }
        }

        if changed {
            picture.needsPublish = true
            picture.newestChangeAt = Diagnostics.now()
        }
        publishIfNeeded()
        if update != nil { Diagnostics.shared.record(.decodeAndApply, from: started) }
    }

    /// Whether `applyBatch` has work to do for a rectangle: picture data, a
    /// size change, or a pointer shape (`FramebufferRenderer.swift:158-200`).
    /// Picture data in an encoding it cannot decode is kept, so that it is
    /// still reported and ends the session.
    private static func belongsToPicture(_ rect: FramebufferRect) -> Bool {
        if rect.encoding.isFramebufferContent || rect.isSuccessfulDesktopResize { return true }
        switch rect.encoding {
        case .cursor, .xCursor, .unknown(1104):
            return true
        default:
            return false
        }
    }

    /// Whether a rectangle fills its area with pixels from the Mac. The same
    /// rule as the library's viewer (`VNCSession.swift:282-294`): the plain
    /// encodings always do; an adaptive DCT record only when it is a
    /// complete tile (type 0).
    private static func establishesPixels(_ rect: FramebufferRect, _ payload: Data) -> Bool {
        switch rect.encoding {
        case .raw, .zlib, .zrle, .tight:
            true
        case .appleMultiVariantScreenshare:
            payload.count >= 5 && payload[payload.startIndex + 4] == 0
        default:
            false
        }
    }

    /// Whether a rectangle changes the picture at all
    /// (`VNCSession.swift:198-217`).
    private static func changesPicture(_ rect: FramebufferRect, _ payload: Data) -> Bool {
        switch rect.encoding {
        case .raw, .zlib, .zrle, .tight, .copyRect:
            true
        case .appleMultiVariantScreenshare:
            payload.count >= 5 && (payload[payload.startIndex + 4] == 0 || payload[payload.startIndex + 4] == 1)
        default:
            false
        }
    }

    /// Removes a painted rectangle from the list of areas still unpainted.
    private func paint(_ rect: FramebufferRect) {
        guard !picture.unpainted.isEmpty else { return }
        let painted = CGRect(x: Int(rect.x), y: Int(rect.y), width: Int(rect.width), height: Int(rect.height))
        picture.unpainted = picture.unpainted.flatMap { Self.subtract(painted, from: $0) }
    }

    /// `source` with `painted` cut out, as up to four rectangles. All
    /// coordinates are whole pixels, so the arithmetic is exact.
    private static func subtract(_ painted: CGRect, from source: CGRect) -> [CGRect] {
        let overlap = source.intersection(painted)
        guard !overlap.isNull, !overlap.isEmpty else { return [source] }
        var rest: [CGRect] = []
        if source.minY < overlap.minY {
            rest.append(CGRect(x: source.minX, y: source.minY, width: source.width, height: overlap.minY - source.minY))
        }
        if overlap.maxY < source.maxY {
            rest.append(CGRect(x: source.minX, y: overlap.maxY, width: source.width, height: source.maxY - overlap.maxY))
        }
        if source.minX < overlap.minX {
            rest.append(CGRect(x: source.minX, y: overlap.minY, width: overlap.minX - source.minX, height: overlap.height))
        }
        if overlap.maxX < source.maxX {
            rest.append(CGRect(x: overlap.maxX, y: overlap.minY, width: source.maxX - overlap.maxX, height: overlap.height))
        }
        return rest
    }

    /// Copies what changed into a display surface and hands it to the
    /// renderer.
    ///
    /// Nothing is published until the Mac has painted the whole desktop at
    /// its current size: a partly painted framebuffer is not the Mac's
    /// desktop, and the session accepts input as soon as a picture arrives.
    ///
    /// Surfaces: the library's renderer keeps a pool of at most four
    /// (`FramebufferSurfacePool.swift:284`) and fills the idle one that
    /// needs the least copying (`FramebufferSurfacePool.swift:504-540`). A
    /// surface is idle when it is not in the list passed here and the system
    /// does not report it in use. The list passed is every surface the
    /// mailbox reserves now (on screen, or waiting) plus every surface it
    /// reserved at the previous fill. The renderer only ever reads the
    /// surface it has taken from the mailbox, takes a new one only after its
    /// previous frame has left the GPU, and can take at most what was
    /// published since the previous fill; so any surface it may still be
    /// reading is in one of those two sets. They hold at most three
    /// surfaces between them, which always leaves the pool one to fill.
    private func publishIfNeeded() {
        guard picture.needsPublish, picture.unpainted.isEmpty, let renderer = picture.renderer else { return }
        guard let frames = lifecycle.withLockUnchecked({ $0.ended ? nil : $0.frames }) else { return }

        let reserved = frames.reservedOwners.compactMap { $0 as? FramebufferPresentationSurface }
        let surface: FramebufferPresentationSurface
        switch renderer.syncPresentationSurfaceResult(excluding: reserved + picture.previouslyReserved) {
        case .synced(let filled):
            surface = filled
        case .allSlotsBusy:
            // Every surface is still being read. Tried again shortly, a
            // bounded number of times.
            schedulePublishRetry()
            return
        case .resourceUnavailable:
            // A surface could not be allocated or locked
            // (`FramebufferSurfacePool.swift:370-414`). Waiting does not
            // change that, and a session that goes on taking input while
            // its picture no longer updates must not be left running.
            fail(.incompatible(detail: "This device could not create a display surface."))
            return
        }
        picture.previouslyReserved = reserved
        guard let ioSurface = surface.ioSurface else {
            fail(.incompatible(detail: "This device could not create a display surface."))
            return
        }
        picture.needsPublish = false
        picture.publishRetries = 0
        picture.hasPublished = true
        let appliedAt = picture.newestChangeAt
        deliver { _, frames in
            frames.publish(FrameMailbox.Frame(surface: ioSurface as IOSurface, width: surface.width,
                                              height: surface.height, owner: surface, appliedAt: appliedAt))
        }
    }

    /// When the tries run out the attempt ends: changes that cannot be
    /// shown would otherwise leave an old picture on screen, or none, with
    /// the session still accepting input.
    private func schedulePublishRetry() {
        guard !picture.publishRetryPending else { return }
        guard picture.publishRetries < Self.maximumPublishRetries else {
            fail(.incompatible(detail: "This device could not show the Mac's screen."))
            return
        }
        picture.publishRetryPending = true
        picture.publishRetries += 1
        decodeQueue.asyncAfter(deadline: .now() + Self.publishRetryDelay) { [self] in
            picture.publishRetryPending = false
            guard !isEnded else { return }
            publishIfNeeded()
        }
    }

    /// Ends the attempt from the decode queue and stops further work here.
    private func fail(_ reason: EngineEndReason) {
        picture.transport = nil
        picture.renderer = nil
        end(reason)
    }

    // MARK: Input

    private struct InputBounds {
        let width: Int
        let height: Int

        func x(_ value: Int) -> UInt16 { Self.clamp(value, limit: width) }
        func y(_ value: Int) -> UInt16 { Self.clamp(value, limit: height) }

        private static func clamp(_ value: Int, limit: Int) -> UInt16 {
            let upper = limit > 0 ? limit - 1 : Int(UInt16.max)
            return UInt16(clamping: min(max(value, 0), upper))
        }
    }

    /// Turns MiniBeach's scroll distances into the fields of the Mac's
    /// scroll message, the way the library's viewer does for a finger
    /// scroll: whole points with the fraction carried to the next sample
    /// (`TouchInputHandler.swift:331-361`), and whole wheel units of ten
    /// points with the remainder carried (`TouchInputHandler.swift:423-449`,
    /// `TouchInputHandler.swift:259`).
    private struct ScrollAccumulator {
        private var pointRemainderX = 0.0
        private var pointRemainderY = 0.0
        private var wheelRemainderX: Int64 = 0
        private var wheelRemainderY: Int64 = 0

        static let pointsPerWheelUnit: Int64 = 10

        mutating func reset() {
            self = ScrollAccumulator()
        }

        mutating func points(deltaX: Double, deltaY: Double) -> (x: Int32, y: Int32) {
            guard deltaX.isFinite, deltaY.isFinite else { return (0, 0) }
            pointRemainderX += deltaX
            pointRemainderY += deltaY
            return (Self.wholePoints(&pointRemainderX), Self.wholePoints(&pointRemainderY))
        }

        mutating func wheelUnits(pointX: Int32, pointY: Int32) -> (x: Int16, y: Int16) {
            wheelRemainderX += Int64(pointX)
            wheelRemainderY += Int64(pointY)
            return (Self.wholeUnits(&wheelRemainderX), Self.wholeUnits(&wheelRemainderY))
        }

        private static func wholePoints(_ remainder: inout Double) -> Int32 {
            if remainder >= Double(Int32.max) {
                remainder = 0
                return Int32.max
            }
            if remainder <= Double(Int32.min) {
                remainder = 0
                return Int32.min
            }
            let whole = Int32(remainder.rounded(.towardZero))
            remainder -= Double(whole)
            return whole
        }

        private static func wholeUnits(_ remainder: inout Int64) -> Int16 {
            let units = remainder / pointsPerWheelUnit
            let clamped = Int16(clamping: units)
            remainder = Int64(clamped) == units ? remainder - units * pointsPerWheelUnit : 0
            return clamped
        }
    }

    /// The only consumer of the attempt's input queue. It exists only once
    /// the security check has passed.
    ///
    /// Each wake-up drains the queue, writes what it got, and drains again
    /// until the queue is empty. While a write is in progress new events
    /// collect in the queue, where moves coalesce.
    ///
    /// When `stop()` finishes the wake stream the loop ends and one last
    /// drain writes what is still queued: the releases of held buttons and
    /// keys. When the attempt ends for any other reason the task is
    /// cancelled instead, and writes nothing more.
    private func runSender(transport: TransportSession, input: InputQueue) async {
        var scroll = ScrollAccumulator()
        for await _ in wake {
            await writeQueued(from: input, to: transport, scroll: &scroll)
        }
        if !Task.isCancelled {
            await writeQueued(from: input, to: transport, scroll: &scroll)
        }
    }

    private func writeQueued(from input: InputQueue, to transport: TransportSession,
                             scroll: inout ScrollAccumulator) async {
        while true {
            let batch = input.drain()
            guard !batch.events.isEmpty else { return }
            let bounds = lifecycle.withLockUnchecked {
                InputBounds(width: $0.framebufferWidth, height: $0.framebufferHeight)
            }
            let written = await write(batch.events, to: transport, bounds: bounds, scroll: &scroll)
            Diagnostics.shared.record(.enqueueToSend, from: batch.oldestEnqueuedAt)
            Diagnostics.shared.add(.inputEventsSent, written)
            // A failed write means the connection is going away. The rest
            // of the batch is dropped, never replayed.
            guard written == batch.events.count else { return }
        }
    }

    /// Writes a batch in order and returns how many events went out.
    ///
    /// Consecutive pointer and key events go out as one write. Button masks
    /// use the standard RFB bits (primary 1, middle 2, secondary 4), which
    /// are also the raw values of `PointerButtons`; the library swaps the
    /// middle and secondary bits itself for a Mac
    /// (`TransportSession.swift:1347-1356`). Once the stream is encrypted,
    /// the library encrypts every write, and sends keys and pointer events
    /// in the Mac's encrypted input form where the Mac accepts it
    /// (`TransportSession.swift:1280-1342`, `TransportSession.swift:2904-2913`).
    private func write(_ events: [RemoteInputEvent], to transport: TransportSession,
                       bounds: InputBounds, scroll: inout ScrollAccumulator) async -> Int {
        var written = 0
        var run: [ClientInputEvent] = []
        do {
            for event in events {
                switch event {
                case .pointerMove(let x, let y, let buttons), .buttonChange(let x, let y, let buttons):
                    run.append(.pointer(buttonMask: buttons.rawValue, x: bounds.x(x), y: bounds.y(y)))
                case .key(let keysym, let down):
                    run.append(.key(downFlag: down, key: keysym))
                case .scroll(let x, let y, let deltaX, let deltaY, let phase, _):
                    // What was queued before the scroll goes out first. The
                    // Mac's scroll message has no button field; held buttons
                    // are whatever the last pointer event said.
                    if !run.isEmpty {
                        try await transport.sendInputEvents(run)
                        written += run.count
                        run.removeAll(keepingCapacity: true)
                    }
                    try await writeScroll(x: bounds.x(x), y: bounds.y(y), deltaX: deltaX, deltaY: deltaY,
                                          phase: phase, to: transport, scroll: &scroll)
                    written += 1
                }
            }
            if !run.isEmpty {
                try await transport.sendInputEvents(run)
                written += run.count
            }
        } catch {
            // The event stream reports the loss of the connection.
        }
        return written
    }

    /// One scroll event as the Mac's precise scroll message.
    ///
    /// Direction: MiniBeach's distances are positive when the content moves
    /// right and down with the fingers. The library's viewer passes a finger
    /// pan's translation to the Mac with the same signs
    /// (`RemoteInteractionView.swift:3621-3633`) and marks the event as
    /// natural scrolling (`TouchInputHandler.swift:237-248`), so no sign is
    /// changed here. That is read from the source; it has not been checked
    /// against a Mac.
    ///
    /// A gesture is wrapped the way the viewer wraps it: a gesture-began
    /// message before the first sample and a gesture-ended message after the
    /// last (`RemoteInteractionView.swift:2688-2697`,
    /// `RemoteInteractionView.swift:2779-2790`). The viewer also moves the
    /// pointer to the scroll position first; that is not done here, because
    /// the pointer is already where MiniBeach's trackpad left it.
    private func writeScroll(x: UInt16, y: UInt16, deltaX: Double, deltaY: Double, phase: ScrollPhase,
                             to transport: TransportSession, scroll: inout ScrollAccumulator) async throws {
        switch phase {
        case .began:
            scroll.reset()
            try await transport.sendGestureEvent(AppleGestureEvent(kind: .began, x: x, y: y))
            let points = scroll.points(deltaX: deltaX, deltaY: deltaY)
            try await transport.sendScrollEvent(Self.scrollSample(points, phase: .began, x: x, y: y, scroll: &scroll))

        case .changed:
            let points = scroll.points(deltaX: deltaX, deltaY: deltaY)
            // Less than a whole point so far: carried to the next sample.
            guard points.x != 0 || points.y != 0 else { return }
            try await transport.sendScrollEvent(Self.scrollSample(points, phase: .changed, x: x, y: y, scroll: &scroll))

        case .ended:
            let points = scroll.points(deltaX: deltaX, deltaY: deltaY)
            if points.x != 0 || points.y != 0 {
                try await transport.sendScrollEvent(
                    Self.scrollSample(points, phase: .changed, x: x, y: y, scroll: &scroll))
            }
            try await transport.sendScrollEvent(Self.scrollSample((0, 0), phase: .ended, x: x, y: y, scroll: &scroll))
            try await transport.sendGestureEvent(AppleGestureEvent(kind: .ended, x: x, y: y))
            scroll.reset()
        }
    }

    private static func scrollSample(_ points: (x: Int32, y: Int32), phase: AppleScrollEvent.Phase,
                                     x: UInt16, y: UInt16, scroll: inout ScrollAccumulator) -> AppleScrollEvent {
        let wheel = scroll.wheelUnits(pointX: points.x, pointY: points.y)
        return AppleScrollEvent(
            deltaX: wheel.x,
            deltaY: wheel.y,
            fixedDeltaX: fixedPoint(points.x),
            fixedDeltaY: fixedPoint(points.y),
            pointDeltaX: points.x,
            pointDeltaY: points.y,
            scrollPhase: phase,
            momentumPhase: .none,
            flags: [.continuous, .directionInvertedFromDevice],
            x: x,
            y: y)
    }

    /// Points as signed 16.16 wheel units (`TouchInputHandler.swift:261-264`).
    private static func fixedPoint(_ points: Int32) -> Int32 {
        Int32(clamping: Int64(points) * 65_536 / ScrollAccumulator.pointsPerWheelUnit)
    }

    // MARK: Errors

    /// Turns a failure into the reason the session is told.
    ///
    /// The library reports every sign-in problem as `authenticationFailed`
    /// with a sentence, so the sentences of the type 36 path are matched
    /// exactly, as they are written at the pinned version. Only the two
    /// that mean a wrong name or password send the user back to the
    /// credential sheet; anything unrecognised is treated as a Mac this app
    /// cannot work with, which is never retried. No text from the library
    /// or from the Mac is passed on to the user.
    private static func endReason(for error: Error, stage: Stage, transportFailure: String?) -> EngineEndReason {
        if let failure = error as? NetworkConnectFailure {
            switch failure {
            case .localNetworkDenied: return .localNetworkDenied
            case .closedLocally: return .stopped
            case .timedOut, .refused, .nameNotFound, .noRoute, .other: return .unreachable(detail: failure.summary)
            }
        }
        if error is CancellationError {
            // Only `stop()` cancels the connect.
            return .stopped
        }
        guard let error = error as? VNCProtocolError else {
            return interrupted(stage: stage, detail: transportFailure ?? "The connection failed.")
        }
        switch error {
        case .authenticationFailed(let reason):
            switch reason {
            case "Incorrect user name or password",          // AppleSRPAuthenticator.swift:72
                 "The server rejected the user name":        // AppleSRPAuthenticator.swift:49
                return .authenticationFailed
            case "Apple SRP: server proof did not match":    // AppleSRPAuthenticator.swift:76
                return .serverNotAuthenticated
            case "The server does not offer the requested security method",   // ConnectionStateMachine.swift:125
                 "Server offered no security types",                           // ConnectionStateMachine.swift:116
                 "The server selected a security method that violates the configured policy":   // :153
                return .incompatible(detail: "This Mac does not offer the sign-in method MiniBeach requires.")
            default:
                if reason.hasPrefix("Authentication failed (result=") {      // TransportSession.swift:2345
                    return .incompatible(detail: "The Mac refused the sign-in after checking the password.")
                }
                if reason.hasPrefix("Apple SRP") {
                    return .incompatible(detail: "The Mac's sign-in exchange was not valid.")
                }
                return .incompatible(detail: "The Mac refused the connection before sign-in.")
            }

        case .connectionClosed:
            switch stage {
            case .idle, .awaitingCredentials, .opening:
                return .unreachable(detail: "The connection closed before it opened.")
            case .signingIn:
                // Not `.unreachable`: the Mac answered and then hung up, and
                // repeating the sign-in automatically would be wrong.
                return .incompatible(detail: "The Mac closed the connection during sign-in.")
            case .established:
                return .connectionLost(detail: "The Mac closed the connection.")
            }

        case .timeout:
            return interrupted(stage: stage, detail: "The Mac stopped responding.")

        case .ioError:
            // The library uses this one case both for a failure of the
            // connection and for its own cipher and key errors: a record
            // that fails its check (`AppleComCryptionChannel.swift:287`), a
            // session key that cannot be unwrapped (`AESCBCChannel.swift:208`),
            // the sign-in arithmetic (`AppleSRPClient.swift:162`, `:195`).
            // The byte stream records a summary for every failure of the
            // connection itself, so when it has none the error came from the
            // library. That is not a dropped connection, and it is reported
            // with a reason the session does not retry.
            guard let transportFailure else {
                return .incompatible(detail: stage == .established
                    ? "The encrypted screen sharing stream could not be read."
                    : "Sign-in or encryption could not be set up with the Mac.")
            }
            return interrupted(stage: stage, detail: transportFailure)

        case .protocolViolation, .unexpectedMessage, .unsupportedVersion, .unsupportedEncoding:
            // A protocol problem at any point, including after sign-in. It is
            // not a dropped connection, and is not retried automatically.
            return .incompatible(detail: stage == .established
                ? "The screen sharing stream could not be read."
                : "The Mac's Screen Sharing reply was not understood.")
        }
    }

    /// A transport failure, named by when it happened.
    ///
    /// The session retries `.unreachable` and `.connectionLost` by itself
    /// while it is reconnecting, signing in again with the credentials it
    /// holds. A connection that failed part-way through sign-in is therefore
    /// neither: the Mac had answered, and what it made of the interrupted
    /// sign-in is not known, so it is not repeated without the user.
    private static func interrupted(stage: Stage, detail: String) -> EngineEndReason {
        switch stage {
        case .idle, .awaitingCredentials, .opening: .unreachable(detail: detail)
        case .signingIn: .incompatible(detail: detail)
        case .established: .connectionLost(detail: detail)
        }
    }
}
