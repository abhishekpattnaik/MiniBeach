import Foundation
import Network
import RemoteDesktopCore
import Testing
@testable import MiniBeach

// One tap, one sign-in.
//
// The owner's rule for the acceptance test: automatic reconnect is off,
// including after a session that was live drops. One tap produces exactly
// one sign-in attempt, and another attempt needs another tap.
//
// These tests count sign-in attempts at three places, from the outside in:
//
// - at the socket: TCP connections accepted by a loopback listener the test
//   creates on a port the system picks (`SignInPeer`), with the session the
//   app itself builds, the real engine and the real library on top;
// - at the library boundary: calls to the back end's `connect`, with a
//   stand-in back end, which is how a live desktop is reached offline;
// - at the session: engines made, one per attempt.
//
// Nothing here reaches a Mac. Every name and password is a made-up string.
// After each attempt has ended the tests wait `OneTap.quiet` before they
// count again, so anything that would have started by itself has had time
// to.

enum OneTap {
    /// How long a test waits for an attempt nobody asked for. The session's
    /// default retry delays begin 0.3 s, 1 s and 2 s; this is longer than
    /// the three together, so with those delays three automatic attempts
    /// would have been started within it.
    static let quiet = Duration.milliseconds(3500)

    /// The retry delays the stand-in tests give the session: none, as in
    /// `MiniBeachApp.makeSession()`.
    static let retryDelays: [Duration] = []

    static let madeUp = MacCredentials(username: "example-user", password: "example-password")
    static let secondMadeUp = MacCredentials(username: "example-user", password: "another-example-password")

    /// Where the stand-in tests say the Mac is. Nothing is opened to it:
    /// the stand-in back end makes no connection, and the name is one that
    /// cannot be looked up.
    static let nowhere = EngineTarget(host: "offline.invalid", port: 1)

    static let leftForeground =
        MiniBeach.SessionState.disconnected(.connectionLost(detail: "MiniBeach closed the connection when it left the foreground."))
}

