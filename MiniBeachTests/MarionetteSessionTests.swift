import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import RemoteDesktopCore
import Testing
@testable import MiniBeach

/// The engine from the moment the library hands it a session, with a
/// stand-in for the library's back end (`FakeLibraryBackend`) and for its
/// session (`FakeLibrarySession`). No network is used except in the one test
/// that says so, which talks to a loopback listener of its own.
///
/// This is where typing and dragging are checked against the adapter
/// offline: MiniBeach's input events go into the engine's queue, and what
/// the engine hands the library is compared event by event. That shows what
/// the adapter emits. It does not show that an app on a Mac received it.
struct MarionetteSessionTests {
    private static let madeUp = MacCredentials(username: "example-user", password: "example-password")
    private static let main = DisplayID(7)

    private struct Rig {
        let engine: MarionetteEngine
        let sink: RecordingSink
        let frames: MiniBeach.FrameMailbox
        let input: InputQueue
        let session: FakeLibrarySession
    }

    private static func session(isEncrypted: Bool = true, isServerAuthenticated: Bool = true) -> FakeLibrarySession {
        FakeLibrarySession(isEncrypted: isEncrypted, isServerAuthenticated: isServerAuthenticated,
                           displays: [FakeLibrarySession.display(7, width: 640, height: 360)])
    }

    /// Starts an engine whose back end returns `session` at once.
    private static func start(_ session: FakeLibrarySession, target: EngineTarget? = nil) -> Rig {
        let engine = MarionetteEngine(backend: FakeLibraryBackend { _ in session })
        let sink = RecordingSink(credentials: madeUp)
        let frames = MiniBeach.FrameMailbox(onFirstFrame: { sink.note("picture") })
        let input = InputQueue()
        engine.start(target: target ?? EngineTarget(host: "offline.invalid", port: 59999), events: sink, frames: frames, input: input)
        return Rig(engine: engine, sink: sink, frames: frames, input: input, session: session)
    }

    private static func established(_ rig: Rig) async -> Bool {
        await eventually { rig.sink.phases.contains(.waitingForFirstFrame) }
    }

    private static func pointer(_ x: Double, _ y: Double, _ buttons: RemoteDesktopCore.PointerButtons,
                                display: DisplayID = main, generation: UInt64 = 1) -> InputEvent {
        .pointer(PointerEvent(display: display, position: PixelPoint(x: x, y: y), buttons: buttons, layoutGeneration: generation))
    }

    private static func key(_ key: KeyCode, _ characters: String, _ phase: KeyEvent.Phase) -> InputEvent {
        .key(KeyEvent(key: key, characters: characters, charactersIgnoringModifiers: characters, phase: phase))
    }

    // MARK: What the library is asked for

