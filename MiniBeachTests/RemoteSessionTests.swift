import Foundation
import Testing
@testable import MiniBeach

/// Session behaviour against a deterministic fake engine: state changes,
/// stale callbacks, release ordering on disconnect.
@MainActor
struct RemoteSessionTests {
    static let target = EngineTarget(host: "mac-mini.local", port: 5900)
    static let credentials = MacCredentials(username: "tester", password: "not-a-real-password")
    static let encrypted = StreamProtection.encryptedByProtocol(detail: "test")

    private func makeSession(retryDelays: [Duration] = [.milliseconds(10), .milliseconds(10)])
        -> (RemoteSession, FakeEngineFactory) {
        let factory = FakeEngineFactory()
        let session = RemoteSession(retryDelays: retryDelays, makeEngine: { factory.make() })
        return (session, factory)
    }

    /// Drives a session to the live state.
    private func goLive(_ session: RemoteSession, _ factory: FakeEngineFactory) async {
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidDetermineProtection(Self.encrypted)
        factory.latest.events?.engineDidChangePhase(.waitingForFirstFrame)
        factory.latest.deliverFirstFrame()
        await drainQueues()
    }

    @Test func statesAdvanceFromConnectingToLive() async {
        let (session, factory) = makeSession()
        session.connect(to: Self.target, credentials: nil)
        #expect(session.state == .connecting)

        let engine = factory.latest
        engine.events?.engineDidChangePhase(.authenticating)
        await drainQueues()
        #expect(session.state == .authenticating)

        engine.events?.engineNeedsCredentials(.macAccount) { _ in }
        await drainQueues()
        #expect(session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false))

        session.submitCredentials(Self.credentials)
        #expect(session.state == .authenticating)

        engine.events?.engineDidDetermineProtection(Self.encrypted)
        engine.events?.engineDidChangePhase(.waitingForFirstFrame)
        await drainQueues()
        #expect(session.state == .waitingForFirstFrame)
        // Signed in is not live: no pixels yet.
        #expect(!session.isLive)

        engine.deliverFirstFrame(width: 64, height: 48)
        await drainQueues()
        #expect(session.state == .live)
        #expect(session.framebufferSize == CGSize(width: 64, height: 48))
    }

    @Test func wrongPasswordReturnsToCredentialEntryAndForgetsThePassword() async {
        let (session, factory) = makeSession()
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidEnd(.authenticationFailed)
        await drainQueues()
        #expect(session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: true))
        #expect(factory.engines.count == 1)        // no automatic retry with rejected credentials

        session.submitCredentials(MacCredentials(username: "tester", password: "second-try"))
        #expect(factory.engines.count == 2)
        // The new attempt is given the new credentials, not the rejected ones.
        let received = ReceivedCredentials()
        factory.latest.events?.engineNeedsCredentials(.macAccount) { received.set($0) }
        await drainQueues()
        #expect(received.value?.password == "second-try")
    }

    @Test func unreachableOnFirstConnectStopsWithoutRetrying() async {
        let (session, factory) = makeSession()
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidEnd(.unreachable(detail: "timed out"))
        await drainQueues()
        #expect(session.state == .disconnected(.unreachable(detail: "timed out")))
        #expect(factory.engines.count == 1)
    }

    @Test func lateCallbackFromOldAttemptCannotChangeTheNewOne() async {
        let (session, factory) = makeSession()
        await goLive(session, factory)
        let old = factory.latest
        #expect(session.state == .live)

        // The live connection drops; the session starts a new attempt.
        old.events?.engineDidEnd(.connectionLost(detail: "reset"))
        await drainQueues()
        try? await Task.sleep(for: .milliseconds(60))
        await drainQueues()
        #expect(factory.engines.count == 2)
        let new = factory.latest
        #expect(session.state == .reconnecting(attempt: 1))
        let generation = session.generation
        let frames = session.frames

        // Now the OLD engine reports things late, in every way it can.
        old.events?.engineDidChangePhase(.waitingForFirstFrame)
        old.deliverFirstFrame(width: 10, height: 10)              // would mean "live"
        old.events?.engineDidEnd(.authenticationFailed)           // would mean "ask for password"
        old.events?.engineDidEnd(.unreachable(detail: "late"))    // would mean "give up"
        old.events?.engineDidDetermineProtection(.encryptedByProtocol(detail: "stale"))
        let lateReply = ReceivedCredentials()
        old.events?.engineNeedsCredentials(.macAccount) { lateReply.set($0) }
        await drainQueues()

        #expect(session.state == .reconnecting(attempt: 1))
        #expect(session.generation == generation)
        #expect(session.frames === frames)
        #expect(session.framebufferSize != CGSize(width: 10, height: 10))
        #expect(session.protection == .undetermined)
        #expect(!new.isStopped)
        // The abandoned attempt is told to give up instead of waiting forever,
        // and it is never handed the credentials.
        #expect(lateReply.wasCalled && lateReply.value == nil)

        // The new attempt still works normally.
        new.events?.engineDidDetermineProtection(Self.encrypted)
        new.events?.engineDidChangePhase(.waitingForFirstFrame)
        new.deliverFirstFrame(width: 64, height: 48)
        await drainQueues()
        #expect(session.state == .live)
    }