/// Polls a condition on the main actor until it holds or time runs out.
@MainActor
func settles(within timeout: Duration = .seconds(10), _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

/// Waits long enough for an automatic attempt to have started, then lets
/// whatever it queued on the main queue run.
@MainActor
func quietPeriod() async {
    try? await Task.sleep(for: OneTap.quiet)
    await drainQueues()
}

@MainActor
func needsATap(_ state: MiniBeach.SessionState) -> Bool {
    switch state {
    case .disconnected, .needsCredentials: true
    case .idle, .connecting, .authenticating, .waitingForFirstFrame, .live, .reconnecting: false
    }
}

// MARK: - A listener that plays the start of a sign-in

/// The Mac's side of the start of a sign-in, played from a fixed transcript
/// by a TCP listener on the loopback interface that the test creates on a
/// port the system picks. It counts the connections it accepts.
///
/// It computes nothing. What it sends is constant, and what the viewer
/// answers is not checked. The transcript follows what the vendored library
/// reads, in order: the version line (`ARDConnection.swift:134-141`), the
/// list of sign-in methods (`Handshake.swift:86-95`), and for a refusal an
/// SRP message 2 with made-up values in the layout `SRPLogin.swift:22-33`
/// and `:140-151` describe, followed by a result word alone, which the
/// library reads as "refused" (`SRPLogin.swift:172-176`). That a real Mac
/// refuses in exactly this way is the library's account, not something
/// these tests establish.
final class SignInPeer: @unchecked Sendable {
    /// What the listener does once the viewer's first sign-in message, the
    /// one that carries the account name, has arrived.
    enum Ending: Sendable {
        /// Closes the connection.
        case hangsUp
        /// Sends a challenge, waits for the viewer's proof and refuses it.
        case refuses
        /// Says nothing more and keeps the connection open.
        case staysSilent
    }

    private enum Step {
        case send(Data)
        /// Wait for this many bytes from the viewer.
        case awaitBytes(Int)
        /// Wait for a four-byte length and that many bytes.
        case awaitFramed
        case noteSignInBegun
        case hangUp
    }

    /// One accepted connection. Touched only on the listener's queue.
    private final class Conversation: @unchecked Sendable {
        let connection: NWConnection
        var unread = Data()
        var step = 0
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private let listener: NWListener
    private let steps: [Step]
    private let queue = DispatchQueue(label: "MiniBeachTests.onetap.peer")
    private let lock = NSLock()
    private var conversations: [Conversation] = []
    private var begun = 0
    private var closed = 0

    init(_ ending: Ending) throws {
        var steps: [Step] = [
            .send(Data("RFB 003.889\n".utf8)),
            .awaitBytes(12),                    // the viewer's version line
            // Three methods, as the library says a Mac offers: 30, 33 and
            // SRP (36), which is the only one this app allows.
            .send(Data([3, 30, 33, 36])),
            .awaitBytes(1),                     // the viewer's choice of method
            .awaitFramed,                       // SRP message 1, with the account name
            .noteSignInBegun,
        ]
        switch ending {
        case .hangsUp:
            steps.append(.hangUp)
        case .refuses:
            steps += [.send(Self.challenge), .awaitFramed, .send(Data([0, 0, 0, 1]))]
        case .staysSilent:
            break
        }
        self.steps = steps
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
    }

    /// TCP connections accepted since the listener started.
    var acceptedConnections: Int { lock.withLock { conversations.count } }
    /// Connections on which the viewer's first sign-in message arrived.
    var signInsBegun: Int { lock.withLock { begun } }
    /// Connections the viewer has closed, or that failed.
    var closedByViewer: Int { lock.withLock { closed } }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let resumed = OnceFlag()
            listener.newConnectionHandler = { [self] connection in
                let conversation = Conversation(connection)
                lock.withLock { conversations.append(conversation) }
                connection.start(queue: queue)
                advance(conversation)
                receive(on: conversation)
            }
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if resumed.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        let all = lock.withLock { conversations }
        for conversation in all { conversation.connection.cancel() }
        listener.cancel()
    }

    private func receive(on conversation: Conversation) {
        conversation.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                conversation.unread.append(data)
                advance(conversation)
            }
            if isComplete || error != nil {
                lock.withLock { closed += 1 }
            } else {
                receive(on: conversation)
            }
        }
    }

    private func advance(_ conversation: Conversation) {
        while conversation.step < steps.count {
            switch steps[conversation.step] {
            case .send(let data):
                conversation.connection.send(content: data, completion: .contentProcessed { _ in })
            case .awaitBytes(let count):
                guard conversation.unread.count >= count else { return }
                conversation.unread = Data(conversation.unread.dropFirst(count))
            case .awaitFramed:
                guard conversation.unread.count >= 4 else { return }
                let length = conversation.unread.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard conversation.unread.count >= 4 + length else { return }
                conversation.unread = Data(conversation.unread.dropFirst(4 + length))
            case .noteSignInBegun:
                lock.withLock { begun += 1 }
            case .hangUp:
                conversation.connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                             completion: .contentProcessed { _ in })
            }
            conversation.step += 1
        }
    }

    // MARK: The fixed challenge

    /// RFC 5054 appendix A, the 2048-bit group, generator 2: a public
    /// constant, and one of the two groups the library accepts
    /// (`SRPLogin.swift:76-92`).
    private static let modulusHex = [
        "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050",
        "A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50",
        "E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8",
        "55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B",
        "CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748",
        "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6",
        "AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6",
        "94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73",
    ].joined()

    /// SRP message 2 with made-up values: the public group, a constant
    /// salt, a constant number below the modulus where the Mac's public
    /// value goes, the smallest iteration count the library accepts, and
    /// the options it looks for. No account, verifier or key stands behind
    /// any of it.
    private static let challenge: Data = {
        var modulus = Data()
        var index = modulusHex.startIndex
        while index < modulusHex.endIndex {
            let next = modulusHex.index(index, offsetBy: 2)
            modulus.append(UInt8(modulusHex[index..<next], radix: 16)!)
            index = next
        }
        // Below the modulus, whose first byte is 0xAC, and not zero.
        let publicValue = Data((0..<modulus.count).map { $0 == 0 ? 0x01 : UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
        let salt = Data(repeating: 0x5A, count: 16)
        let options = Data("mda=SHA-512,replay_detection,kdf=SALTED-SHA512-PBKDF2".utf8)

        func u16(_ value: Int) -> Data { Data([UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]) }
        func u32(_ value: Int) -> Data { u16(value >> 16) + u16(value & 0xFFFF) }

        var fields = Data([0])
        fields += u16(modulus.count) + modulus
        fields += u16(1) + Data([2])
        fields += Data([UInt8(salt.count)]) + salt
        fields += u16(publicValue.count) + publicValue
        fields += u32(0) + u32(1000)            // a 64-bit iteration count
        fields += u16(options.count) + options
        return u32(fields.count + 4) + u32(fields.count) + fields
    }()
}

// MARK: - At the socket: the app's session, the real engine, the real library

/// The session exactly as the app builds it (`MiniBeachApp.makeSession()`):
/// no retry delays, `MarionetteEngine()`, and under it the real
/// `AppleScreenSharingBackend`. The "Mac" is a `SignInPeer` on the loopback
/// interface, and the count is of TCP connections it accepted.
///
/// A desktop cannot be reached this way, because that takes a real sign-in.
/// What happens after a live desktop is in `OneTapAtTheLibraryBoundaryTests`.
@MainActor
struct OneTapAtTheSocketTests {
    private func target(_ port: UInt16) -> EngineTarget {
        EngineTarget(host: "127.0.0.1", port: Int(port))
    }

    @Test func oneConnectOpensOneConnectionAndAfterTheMacHangsUpOnlyRetryOpensAnother() async throws {
        let peer = try SignInPeer(.hangsUp)
        let port = try await peer.start()
        defer { peer.stop() }
        let session = MiniBeachApp.makeSession()
        let ended = MiniBeach.SessionState.disconnected(.incompatible(detail: "The connection to the Mac ended during sign-in."))

        session.connect(to: target(port), credentials: OneTap.madeUp)
        #expect(await settles { session.state == ended })
        #expect(peer.acceptedConnections == 1)
        #expect(peer.signInsBegun == 1)

        await quietPeriod()
        #expect(peer.acceptedConnections == 1)
        #expect(session.state == ended)
        #expect(needsATap(session.state))

        session.retry()
        #expect(await settles { peer.acceptedConnections == 2 && session.state == ended })
        await quietPeriod()
        #expect(peer.acceptedConnections == 2)
        #expect(peer.signInsBegun == 2)
        #expect(session.state == ended)
    }

    /// The library's own loop tries a refused sign-in up to three times,
    /// each on a new connection (`AppleScreenSharingBackend.swift:124-207`).
    /// Here that loop is the real one.
    @Test func aSignInTheMacRefusesIsOneConnectionAndOnlySubmittingCredentialsOpensAnother() async throws {
        let peer = try SignInPeer(.refuses)
        let port = try await peer.start()
        defer { peer.stop() }
        let session = MiniBeachApp.makeSession()
        let refused = MiniBeach.SessionState.needsCredentials(kind: .macAccount, previousAttemptFailed: true)

        session.connect(to: target(port), credentials: OneTap.madeUp)
        // The library does its side of the sign-in arithmetic on the made-up
        // values before it is refused, which takes a moment in a debug build.
        #expect(await settles(within: .seconds(30)) { session.state == refused })
        #expect(peer.acceptedConnections == 1)
        #expect(peer.signInsBegun == 1)

        await quietPeriod()
        #expect(peer.acceptedConnections == 1)
        #expect(session.state == refused)
        #expect(needsATap(session.state))

        session.submitCredentials(OneTap.secondMadeUp)
        #expect(await settles(within: .seconds(30)) { peer.acceptedConnections == 2 && session.state == refused })
        await quietPeriod()
        #expect(peer.acceptedConnections == 2)
        #expect(peer.signInsBegun == 2)
        #expect(session.state == refused)
    }

    /// The app's session, cut off in the middle of a sign-in by leaving the
    /// foreground. With retry delays it would start again on return; with
    /// none it ends, and says so.
    @Test func leavingAndReturningDuringASignInOpensNoSecondConnectionAndEndsTheSession() async throws {
        let peer = try SignInPeer(.staysSilent)
        let port = try await peer.start()
        defer { peer.stop() }
        let session = MiniBeachApp.makeSession()

        session.connect(to: target(port), credentials: OneTap.madeUp)
        #expect(await settles { session.state == .authenticating && peer.signInsBegun == 1 })

        session.enterBackground()
        session.enterForeground()
        #expect(await settles { peer.closedByViewer == 1 })
        await quietPeriod()
        #expect(peer.acceptedConnections == 1)
        #expect(session.state == OneTap.leftForeground)

        // Reconnect: the sign-in that was cut off is not sent again with the
        // credentials it had. The session asks, and nothing is opened until
        // it is answered.
        session.retry()
        #expect(await settles { session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false) })
        try await Task.sleep(for: .milliseconds(500))
        #expect(peer.acceptedConnections == 1)

        session.submitCredentials(OneTap.madeUp)
        #expect(await settles { peer.acceptedConnections == 2 && peer.signInsBegun == 2 })
        session.disconnect()
        #expect(await settles { peer.closedByViewer == 2 })
        #expect(peer.acceptedConnections == 2)
    }

    @Test func cancellingDuringASignInClosesItsConnectionAndOpensNoOther() async throws {
        let peer = try SignInPeer(.staysSilent)
        let port = try await peer.start()
        defer { peer.stop() }
        let session = MiniBeachApp.makeSession()

        session.connect(to: target(port), credentials: OneTap.madeUp)
        #expect(await settles { session.state == .authenticating && peer.signInsBegun == 1 })

        session.disconnect()
        #expect(session.state == .disconnected(.userRequested))
        #expect(await settles { peer.closedByViewer == 1 })
        await quietPeriod()
        #expect(peer.acceptedConnections == 1)
        #expect(session.state == .disconnected(.userRequested))
    }

    /// Without credentials the engine asks before it opens anything, so the
    /// tap on Connect opens nothing and the tap on Sign In opens one
    /// connection.
    @Test func connectingWithoutCredentialsOpensNothingUntilTheyAreSubmittedAndThenOneConnection() async throws {
        let peer = try SignInPeer(.staysSilent)
        let port = try await peer.start()
        defer { peer.stop() }
        let session = MiniBeachApp.makeSession()

        session.connect(to: target(port), credentials: nil)
        #expect(await settles { session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false) })
        try await Task.sleep(for: .milliseconds(500))
        #expect(peer.acceptedConnections == 0)

        session.submitCredentials(OneTap.madeUp)
        session.submitCredentials(OneTap.madeUp)       // the same action delivered twice
        #expect(await settles { peer.signInsBegun == 1 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(peer.acceptedConnections == 1)
        session.disconnect()
        #expect(await settles { peer.closedByViewer == 1 })
    }
}

// MARK: - At the library boundary: a stand-in back end

/// A `RemoteSession` with no retry delays over real `MarionetteEngine`s
/// whose back end is a stand-in that counts the calls to `connect`. Each
/// call is one sign-in: the real back end opens its connection and signs in
/// inside that call and nowhere else (`AppleScreenSharingBackend.swift:111-117`).
@MainActor
final class OneTapRig {
    enum Behaviour: Sendable {
        /// Takes the credentials and returns a session with a picture.
        case goesLive
        /// Takes the credentials and returns a session with no picture yet.
        case signsInWithoutAPicture
        /// Takes the credentials and refuses them.
        case refuses
        /// Does not return until it is cancelled: still opening.
        case neverAnswers
        /// Opens the engine's TCP connection, then waits for bytes that
        /// never come: signing in. The target must be a listener of the
        /// test's own.
        case opensThenWaits
    }

    nonisolated static let display = DisplayID(7)

    let behaviour: TestBox<Behaviour>
    /// Calls to the back end's `connect`.
    let connects = TestBox(0)
    /// Of those calls, how many have not returned.
    let running = TestBox(0)
    /// What each call was given when it asked for credentials.
    let answers = TestBox<[PromptResponse]>([])
    /// The sessions handed to the engine, in order.
    let sessions = TestBox<[FakeLibrarySession]>([])
    /// Engines the session has made: one per attempt.
    private(set) var enginesMade = 0
    private(set) var session: MiniBeach.RemoteSession!

    init(_ initial: Behaviour, retryDelays: [Duration] = OneTap.retryDelays) {
        behaviour = TestBox(initial)
        let (behaviour, connects, running, answers, sessions) = (behaviour, connects, running, answers, sessions)
        let backend = FakeLibraryBackend { (request: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
            connects.update { $0 += 1 }
            running.update { $0 += 1 }
            defer { running.update { $0 -= 1 } }

            let behaviour = behaviour.value
            switch behaviour {
            case .neverAnswers:
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                throw ConnectionFailure.cancelled
            case .opensThenWaits:
                do {
                    let stream = try await request.transport.openStream(port: request.transport.peer.port)
                    _ = try await stream.read(upTo: 16)
                } catch {}
                throw ConnectionFailure.cancelled
            case .goesLive, .signsInWithoutAPicture, .refuses:
                break
            }

            let prompt = SessionPrompt.credentials(CredentialRequest(context: .remoteDesktop(host: request.transport.peer.host),
                                                                     attempt: 1))
            let answer = await request.prompts.resolve(prompt)
            answers.update { $0.append(answer) }
            guard case .credentials = answer else { throw ConnectionFailure.cancelled }
            if behaviour == .refuses { throw ConnectionFailure.authenticationFailed(detail: nil) }

            let session = FakeLibrarySession(displays: [FakeLibrarySession.display(7, width: 64, height: 48)])
            if behaviour == .goesLive { session.publishPicture(on: OneTapRig.display) }
            sessions.update { $0.append(session) }
            return session
        }
        session = MiniBeach.RemoteSession(retryDelays: retryDelays, makeEngine: { [unowned self] in
            self.enginesMade += 1
            return MarionetteEngine(backend: backend)
        })
    }

    func goLive(target: EngineTarget = OneTap.nowhere) async -> Bool {
        session.connect(to: target, credentials: OneTap.madeUp)
        return await settles { self.session.state == .live }
    }
}

private func handedOver(_ credentials: MacCredentials) -> PromptResponse {
    .credentials(username: credentials.username, password: credentials.password)
}

@MainActor
struct OneTapAtTheLibraryBoundaryTests {
    // MARK: A live desktop that ends

    /// A drop is the one end the session answers by signing in again when
    /// it has retry delays.
    @Test func aLiveDesktopThatDropsIsReportedAndNothingSignsInUntilReconnect() async {
        let rig = OneTapRig(.goesLive)
        #expect(await rig.goLive())
        #expect(rig.connects.value == 1)
        #expect(rig.enginesMade == 1)

        let dropped = MiniBeach.SessionState.disconnected(.connectionLost(detail: "The Mac stopped responding."))
        rig.sessions.value[0].finish(.connectionLost(detail: "words from the library"))
        #expect(await settles { rig.session.state == dropped })

        await quietPeriod()
        #expect(rig.connects.value == 1)
        #expect(rig.enginesMade == 1)
        #expect(rig.running.value == 0)
        #expect(rig.session.state == dropped)

        rig.session.retry()
        #expect(await settles { rig.session.state == .live })
        #expect(rig.connects.value == 2)
        await quietPeriod()
        #expect(rig.connects.value == 2)
        #expect(rig.enginesMade == 2)
        #expect(rig.answers.value == [handedOver(OneTap.madeUp), handedOver(OneTap.madeUp)])
        rig.session.disconnect()
    }

    /// A session the Mac closes is not retried with or without retry
    /// delays. It is here so that both ways a live desktop ends are counted.
    @Test func aLiveDesktopTheMacClosesIsReportedAndNothingSignsInUntilRetry() async {
        let rig = OneTapRig(.goesLive)
        #expect(await rig.goLive())
        #expect(rig.connects.value == 1)

        let closed = MiniBeach.SessionState.disconnected(.incompatible(detail: "The Mac closed the screen sharing session."))
        rig.sessions.value[0].finish(.remoteClosed(detail: "words from the library"))
        #expect(await settles { rig.session.state == closed })

        await quietPeriod()
        #expect(rig.connects.value == 1)
        #expect(rig.enginesMade == 1)
        #expect(rig.session.state == closed)

        rig.session.retry()
        #expect(await settles { rig.session.state == .live })
        await quietPeriod()
        #expect(rig.connects.value == 2)
        #expect(rig.enginesMade == 2)
        rig.session.disconnect()
    }

    // MARK: Leaving and returning

    enum Stage: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case connecting, authenticating, waitingForFirstPicture, live

        var testDescription: String { rawValue }

        var behaviour: OneTapRig.Behaviour {
            switch self {
            case .connecting: .neverAnswers
            case .authenticating: .opensThenWaits
            case .waitingForFirstPicture: .signsInWithoutAPicture
            case .live: .goesLive
            }
        }

        var state: MiniBeach.SessionState {
            switch self {
            case .connecting: .connecting
            case .authenticating: .authenticating
            case .waitingForFirstPicture: .waitingForFirstFrame
            case .live: .live
            }
        }
    }

    /// A rig that has been brought to `stage` by one `connect`. The
    /// listener is only there for the stage in which TCP is open.
    private func reach(_ stage: Stage) async throws -> (rig: OneTapRig, peer: LoopbackPeer) {
        let peer = try LoopbackPeer(.silent)
        let port = try await peer.start()
        let rig = OneTapRig(stage.behaviour)
        let target = stage == .authenticating ? EngineTarget(host: "127.0.0.1", port: Int(port)) : OneTap.nowhere
        rig.session.connect(to: target, credentials: OneTap.madeUp)
        let reached = await settles {
            rig.session.state == stage.state && rig.connects.value == 1
                && (stage != .authenticating || peer.connectionCount == 1)
        }
        #expect(reached, "did not reach \(stage)")
        return (rig, peer)
    }

    @Test(arguments: Stage.allCases)
    func leavingAndReturningStartsNoSignIn(from stage: Stage) async throws {
        let (rig, peer) = try await reach(stage)
        defer { peer.stop() }
        let connectionsBefore = peer.connectionCount

        rig.session.enterBackground()
        rig.session.enterForeground()
        #expect(await settles { rig.running.value == 0 })
        await quietPeriod()
        #expect(rig.enginesMade == 1)
        #expect(rig.connects.value == 1)
        #expect(peer.connectionCount == connectionsBefore)
        #expect(rig.session.state == OneTap.leftForeground)
        if stage == .waitingForFirstPicture || stage == .live {
            #expect(rig.sessions.value[0].calls.contains("disconnect"))
        }

        // One tap on Reconnect is one more attempt. After a live desktop it
        // signs in with the credentials that produced it. Before one, the
        // sign-in that was cut off is not repeated: the session asks first.
        rig.behaviour.value = .goesLive
        rig.session.retry()
        #expect(rig.enginesMade == 2)
        if stage == .live {
            #expect(await settles { rig.session.state == .live })
            #expect(rig.connects.value == 2)
        } else {
            #expect(await settles { rig.session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false) })
            try await Task.sleep(for: .milliseconds(500))
            #expect(rig.connects.value == 1)
            rig.session.submitCredentials(OneTap.madeUp)
            #expect(await settles { rig.session.state == .live })
            #expect(rig.connects.value == 2)
        }
        #expect(rig.enginesMade == 2)
        rig.session.disconnect()
    }

    // MARK: A refused sign-in

    @Test func aRefusedSignInWaitsAtCredentialEntryAndTheRejectedCredentialsAreNotUsedAgain() async {
        let rig = OneTapRig(.refuses)
        let refused = MiniBeach.SessionState.needsCredentials(kind: .macAccount, previousAttemptFailed: true)
        rig.session.connect(to: OneTap.nowhere, credentials: OneTap.madeUp)
        #expect(await settles { rig.session.state == refused })
        #expect(rig.connects.value == 1)

        // Nothing but submitting credentials leads on from here: not
        // waiting, not leaving and returning, and not a stray retry.
        rig.behaviour.value = .goesLive
        rig.session.enterBackground()
        rig.session.enterForeground()
        rig.session.retry()
        await quietPeriod()
        #expect(rig.connects.value == 1)
        #expect(rig.enginesMade == 1)
        #expect(rig.running.value == 0)
        #expect(rig.session.state == refused)
        #expect(rig.answers.value == [handedOver(OneTap.madeUp)])

        rig.session.submitCredentials(OneTap.secondMadeUp)
        #expect(await settles { rig.session.state == .live })
        await quietPeriod()
        #expect(rig.connects.value == 2)
        #expect(rig.enginesMade == 2)
        // The second sign-in carried what was typed after the refusal.
        #expect(rig.answers.value == [handedOver(OneTap.madeUp), handedOver(OneTap.secondMadeUp)])
        rig.session.disconnect()
    }

    // MARK: Each entry point is one attempt

    @Test func connectStartsExactlyOneAttempt() async {
        let rig = OneTapRig(.goesLive)
        #expect(await rig.goLive())
        await quietPeriod()
        #expect(rig.enginesMade == 1)
        #expect(rig.connects.value == 1)
        #expect(rig.answers.value == [handedOver(OneTap.madeUp)])
        rig.session.disconnect()
    }

    /// Connect delivered twice, as a double tap that lands before the
    /// desktop screen covers the button would deliver it.
    @Test func connectStartsExactlyOneAttemptEvenWhenItIsDeliveredTwice() async {
        let rig = OneTapRig(.goesLive)
        rig.session.connect(to: OneTap.nowhere, credentials: OneTap.madeUp)
        rig.session.connect(to: OneTap.nowhere, credentials: OneTap.secondMadeUp)
        #expect(await settles { rig.session.state == .live })
        await quietPeriod()
        #expect(rig.enginesMade == 1)
        #expect(rig.connects.value == 1)
        #expect(rig.running.value == 0)
        // The one sign-in carried what the first delivery carried.
        #expect(rig.answers.value == [handedOver(OneTap.madeUp)])
        rig.session.disconnect()
    }

    @Test func submittingCredentialsToAWaitingEngineStartsExactlyOneAttempt() async {
        let rig = OneTapRig(.goesLive)
        rig.session.connect(to: OneTap.nowhere, credentials: nil)
        #expect(await settles { rig.session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: false) })
        try? await Task.sleep(for: .milliseconds(500))
        // The engine exists and is waiting; it has not asked the library
        // for anything.
        #expect(rig.enginesMade == 1)
        #expect(rig.connects.value == 0)

        rig.session.submitCredentials(OneTap.madeUp)
        rig.session.submitCredentials(OneTap.secondMadeUp)      // the same action delivered twice
        #expect(await settles { rig.session.state == .live })
        await quietPeriod()
        #expect(rig.enginesMade == 1)
        #expect(rig.connects.value == 1)
        #expect(rig.answers.value == [handedOver(OneTap.madeUp)])
        rig.session.disconnect()
    }

    @Test func submittingCredentialsAfterARefusalStartsExactlyOneAttempt() async {
        let rig = OneTapRig(.refuses)
        rig.session.connect(to: OneTap.nowhere, credentials: OneTap.madeUp)
        #expect(await settles { rig.session.state == .needsCredentials(kind: .macAccount, previousAttemptFailed: true) })

        rig.behaviour.value = .goesLive
        rig.session.submitCredentials(OneTap.secondMadeUp)
        rig.session.submitCredentials(OneTap.madeUp)            // the same action delivered twice
        #expect(await settles { rig.session.state == .live })
        await quietPeriod()
        #expect(rig.enginesMade == 2)
        #expect(rig.connects.value == 2)
        #expect(rig.answers.value == [handedOver(OneTap.madeUp), handedOver(OneTap.secondMadeUp)])
        rig.session.disconnect()
    }

    @Test func retryStartsExactlyOneAttemptEvenWhenItIsDeliveredTwice() async {
        let rig = OneTapRig(.goesLive)
        #expect(await rig.goLive())
        rig.sessions.value[0].finish(.connectionLost(detail: "words from the library"))
        #expect(await settles { rig.session.state == .disconnected(.connectionLost(detail: "The Mac stopped responding.")) })

        rig.session.retry()
        rig.session.retry()
        #expect(await settles { rig.session.state == .live })
        await quietPeriod()
        #expect(rig.enginesMade == 2)
        #expect(rig.connects.value == 2)
        rig.session.disconnect()
    }

    /// Retry and Reconnect are only on screen when the session is
    /// disconnected. Anywhere else `retry()` does nothing.
    @Test(arguments: Stage.allCases)
    func retryDoesNothingWhileAnAttemptIsUnderWay(at stage: Stage) async throws {
        let (rig, peer) = try await reach(stage)
        defer { peer.stop() }

        rig.session.retry()
        try await Task.sleep(for: .milliseconds(500))
        #expect(rig.enginesMade == 1)
        #expect(rig.connects.value == 1)
        #expect(rig.session.state == stage.state)
        rig.session.disconnect()
    }

    @Test(arguments: Stage.allCases)
    func disconnectLeavesNoAttemptRunningAndStartsNone(from stage: Stage) async throws {
        let (rig, peer) = try await reach(stage)
        defer { peer.stop() }
        let connectionsBefore = peer.connectionCount

        rig.session.disconnect()
        #expect(rig.session.state == .disconnected(.userRequested))
        // The call to the back end has returned, the connection it opened
        // is closed, and a session it handed over has been closed.
        #expect(await settles { rig.running.value == 0 })
        if stage == .authenticating {
            #expect(await settles { peer.clientClosures == 1 })
        }
        if stage == .waitingForFirstPicture || stage == .live {
            #expect(await settles { rig.sessions.value[0].calls.contains("disconnect") })
        }

        await quietPeriod()
        #expect(rig.enginesMade == 1)
        #expect(rig.connects.value == 1)
        #expect(rig.running.value == 0)
        #expect(peer.connectionCount == connectionsBefore)
        #expect(rig.session.state == .disconnected(.userRequested))
    }
}

// MARK: - The session the app runs with

@MainActor
struct TheAppsSessionTests {
    /// Asked of the app's own session, not of a copy of its settings: it
    /// never signs in by itself. With retry delays in `MiniBeachApp` this
    /// fails whatever else still passes.
    @Test func theAppsSessionNeverSignsInByItself() {
        #expect(MiniBeachApp.makeSession().reconnectsAutomatically == false)

        // The session of offline UI test mode is put together by the same
        // code, so the UI tests' count of sign-ins is a count for the app's
        // settings and not for a copy of them.
        let offline = MiniBeachApp.makeOfflineTestSession(makeEngine: { FakeEngine() })
        #expect(offline.reconnectsAutomatically == false)

        // The property does tell the two kinds of session apart.
        #expect(MiniBeach.RemoteSession(retryDelays: [.seconds(1)], makeEngine: { FakeEngine() }).reconnectsAutomatically)
        #expect(!MiniBeach.RemoteSession(retryDelays: [], makeEngine: { FakeEngine() }).reconnectsAutomatically)
        #expect(MiniBeach.RemoteSession(makeEngine: { FakeEngine() }).reconnectsAutomatically,
                "the initialiser's default has retry delays, so the app must pass none")
    }
}

// MARK: - What the screen says

struct ConnectionEndedWordingTests {
    /// With no retry delays nothing tried to reconnect, so the card must
    /// not say that reconnecting failed.
    @Test func theCardForAnEndedConnectionDoesNotClaimAReconnectWasTried() {
        let message = DesktopScreen.connectionEndedMessage(macName: "Mac mini")
        #expect(message == "The connection to Mac mini ended. Tap Reconnect to sign in again.")
        #expect(!message.localizedCaseInsensitiveContains("could not reconnect"))
    }
}