    @Test func theLibraryIsToldToRefuseAnythingLessThanAVerifiedEncryptedSession() async {
        let seen = TestBox<ConnectionRequest?>(nil)
        let backend = FakeLibraryBackend { (request: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
            seen.value = request
            throw ConnectionFailure.cancelled
        }
        let sink = RecordingSink(credentials: Self.madeUp)
        MarionetteEngine(backend: backend).start(target: EngineTarget(host: "  offline.invalid ", port: 59999), events: sink,
                                                 frames: MiniBeach.FrameMailbox(), input: InputQueue())
        #expect(await eventually { !sink.ends.isEmpty })
        guard let request = seen.value else {
            Issue.record("the back end was never asked to connect")
            return
        }
        let options = request.options
        #expect(options.requiresServerAuthentication)
        #expect(options.requiresEncryption)
        #expect(options.mode == .require(.standard))
        #expect(options.displays == .physical(.all))
        #expect(options.quality == .full)
        #expect(options.controlMode == .control)
        #expect(options.wantsAudio == false)
        #expect(options.wantsClipboard == false)
        #expect(options.wantsHDR == false)
        #expect(options.clientName == "MiniBeach")
        // Saying "tunnel" would switch the library's encryption check off,
        // and datagrams would let it choose its UDP mode.
        #expect(request.transport.isTunnelled == false)
        #expect(request.transport.supportsDatagrams == false)
        #expect(request.transport.peer == Endpoint(host: "offline.invalid", port: 59999))
    }

    /// Quality follows the target. Encryption does not: this engine asks
    /// the library to require it whatever the target says, and so does
    /// proving the Mac.
    @Test func qualityFollowsTheTargetAndEncryptionIsRequiredWhateverItSays() async {
        let seen = TestBox<SessionOptions?>(nil)
        let backend = FakeLibraryBackend { (request: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
            seen.value = request.options
            throw ConnectionFailure.cancelled
        }
        var target = EngineTarget(host: "offline.invalid", port: 59999)
        target.quality = .adaptive
        target.allowsUnencryptedStream = true
        let sink = RecordingSink(credentials: Self.madeUp)
        MarionetteEngine(backend: backend).start(target: target, events: sink, frames: MiniBeach.FrameMailbox(), input: InputQueue())
        #expect(await eventually { !sink.ends.isEmpty })
        #expect(seen.value?.quality == .adaptive)
        #expect(seen.value?.requiresEncryption == true)
        #expect(seen.value?.requiresServerAuthentication == true)
    }

    // MARK: The security check on what the library returns

    @Test func aSessionWhoseMacWasNotVerifiedIsClosedAndNothingIsShownOrSent() async {
        let session = Self.session(isServerAuthenticated: false)
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        rig.input.enqueue(.buttonChange(x: 1, y: 1, buttons: .primary))
        rig.engine.inputAvailable()
        #expect(await eventually { !rig.sink.ends.isEmpty })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.sink.ends == [.serverNotAuthenticated])
        #expect(rig.sink.log == ["phase:connecting", "phase:connecting", "end"])
        #expect(rig.frames.takeLatest() == nil)
        #expect(session.sent.isEmpty)
        #expect(session.calls == ["disconnect"])
    }

    @Test func aSessionThatIsNotEncryptedIsClosedAndNothingIsShownOrSent() async {
        let session = Self.session(isEncrypted: false)
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        rig.input.enqueue(.key(keysym: Keysym.return, down: true))
        rig.engine.inputAvailable()
        #expect(await eventually { !rig.sink.ends.isEmpty })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.sink.ends == [.streamNotEncrypted])
        #expect(rig.sink.protections.isEmpty)
        #expect(rig.frames.takeLatest() == nil)
        #expect(session.sent.isEmpty)
        #expect(session.calls == ["disconnect"])
    }

    /// The target's flag for an unencrypted stream opens nothing in this
    /// engine: a session that is not encrypted is closed all the same.
    @Test func anUnencryptedSessionIsClosedEvenWhenTheTargetSaysItIsAllowed() async {
        let session = Self.session(isEncrypted: false)
        session.publishPicture(on: Self.main)
        var target = EngineTarget(host: "offline.invalid", port: 59999)
        target.allowsUnencryptedStream = true
        let rig = Self.start(session, target: target)
        rig.input.enqueue(.key(keysym: Keysym.return, down: true))
        rig.engine.inputAvailable()
        #expect(await eventually { !rig.sink.ends.isEmpty })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.sink.ends == [.streamNotEncrypted])
        #expect(rig.sink.protections.isEmpty)
        #expect(!rig.sink.phases.contains(.waitingForFirstFrame))
        #expect(rig.frames.takeLatest() == nil)
        #expect(session.sent.isEmpty)
        #expect(session.calls == ["disconnect"])
    }

    // MARK: Pictures

    @Test func aVerifiedSessionReportsItsProtectionBeforeItsFirstPicture() async throws {
        let session = Self.session()
        let surface = try #require(session.publishPicture(on: Self.main))
        let rig = Self.start(session)
        #expect(await eventually { rig.sink.log.contains("picture") })
        #expect(rig.sink.log == ["phase:connecting", "phase:connecting", "protection", "phase:waitingForFirstFrame", "picture"])
        #expect(rig.sink.protections == [.encryptedByProtocol(detail: "AES-128 records, Mac verified by SRP")])

        // The picture is the library's own surface, not a copy, and the
        // frame's owner is the library's buffer, which keeps it reserved.
        let taken = try #require(rig.frames.takeLatest())
        #expect(taken.frame.width == 640)
        #expect(taken.frame.height == 360)
        #expect(IOSurfaceGetID(taken.frame.surface) == surface)
        #expect(taken.frame.owner is CVReadOnlyPixelBuffer)
        #expect(rig.sink.ends.isEmpty)
        rig.engine.stop()
    }

    @Test func eachNewPictureReplacesTheOneWaiting() async throws {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await eventually { rig.frames.hasPendingFrame })
        let first = try #require(rig.frames.takeLatest())
        let second = try #require(session.publishPicture(on: Self.main))
        #expect(second != IOSurfaceGetID(first.frame.surface))
        #expect(await eventually { rig.frames.hasPendingFrame })
        #expect(IOSurfaceGetID(try #require(rig.frames.takeLatest()).frame.surface) == second)
        rig.engine.stop()
    }

    @Test func whenAnotherDisplayBecomesTheMainOneItsPictureAndInputFollow() async throws {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await eventually { rig.frames.hasPendingFrame })
        _ = rig.frames.takeLatest()

        // The Mac's layout changes: another display is now listed first.
        let other = DisplayID(9)
        session.setLayout([FakeLibrarySession.display(9, width: 800, height: 600, scale: 1)])
        session.publishPicture(on: other)
        #expect(await eventually { rig.frames.takeLatest()?.frame.width == 800 })

        rig.input.enqueue(.pointerMove(x: 5000, y: 20, buttons: []))
        rig.engine.inputAvailable()
        #expect(await eventually { !session.sent.isEmpty })
        // Aimed at the new display, in the new layout, kept on its 800 pixels.
        #expect(session.sent == [Self.pointer(799, 20, [], display: other, generation: 2)])
        #expect(rig.sink.ends.isEmpty)
        rig.engine.stop()
    }