    @Test func reconnectGivesUpAfterTheLastBoundedDelay() async {
        let (session, factory) = makeSession(retryDelays: [.milliseconds(5), .milliseconds(5)])
        await goLive(session, factory)
        for _ in 0..<3 {
            factory.latest.events?.engineDidEnd(.connectionLost(detail: "gone"))
            await drainQueues()
            try? await Task.sleep(for: .milliseconds(40))
            await drainQueues()
        }
        #expect(session.state == .disconnected(.connectionLost(detail: "gone")))
        #expect(factory.engines.count == 3)        // the original plus two bounded retries
    }

    @Test func disconnectReleasesHeldInputBeforeStoppingAndIsImmediate() async {
        let (session, factory) = makeSession()
        await goLive(session, factory)
        let engine = factory.latest

        session.input.setFramebufferSize(CGSize(width: 64, height: 48))
        session.input.setViewSize(CGSize(width: 320, height: 240))
        session.input.toggle(.command)
        session.input.beginDrag(touchTime: nil)
        await drainQueues()

        session.disconnect()
        #expect(session.state == .disconnected(.userRequested))    // immediate, before any queue runs
        await drainQueues()

        let commandKeysym = session.input.modifierKeysyms[.command]!
        // Everything pressed is released, button first, then the modifier.
        let tail = Array(engine.sent.suffix(2))
        #expect(tail.count == 2)
        if case .buttonChange(_, _, let buttons) = tail[0] { #expect(buttons.isEmpty) } else { Issue.record("expected button release") }
        #expect(tail[1] == .key(keysym: commandKeysym, down: false))
        // The releases went out before the engine was stopped.
        #expect(engine.log.last == "stop")
        #expect(engine.log.dropLast().last == "send")
        #expect(session.input.heldModifiers.isEmpty && !session.input.isDragging)
    }

    @Test func desktopNeverOpensWithoutConfirmedEncryption() async {
        let (session, factory) = makeSession()
        session.connect(to: Self.target, credentials: Self.credentials)
        let engine = factory.latest
        // A picture arrives although the engine never confirmed encryption
        // (undetermined), and again when it explicitly reported none.
        engine.events?.engineDidChangePhase(.waitingForFirstFrame)
        engine.deliverFirstFrame()
        await drainQueues()
        #expect(session.state == .disconnected(.streamNotEncrypted))
        #expect(!session.isLive)
        #expect(session.frames == nil)
        #expect(engine.isStopped)
        #expect(factory.engines.count == 1)          // no automatic retry or fallback

        session.retry()
        let second = factory.latest
        second.events?.engineDidDetermineProtection(.notEncryptedByProtocol)
        second.deliverFirstFrame()
        await drainQueues()
        #expect(session.state == .disconnected(.streamNotEncrypted))
        #expect(second.isStopped)
        #expect(factory.engines.count == 2)
    }

    @Test func unverifiedMacIsReportedAndNotRetried() async {
        let (session, factory) = makeSession()
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidEnd(.serverNotAuthenticated)
        await drainQueues()
        #expect(session.state == .disconnected(.serverNotAuthenticated))
        #expect(factory.engines.count == 1)
    }

    @Test func firstTapGoesToThePointerPositionNotTheCorner() async {
        let (session, factory) = makeSession()
        await goLive(session, factory)
        let engine = factory.latest
        session.input.setFramebufferSize(CGSize(width: 64, height: 48))
        session.input.setViewSize(CGSize(width: 320, height: 240))

        // No glide yet: the pointer is drawn at the centre of the desktop.
        session.input.click(touchTime: nil)
        await drainQueues()

        #expect(engine.sent == [
            .pointerMove(x: 32, y: 24, buttons: []),
            .buttonChange(x: 32, y: 24, buttons: .primary),
            .buttonChange(x: 32, y: 24, buttons: []),
        ])
    }

    @Test func inputIsNotSentUnlessLive() async {
        let (session, factory) = makeSession()
        session.connect(to: Self.target, credentials: Self.credentials)
        session.input.setFramebufferSize(CGSize(width: 64, height: 48))
        session.input.setViewSize(CGSize(width: 320, height: 240))
        session.input.click(touchTime: nil)
        session.input.type("hello")
        await drainQueues()
        #expect(factory.latest.sent.isEmpty)
    }

    @Test func viewOnlyModeReleasesHeldInputAndSendsNothingAfterwards() async {
        let (session, factory) = makeSession()
        await goLive(session, factory)
        let engine = factory.latest
        session.input.setFramebufferSize(CGSize(width: 64, height: 48))
        session.input.setViewSize(CGSize(width: 320, height: 240))
        session.input.toggle(.shift)
        session.input.beginDrag(touchTime: nil)
        session.input.setMode(.viewOnly)
        await drainQueues()
        let countAfterRelease = engine.sent.count
        #expect(engine.sent.suffix(2).first.map { if case .buttonChange(_, _, let b) = $0 { return b.isEmpty } else { return false } } == true)
        #expect(engine.sent.last == .key(keysym: Keysym.shiftLeft, down: false))

        session.input.click(touchTime: nil)
        session.input.glide(by: CGSize(width: 30, height: 30), speed: 0, touchTime: nil)
        session.input.type("x")
        session.input.scroll(by: CGSize(width: 0, height: 100), touchTime: nil)
        session.input.endScroll()
        await drainQueues()
        #expect(engine.sent.count == countAfterRelease)
    }

    @Test func backgroundClosesTheConnectionAndForegroundReconnects() async {
        let (session, factory) = makeSession()
        await goLive(session, factory)
        let first = factory.latest
        session.enterBackground()
        await drainQueues()
        #expect(first.isStopped)
        #expect(session.state == .reconnecting(attempt: 0))     // never shown as live
        #expect(!session.isLive)

        session.enterForeground()
        #expect(factory.engines.count == 2)
        factory.latest.events?.engineDidDetermineProtection(Self.encrypted)
        factory.latest.deliverFirstFrame()
        await drainQueues()
        #expect(session.state == .live)
    }

    @Test func backgroundBeforeTheDesktopOpensDoesNotSignInAgainWithoutTheUser() async {
        let (session, factory) = makeSession()
        session.connect(to: Self.target, credentials: Self.credentials)
        let first = factory.latest
        first.events?.engineDidChangePhase(.authenticating)
        await drainQueues()
        #expect(session.state == .authenticating)

        session.enterBackground()
        #expect(first.isStopped)
        session.enterForeground()
        #expect(factory.engines.count == 2)
        #expect(session.state == .connecting)       // a first attempt, not a reconnect

        // The new attempt asks, and the session no longer has an answer.
        let received = ReceivedCredentials()
        factory.latest.events?.engineNeedsCredentials(.macAccount) { received.set($0) }
        await drainQueues()
        #expect(!received.wasCalled)
        #expect(session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false))

        // And a failure of that attempt is reported, not retried.
        session.submitCredentials(Self.credentials)
        factory.latest.events?.engineDidEnd(.unreachable(detail: "test"))
        await drainQueues()
        #expect(factory.engines.count == 2)
        #expect(session.state == .disconnected(.unreachable(detail: "test")))
    }

    // MARK: Automatic sign-in switched off (no retry delays)

    /// Each engine the factory makes is one connection and one sign-in, so
    /// the count of engines is the count of sign-in attempts.
    @Test func withNoRetryDelaysADroppedDesktopIsReportedAndOnlyATapSignsInAgain() async {
        let (session, factory) = makeSession(retryDelays: [])
        await goLive(session, factory)
        #expect(session.state == .live)
        #expect(factory.engines.count == 1)         // one tap, one attempt

        for reason in [EngineEndReason.connectionLost(detail: "gone"), .unreachable(detail: "gone")] {
            let before = factory.engines.count
            factory.latest.events?.engineDidEnd(reason)
            await drainQueues()
            // Longer than the first default delay (300 ms) would be.
            try? await Task.sleep(for: .milliseconds(400))
            await drainQueues()
            #expect(factory.engines.count == before)    // nothing was started by itself
            #expect(factory.latest.isStopped)
            if case .disconnected = session.state {} else { Issue.record("expected disconnected, got \(session.state)") }

            session.retry()
            #expect(factory.engines.count == before + 1)    // one more tap, one more attempt
            factory.latest.events?.engineDidDetermineProtection(Self.encrypted)
            factory.latest.deliverFirstFrame()
            await drainQueues()
            #expect(session.state == .live)
        }
    }

    @Test func withNoRetryDelaysComingBackToTheForegroundDoesNotSignInAgain() async {
        let (session, factory) = makeSession(retryDelays: [])
        await goLive(session, factory)
        let first = factory.latest

        session.enterBackground()
        #expect(first.isStopped)
        #expect(!session.isLive)
        session.enterForeground()
        await drainQueues()
        try? await Task.sleep(for: .milliseconds(400))
        await drainQueues()
        #expect(factory.engines.count == 1)
        if case .disconnected(.connectionLost) = session.state {} else { Issue.record("expected disconnected, got \(session.state)") }

        session.retry()
        #expect(factory.engines.count == 2)
    }

    // MARK: Leaving the foreground with something held

    /// The owner's rule: nothing may stay held on the Mac once touches stop
    /// reaching it. Leaving the foreground closes the connection, and what
    /// is held is released on it first, with and without retry delays.
    @Test(arguments: [[Duration](), [.milliseconds(10), .milliseconds(10)]])
    func leavingTheForegroundReleasesHeldInputBeforeTheEngineIsStopped(retryDelays: [Duration]) async {
        let (session, factory) = makeSession(retryDelays: retryDelays)
        await goLive(session, factory)
        let engine = factory.latest

        session.input.setFramebufferSize(CGSize(width: 64, height: 48))
        session.input.setViewSize(CGSize(width: 320, height: 240))
        session.input.toggle(.command)
        session.input.beginDrag(touchTime: nil)
        await drainQueues()
        let commandKeysym = session.input.modifierKeysyms[.command]!
        #expect(engine.sent == [
            .key(keysym: commandKeysym, down: true),
            .pointerMove(x: 32, y: 24, buttons: []),
            .buttonChange(x: 32, y: 24, buttons: .primary),
        ])
        #expect(session.input.heldModifiers == [.command] && session.input.isDragging)

        session.enterBackground()
        #expect(!session.isLive)
        await drainQueues()

        // The button comes up, then the modifier, and only then the stop.
        #expect(engine.sent.dropFirst(3) == [
            .buttonChange(x: 32, y: 24, buttons: []),
            .key(keysym: commandKeysym, down: false),
        ])
        #expect(engine.log.last == "stop")
        #expect(engine.log.dropLast().last == "send")
        #expect(engine.log.filter { $0 == "stop" }.count == 1)
        #expect(session.input.heldModifiers.isEmpty && !session.input.isDragging)
        #expect(factory.engines.count == 1)
    }

    // MARK: Credentials after an end that offers no retry

    /// "Couldn't verify the Mac" and "Session not encrypted" have no Retry
    /// button, so the credentials are not kept once either is reported. A
    /// new attempt from there asks for them.
    @Test(arguments: [EngineEndReason.serverNotAuthenticated, .streamNotEncrypted])
    func anEndThatOffersNoRetryForgetsTheCredentials(reason: EngineEndReason) async {
        let (session, factory) = makeSession(retryDelays: [])
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidEnd(reason)
        await drainQueues()
        #expect(session.state == .disconnected(reason == .serverNotAuthenticated ? .serverNotAuthenticated : .streamNotEncrypted))

        await expectTheNextAttemptHasNoCredentials(session, factory)
    }

    /// The same for the session's own refusal of a picture that arrives
    /// without confirmed encryption.
    @Test func aPictureWithoutConfirmedEncryptionForgetsTheCredentials() async {
        let (session, factory) = makeSession(retryDelays: [])
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidChangePhase(.waitingForFirstFrame)
        factory.latest.deliverFirstFrame()
        await drainQueues()
        #expect(session.state == .disconnected(.streamNotEncrypted))

        await expectTheNextAttemptHasNoCredentials(session, factory)
    }

    /// The other side of it: an end that does offer Retry keeps them, so
    /// the check above is able to tell the two apart.
    @Test func anEndThatOffersRetryKeepsTheCredentialsForIt() async {
        let (session, factory) = makeSession(retryDelays: [])
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidEnd(.incompatible(detail: "test"))
        await drainQueues()
        #expect(session.state == .disconnected(.incompatible(detail: "test")))

        session.retry()
        #expect(factory.engines.count == 2)
        let received = ReceivedCredentials()
        factory.latest.events?.engineNeedsCredentials(.macAccount) { received.set($0) }
        await drainQueues()
        #expect(received.value == Self.credentials)
    }

    private func expectTheNextAttemptHasNoCredentials(_ session: RemoteSession, _ factory: FakeEngineFactory) async {
        session.retry()
        #expect(factory.engines.count == 2)
        let received = ReceivedCredentials()
        factory.latest.events?.engineNeedsCredentials(.macAccount) { received.set($0) }
        await drainQueues()
        #expect(!received.wasCalled, "the new attempt was handed credentials")
        #expect(session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false))
    }

    // MARK: Connect delivered twice

    /// One tap on Connect is one attempt even if the tap is delivered
    /// twice: `connect` does nothing while an attempt is under way, at any
    /// stage of it, and works again once that attempt has ended.
    @Test func connectDoesNothingWhileAnAttemptIsUnderWay() async {
        let (session, factory) = makeSession(retryDelays: [])
        session.connect(to: Self.target, credentials: nil)
        session.connect(to: Self.target, credentials: nil)
        #expect(factory.engines.count == 1)
        #expect(session.state == .connecting)
        let engine = factory.latest
        let firstGeneration = session.generation

        engine.events?.engineDidChangePhase(.authenticating)
        await drainQueues()
        session.connect(to: Self.target, credentials: Self.credentials)
        #expect(session.state == .authenticating)

        engine.events?.engineNeedsCredentials(.macAccount) { _ in }
        await drainQueues()
        session.connect(to: Self.target, credentials: Self.credentials)
        // Still asking: the second call did not slip credentials in either.
        #expect(session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false))

        session.submitCredentials(Self.credentials)
        engine.events?.engineDidDetermineProtection(Self.encrypted)
        engine.events?.engineDidChangePhase(.waitingForFirstFrame)
        await drainQueues()
        session.connect(to: Self.target, credentials: Self.credentials)
        #expect(session.state == .waitingForFirstFrame)

        engine.deliverFirstFrame()
        await drainQueues()
        session.connect(to: Self.target, credentials: Self.credentials)
        #expect(session.state == .live)

        #expect(factory.engines.count == 1)
        #expect(!engine.isStopped)
        #expect(session.generation == firstGeneration)

        // Once the attempt has ended, Connect is a new attempt again.
        session.disconnect()
        session.connect(to: Self.target, credentials: Self.credentials)
        #expect(factory.engines.count == 2)
        #expect(session.state == .connecting)
    }

    @Test func withNoRetryDelaysAFailedFirstAttemptIsStillNotRetried() async {
        let (session, factory) = makeSession(retryDelays: [])
        session.connect(to: Self.target, credentials: Self.credentials)
        factory.latest.events?.engineDidEnd(.connectionLost(detail: "gone"))
        await drainQueues()
        try? await Task.sleep(for: .milliseconds(400))
        await drainQueues()
        #expect(factory.engines.count == 1)
        #expect(session.state == .disconnected(.connectionLost(detail: "gone")))
    }
}

/// Captures a credential reply from a `@Sendable` callback.
final class ReceivedCredentials: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: MacCredentials?
    private var called = false

    func set(_ credentials: MacCredentials?) {
        lock.lock(); defer { lock.unlock() }
        stored = credentials
        called = true
    }

    var value: MacCredentials? { lock.lock(); defer { lock.unlock() }; return stored }
    var wasCalled: Bool { lock.lock(); defer { lock.unlock() }; return called }
}