    @Test func aChangeOfScreenSizeIsFollowedByPictureAndInput() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await eventually { rig.frames.hasPendingFrame })
        _ = rig.frames.takeLatest()

        // The same display at another resolution: a new layout generation.
        session.setLayout([FakeLibrarySession.display(7, width: 800, height: 600)])
        session.publishPicture(on: Self.main)
        #expect(await eventually { rig.frames.takeLatest()?.frame.height == 600 })
        rig.input.enqueue(.pointerMove(x: 700, y: 590, buttons: []))
        rig.engine.inputAvailable()
        #expect(await eventually { !session.sent.isEmpty })
        #expect(session.sent == [Self.pointer(700, 590, [], generation: 2)])
        rig.engine.stop()
    }

    // MARK: Time limits

    /// A back end that opens the connection and then never finishes, like a
    /// Mac that accepts the connection and says nothing. The listener is the
    /// test's own.
    @Test func aSignInThatDoesNotFinishInTimeIsEndedAndNotRetried() async throws {
        let peer = try LoopbackPeer(.silent)
        let port = try await peer.start()
        defer { peer.stop() }
        let backend = FakeLibraryBackend { (request: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
            do {
                let stream = try await request.transport.openStream(port: request.transport.peer.port)
                // Waits for bytes that never come, until the stream is closed.
                _ = try await stream.read(upTo: 16)
            } catch {}
            throw ConnectionFailure.cancelled
        }
        let sink = RecordingSink(credentials: Self.madeUp)
        let engine = MarionetteEngine(backend: backend, signInLimit: .milliseconds(300))
        engine.start(target: EngineTarget(host: "127.0.0.1", port: Int(port)), events: sink,
                     frames: MiniBeach.FrameMailbox(), input: InputQueue())
        #expect(await eventually { !sink.ends.isEmpty })
        #expect(sink.ends == [.incompatible(detail: "The Mac did not finish signing in in time.")])
        // The connection is closed, and the back end's late failure changes nothing.
        #expect(await eventually { peer.clientClosures == 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(sink.ends.count == 1)
        #expect(peer.received.isEmpty)
    }

    @Test func aSessionWithNoPictureIsEndedAndNotRetried() async {
        let session = Self.session()
        let engine = MarionetteEngine(backend: FakeLibraryBackend { _ in session }, firstPictureLimit: .milliseconds(300))
        let sink = RecordingSink(credentials: Self.madeUp)
        engine.start(target: EngineTarget(host: "offline.invalid", port: 59999), events: sink,
                     frames: MiniBeach.FrameMailbox(), input: InputQueue())
        #expect(await eventually { !sink.ends.isEmpty })
        #expect(sink.ends == [.incompatible(detail: "The Mac signed in but its screen did not arrive.")])
        #expect(await eventually { session.calls == ["disconnect"] })
    }

    @Test func theTimeLimitsDoNothingOnceTheirStepIsDone() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let engine = MarionetteEngine(backend: FakeLibraryBackend { _ in session },
                                      signInLimit: .milliseconds(100), firstPictureLimit: .milliseconds(100))
        let sink = RecordingSink(credentials: Self.madeUp)
        let frames = MiniBeach.FrameMailbox()
        engine.start(target: EngineTarget(host: "offline.invalid", port: 59999), events: sink, frames: frames, input: InputQueue())
        #expect(await eventually { frames.hasPendingFrame })
        try? await Task.sleep(for: .milliseconds(400))
        #expect(sink.ends.isEmpty)
        engine.stop()
    }

    // MARK: Input

    /// A click, a short text and a window drag, as the input layer queues
    /// them, compared with what the engine hands the library.
    @Test func clickingTypingAndDraggingReachTheLibraryInOrder() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await Self.established(rig))

        var queued: [RemoteInputEvent] = [
            .pointerMove(x: 300, y: 200, buttons: []),
            .buttonChange(x: 300, y: 200, buttons: .primary),
            .buttonChange(x: 300, y: 200, buttons: []),
        ]
        for scalar in "Hi!".unicodeScalars {
            let keysym = Keysym.forCharacter(scalar)!
            queued += [.key(keysym: keysym, down: true), .key(keysym: keysym, down: false)]
        }
        queued += [
            .pointerMove(x: 320, y: 12, buttons: []),
            .buttonChange(x: 320, y: 12, buttons: .primary),
            .pointerMove(x: 500, y: 150, buttons: .primary),
            .buttonChange(x: 500, y: 150, buttons: []),
        ]
        // One at a time, as touches arrive, so nothing is merged in the queue.
        var expectedCount = 0
        for event in queued {
            rig.input.enqueue(event)
            rig.engine.inputAvailable()
            expectedCount += 1
            let count = expectedCount
            #expect(await eventually { session.sent.count == count })
        }
        #expect(session.sent == [
            Self.pointer(300, 200, []),
            Self.pointer(300, 200, .primary),
            Self.pointer(300, 200, []),
            Self.key(.h, "H", .down), Self.key(.h, "H", .up),
            Self.key(.i, "i", .down), Self.key(.i, "i", .up),
            Self.key(.digit1, "!", .down), Self.key(.digit1, "!", .up),
            Self.pointer(320, 12, []),
            Self.pointer(320, 12, .primary),
            Self.pointer(500, 150, .primary),
            Self.pointer(500, 150, []),
        ])
        rig.engine.stop()
    }

    @Test func aBatchQueuedWhileTheSenderIsBusyGoesOutInOrder() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await Self.established(rig))
        // Everything queued before one wake-up; the two moves with the same
        // buttons merge in MiniBeach's queue, nothing else does.
        rig.input.enqueue(.buttonChange(x: 10, y: 10, buttons: .primary))
        rig.input.enqueue(.pointerMove(x: 20, y: 20, buttons: .primary))
        rig.input.enqueue(.pointerMove(x: 30, y: 30, buttons: .primary))
        rig.input.enqueue(.key(keysym: Keysym.escape, down: true))
        rig.input.enqueue(.key(keysym: Keysym.escape, down: false))
        rig.input.enqueue(.buttonChange(x: 30, y: 30, buttons: []))
        rig.engine.inputAvailable()
        #expect(await eventually { session.sent.count == 5 })
        #expect(session.sent == [
            Self.pointer(10, 10, .primary),
            Self.pointer(30, 30, .primary),
            .key(KeyEvent(key: .escape, phase: .down)), .key(KeyEvent(key: .escape, phase: .up)),
            Self.pointer(30, 30, []),
        ])
        rig.engine.stop()
    }

    // MARK: Stopping and ending

    @Test func stopSendsTheQueuedReleasesThenClosesAndStaysSilent() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await eventually { rig.frames.hasPendingFrame })
        _ = rig.frames.takeLatest()
        rig.input.enqueue(.buttonChange(x: 10, y: 10, buttons: .primary))
        rig.engine.inputAvailable()
        #expect(await eventually { session.sent.count == 1 })

        // What the session does when it ends an attempt: queue the releases,
        // then stop, without another wake-up.
        rig.input.enqueue(.buttonChange(x: 10, y: 10, buttons: []))
        rig.input.enqueue(.key(keysym: Keysym.shiftLeft, down: false))
        let logBefore = rig.sink.log
        rig.engine.stop()
        rig.engine.stop()
        #expect(await eventually { session.calls.last == "disconnect" })
        #expect(session.calls == ["send", "send", "send", "disconnect"])
        #expect(Array(session.sent.dropFirst()) == [
            Self.pointer(10, 10, []),
            .key(KeyEvent(key: .leftShift, phase: .up)),
        ])

        // Nothing reaches the session's sink or mailbox afterwards.
        session.sendCursor(CursorState(position: PixelPoint(x: 3, y: 3)))
        rig.input.enqueue(.pointerMove(x: 1, y: 1, buttons: []))
        rig.engine.inputAvailable()
        rig.engine.requestFullRefresh()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(rig.sink.log == logBefore)
        #expect(rig.sink.ends.isEmpty)
        #expect(!rig.frames.hasPendingFrame)
        #expect(session.calls == ["send", "send", "send", "disconnect"])
    }

    @Test func aDroppedConnectionIsReportedOnceAsLost() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await Self.established(rig))
        rig.input.enqueue(.buttonChange(x: 10, y: 10, buttons: .primary))
        session.finish(.connectionLost(detail: "words from the library"))
        #expect(await eventually { !rig.sink.ends.isEmpty })
        #expect(rig.sink.ends == [.connectionLost(detail: "The Mac stopped responding.")])
        // A failed session is sent nothing more, and stopping it is silent.
        rig.engine.inputAvailable()
        rig.engine.stop()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.sink.ends.count == 1)
        #expect(session.sent.isEmpty)
    }

    @Test func aSessionTheMacClosesIsNotReportedAsLost() async {
        for reason in [RemoteDesktopCore.DisconnectReason.remoteClosed(detail: "words"), .protocolViolation(detail: "words")] {
            let session = Self.session()
            session.publishPicture(on: Self.main)
            let rig = Self.start(session)
            #expect(await Self.established(rig))
            session.finish(reason)
            #expect(await eventually { !rig.sink.ends.isEmpty })
            guard case .incompatible(let detail)? = rig.sink.ends.first else {
                Issue.record("expected a reason that is not retried, got \(rig.sink.ends)")
                continue
            }
            #expect(!detail.contains("words"))
        }
    }

    /// The library does not replay a session's end to a subscriber that
    /// comes late, so the engine has to read the reason from the session.
    @Test func aSessionThatEndedBeforeTheEngineSubscribedKeepsItsReason() async {
        let expected: [(RemoteDesktopCore.DisconnectReason, EngineEndReason)] = [
            (.remoteClosed(detail: "words"), .incompatible(detail: "The Mac closed the screen sharing session.")),
            (.protocolViolation(detail: "words"), .incompatible(detail: "The screen sharing stream could not be read.")),
            (.connectionLost(detail: "words"), .connectionLost(detail: "The Mac stopped responding.")),
        ]
        for (reason, end) in expected {
            let session = Self.session()
            session.publishPicture(on: Self.main)
            session.finish(reason)
            let rig = Self.start(session)
            #expect(await eventually { !rig.sink.ends.isEmpty })
            #expect(rig.sink.ends == [end])
            #expect(!rig.sink.log.contains("picture"))
            #expect(session.sent.isEmpty)
        }
    }

    @Test func aFullRefreshUsesTheLibrarysSuspendAndResume() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await Self.established(rig))
        rig.engine.requestFullRefresh()
        #expect(await eventually { session.calls == ["suspend", "resume"] })
        rig.engine.stop()
    }

    // MARK: Pointer shape and position

    @Test func theMacsPointerShapeAndItsOwnMovesAreForwarded() async {
        let session = FakeLibrarySession(displays: [FakeLibrarySession.display(7, width: 640, height: 360, x: 1000)])
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await Self.established(rig))

        // A shape, and a move made at the Mac to a place on this display.
        var state = CursorState(image: CursorImage(id: 11, pixelSize: PixelSize(width: 4, height: 4),
                                                   bgraPixels: Data(repeating: 0x80, count: 64),
                                                   hotspot: PixelPoint(x: 1, y: 1)),
                                position: PixelPoint(x: 1100, y: 50))
        state.remoteMoves = 1
        session.sendCursor(state)
        #expect(await eventually { rig.sink.pointerMoves.count == 1 })
        // Two display pixels per point: the shape and its hotspot are doubled.
        #expect(rig.sink.cursorShapes == [CGSize(width: 8, height: 8)])
        #expect(rig.sink.cursorHotspots == [CGPoint(x: 2, y: 2)])
        #expect(rig.sink.pointerMoves == [[100, 50]])

        // The same shape again is not forwarded twice; a move onto another
        // display is not reported.
        state.remoteMoves = 2
        state.position = PixelPoint(x: 10, y: 10)
        session.sendCursor(state)
        // Hidden: the app is told once.
        state.isVisible = false
        try? await Task.sleep(for: .milliseconds(100))
        session.sendCursor(state)
        #expect(await eventually { rig.sink.cursorShapes.count == 2 })
        #expect(rig.sink.cursorShapes.last == .some(nil))
        #expect(rig.sink.pointerMoves == [[100, 50]])
        rig.engine.stop()
    }

    @Test func aReportThatFollowsTheEnginesOwnMoveIsNotTakenForAMoveAtTheMac() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let rig = Self.start(session)
        #expect(await Self.established(rig))
        rig.input.enqueue(.pointerMove(x: 200, y: 100, buttons: []))
        rig.engine.inputAvailable()
        #expect(await eventually { session.sent.count == 1 })

        // The Mac reports a position the pointer has already left.
        var state = CursorState(position: PixelPoint(x: 150, y: 80))
        state.remoteMoves = 1
        session.sendCursor(state)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(rig.sink.pointerMoves.isEmpty)
        rig.engine.stop()
    }

    // MARK: One sign-in

    /// The shape of the real back end's loop after a refused sign-in
    /// (`AppleScreenSharingBackend.swift:124-207`), with no protocol in it:
    /// open a connection, ask for credentials, then go round again. The
    /// engine must let it open exactly one connection and answer exactly
    /// once. The listener is this test's own, on the loopback interface; the
    /// credentials are made up and are not written to it.
    @Test func aRefusedSignInIsNotFollowedByAnotherConnectionOrAnotherAnswer() async throws {
        let peer = try LoopbackPeer(.silent)
        let port = try await peer.start()
        defer { peer.stop() }
        let answers = TestBox<[PromptResponse]>([])

        let backend = FakeLibraryBackend { (request: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
            let transport = request.transport
            for attempt in 1...3 {
                let stream: any ByteStream
                do {
                    stream = try await transport.openStream(port: transport.peer.port)
                } catch is CancellationError {
                    throw ConnectionFailure.cancelled
                } catch {
                    throw ConnectionFailure.unreachable(host: "", detail: "")
                }
                let prompt = SessionPrompt.credentials(CredentialRequest(context: .remoteDesktop(host: transport.peer.host),
                                                                         attempt: attempt))
                let answer = await request.prompts.resolve(prompt)
                answers.update { $0.append(answer) }
                await stream.close()
                guard case .credentials = answer else { throw ConnectionFailure.cancelled }
                // "The Mac refused it."
            }
            throw ConnectionFailure.authenticationFailed(detail: nil)
        }

        let sink = RecordingSink(credentials: Self.madeUp)
        let engine = MarionetteEngine(backend: backend)
        engine.start(target: EngineTarget(host: "127.0.0.1", port: Int(port)), events: sink,
                     frames: MiniBeach.FrameMailbox(), input: InputQueue())
        #expect(await eventually { !sink.ends.isEmpty })
        try await Task.sleep(for: .milliseconds(300))
        #expect(sink.ends == [.authenticationFailed])
        #expect(answers.value == [.credentials(username: "example-user", password: "example-password")])
        #expect(peer.connectionCount == 1)
        #expect(peer.received.isEmpty)
    }

    /// The same, for a back end that keeps its connection and only asks
    /// again: the second question is declined.
    @Test func aSecondRequestForCredentialsEndsTheAttemptAsARefusedSignIn() async {
        let answers = TestBox<[PromptResponse]>([])
        let backend = FakeLibraryBackend { (request: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
            for attempt in 1...2 {
                let prompt = SessionPrompt.credentials(CredentialRequest(context: .remoteDesktop(host: "offline.invalid"),
                                                                         attempt: attempt))
                let answer = await request.prompts.resolve(prompt)
                answers.update { $0.append(answer) }
                guard case .credentials = answer else { throw ConnectionFailure.cancelled }
            }
            throw ConnectionFailure.authenticationFailed(detail: nil)
        }
        let sink = RecordingSink(credentials: Self.madeUp)
        MarionetteEngine(backend: backend).start(target: EngineTarget(host: "offline.invalid", port: 59999), events: sink,
                                                 frames: MiniBeach.FrameMailbox(), input: InputQueue())
        #expect(await eventually { !sink.ends.isEmpty })
        #expect(sink.ends == [.authenticationFailed])
        #expect(answers.value == [.credentials(username: "example-user", password: "example-password"), .cancel])
    }

    @Test func aMacInUseBySomeoneElseEndsTheAttemptWithAnExplanation() async {
        let backend = FakeLibraryBackend { (request: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
            let prompt = SessionPrompt.sessionSelect(SessionSelectRequest(consoleUser: "Someone Else"))
            guard case .sessionChoice = await request.prompts.resolve(prompt) else { throw ConnectionFailure.cancelled }
            throw ConnectionFailure.protocolViolation(detail: "the stand-in was given a choice")
        }
        let sink = RecordingSink(credentials: Self.madeUp)
        MarionetteEngine(backend: backend).start(target: EngineTarget(host: "offline.invalid", port: 59999), events: sink,
                                                 frames: MiniBeach.FrameMailbox(), input: InputQueue())
        #expect(await eventually { !sink.ends.isEmpty })
        guard case .incompatible(let detail)? = sink.ends.first else {
            Issue.record("expected an explanation, got \(sink.ends)")
            return
        }
        #expect(detail.hasPrefix("Another user is using this Mac's screen."))
        #expect(!detail.contains("Someone Else"))
    }

    @Test func aSessionThatArrivesAfterStopIsClosedAndNeverUsed() async {
        let session = Self.session()
        session.publishPicture(on: Self.main)
        let release = TestBox(false)
        let backend = FakeLibraryBackend { _ in
            // A back end that takes a while and does not notice cancellation.
            while !release.value {
                try? await Task.sleep(for: .milliseconds(10))
                await Task.yield()
            }
            return session
        }
        let sink = RecordingSink(credentials: Self.madeUp)
        let frames = MiniBeach.FrameMailbox()
        let engine = MarionetteEngine(backend: backend)
        engine.start(target: EngineTarget(host: "offline.invalid", port: 59999), events: sink, frames: frames, input: InputQueue())
        try? await Task.sleep(for: .milliseconds(100))
        engine.stop()
        release.value = true
        #expect(await eventually { session.calls == ["disconnect"] })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(sink.log == ["phase:connecting", "phase:connecting"])
        #expect(frames.takeLatest() == nil)
        #expect(session.sent.isEmpty)
    }
}
