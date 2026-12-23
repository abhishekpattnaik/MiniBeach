import Foundation
import Network
import os
import RemoteDesktopCore

/// Why the TCP connection to the Mac could not be opened, before it is put
/// into the library's `TransportError`.
///
/// Kept as its own small type so the translation to the library's cases is
/// one table that can be tested without a network.
enum MarionetteOpenFailure: Sendable, Equatable {
    /// iOS is blocking the connection because Local Network access is not
    /// granted to the app.
    case localNetworkDenied
    /// Nothing answered within the connect timeout.
    case timedOut
    /// The Mac answered and refused the port.
    case refused
    /// The Mac's name could not be resolved.
    case nameNotFound
    /// There is no network route to the address.
    case noRoute
    /// Any other failure. The number is a POSIX error code, kept so a report
    /// can name it; it says nothing about the Mac or the user.
    case other(code: Int32)

    /// A short sentence for the user. Never contains an address or a name.
    var summary: String {
        switch self {
        case .localNetworkDenied: "Local Network access is turned off for MiniBeach."
        case .timedOut: "The Mac did not answer in time."
        case .refused: "The Mac refused the connection. Screen Sharing may be turned off."
        case .nameNotFound: "The Mac's name could not be found on this network."
        case .noRoute: "There is no network route to the Mac."
        case .other(let code):
            code == 0 ? "The connection could not be opened." : "The connection could not be opened (error \(code))."
        }
    }

    /// The library's case for this failure (`Transport.swift:22-31`). What
    /// the back end makes of each is in `AppleScreenSharingBackend.swift:428-437`:
    /// `.localNetworkDenied` and `.timedOut` keep their meaning, and
    /// `.unreachable` and `.other` both become "unreachable".
    var transportError: TransportError {
        switch self {
        case .localNetworkDenied: .localNetworkDenied
        case .timedOut: .timedOut
        case .refused, .nameNotFound, .noRoute: .unreachable(detail: summary)
        case .other: .other(detail: summary)
        }
    }

    init(_ error: NWError) {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: self = .refused
            case .ETIMEDOUT: self = .timedOut
            case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN, .EHOSTDOWN, .EADDRNOTAVAIL: self = .noRoute
            default: self = .other(code: code.rawValue)
            }
        case .dns:
            self = .nameNotFound
        default:
            self = .other(code: 0)
        }
    }
}

/// How the library reaches the Mac: one direct TCP connection, made here.
///
/// The Apache-licensed part of the library that MiniBeach vendors has no
/// network code of its own. It asks a `TransportProvider` (`Transport.swift:112-121`)
/// for a byte stream and does everything else on top of it.
///
/// Three properties of this provider are part of MiniBeach's security rules,
/// not conveniences:
///
/// - `isTunnelled` is always false. The back end switches its own "the
///   session must be encrypted" check off for a provider that says it is a
///   tunnel (`AppleScreenSharingBackend.swift:155-156`), on the reasoning that
///   the tunnel encrypts. MiniBeach has no tunnel, so the check stays on.
/// - `supportsDatagrams` is always false, and asking for a datagram channel
///   fails. Without datagrams the back end cannot choose its High Performance
///   mode (`AppleScreenSharingBackend.swift:379-380`), whose pictures travel
///   over UDP outside the connection this engine checks.
/// - It opens one stream and no more. The back end makes up to three sign-in
///   attempts, each on a new connection (`AppleScreenSharingBackend.swift:124-134`).
///   The second request for a stream is refused here, so a sign-in the Mac
///   turned down is never followed by another connection to it, and the
///   engine learns from `refusedSecondStream` that it was turned down.
final class MarionetteTransport: TransportProvider, Sendable {
    let peer: Endpoint
    private let onOpen: @Sendable () -> Void

    private struct State {
        var stream: MarionetteByteStream?
        var opensRequested = 0
        var isClosed = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameter onOpen: called once, at the moment the TCP connection
    ///   opens and before the library sends or reads anything.
    init(host: String, port: UInt16, onOpen: @escaping @Sendable () -> Void) {
        peer = Endpoint(host: host, port: port)
        self.onOpen = onOpen
    }

    var isTunnelled: Bool { false }
    var supportsDatagrams: Bool { false }

    /// True once the library has asked for a second stream, which it does
    /// only after the Mac refused the sign-in made on the first
    /// (`AppleScreenSharingBackend.swift:199-207`).
    var refusedSecondStream: Bool { state.withLock { $0.opensRequested > 1 } }

    /// The last failure of the connection, in words chosen here and safe to
    /// show. Nil if there was none.
    var failureSummary: String? { state.withLock { $0.stream }?.failureSummary }

    func openStream(port: UInt16) async throws -> any ByteStream {
        let stream: MarionetteByteStream? = state.withLock { state in
            state.opensRequested += 1
            guard state.opensRequested == 1, !state.isClosed else { return nil }
            let stream = MarionetteByteStream(host: peer.host, port: port, onReady: onOpen)
            state.stream = stream
            return stream
        }
        // The back end reports this as "cancelled"
        // (`AppleScreenSharingBackend.swift:429`) and makes no further attempt.
        guard let stream else { throw CancellationError() }
        try await stream.connect()
        return stream
    }

    func openDatagramChannel(_ options: DatagramOptions) async throws -> any DatagramChannel {
        throw TransportError.unsupported(detail: "MiniBeach does not use datagram channels.")
    }

    /// Closes the connection without waiting, whatever the library is doing
    /// with it. Also stops a stream from being opened later. Safe to call
    /// more than once.
    func closeNow() {
        let stream = state.withLock { state -> MarionetteByteStream? in
            state.isClosed = true
            return state.stream
        }
        stream?.closeNow()
    }
}

/// The TCP connection that carries one Screen Sharing session, as the
/// library's `ByteStream` (`Transport.swift:47-57`).
///
/// What it adds to a plain connection:
///
/// - It never follows a system SOCKS proxy (`preferNoProxies`), so the
///   desktop stream cannot be routed through a third machine by a proxy
///   setting.
/// - Small writes are not held back (`noDelay`): an input event is a few
///   bytes and must leave at once.
/// - TCP keepalive is on, with the timing of the library's own transport:
///   a Mac that has vanished is found by TCP in about ninety seconds
///   (30 s idle, then 6 probes 10 s apart). That is only the backstop. An
///   open session is ended by the library itself after fifteen seconds
///   without a byte from the Mac (`ARDSessionCore.swift:78-80`, `:305-314`),
///   and a sign-in by the engine's own limit.
/// - Opening the connection has one bounded timeout and reports distinct
///   failures.
/// - A Local Network denial is detected from the path's own reason, as
///   Apple's TN3179 describes, and not from an error number.
///
/// The contract, as the library uses it:
///
/// - `read(upTo:)` returns between 1 and `maxLength` bytes, or nil at the end
///   of the stream. The library reads from one task at a time
///   (`ARDConnection.swift:503-513`).
/// - `write(_:)` returns once the bytes have been handed to the network
///   stack, which is what applies back-pressure.
/// - `close()` ends a waiting read and every later one, and may be called
///   any number of times. This is how the library interrupts a read: its
///   time limits and its own cancellation both close the stream
///   (`AppleScreenSharingBackend.swift:530-560`), so a read here does not
///   watch for task cancellation itself. Opening the connection does.
///
/// Threading: every mutable property is touched only on `queue`, which is
/// also the queue Network.framework calls back on. The async methods hop
/// onto it and wait with a continuation. That is what makes the class safe
/// to share, and why it is marked `@unchecked Sendable`.
///
/// Reading is pull-based: bytes are taken from the socket only while the
/// library is waiting for some. When the library stops reading, the kernel's
/// receive window fills and the Mac slows down, so nothing piles up here.
///
/// Nothing in this file changes, delays or joins what the library writes.
/// The library already sends the sign-in method and its first message in one
/// write (`ARDConnection.swift:297-307`).
final class MarionetteByteStream: ByteStream, @unchecked Sendable {
    private enum Phase { case idle, connecting, ready, closed }

    /// How an open stream came to its end.
    private enum Ending {
        /// The Mac closed its side in good order.
        case endOfStream
        case failed(TransportError)
    }

    /// The time limits below are the ones the library's authors use in
    /// their own TCP transport, which is not vendored: upstream
    /// `Packages/RemoteDesktopTransport/Sources/RemoteDesktopTransport/TCPByteStream.swift:25-29`
    /// and `:45-49` at the pinned commit. None of them was measured by
    /// MiniBeach.
    ///
    /// Opening: a sleeping Mac mini with "Wake for network access" accepts
    /// TCP only once it is fully awake, which upstream measured as 9 to 11
    /// seconds after the first attempt (upstream
    /// `Docs/protocol/apple-screen-sharing.md`, "Network wake"). Looking the
    /// name up comes on top of that. The cost of allowing for it is that a
    /// wrong address, a network with no route and a Local Network denial
    /// are also reported only after this long; Cancel is on screen
    /// throughout.
    private static let connectTimeout: TimeInterval = 30
    /// Keepalive: the first probe after 30 s without a packet, then one
    /// every 10 s, giving up after 6. Upstream notes that 15 s / 5 s / 3
    /// ended healthy idle sessions over power-saving Wi-Fi.
    private static let keepaliveIdleSeconds = 30
    private static let keepaliveIntervalSeconds = 10
    private static let keepaliveProbeCount = 6

    private let host: String
    private let port: UInt16
    private let onReady: @Sendable () -> Void
    private let queue = DispatchQueue(label: "MiniBeach.engine.network", qos: .userInitiated)
    /// Kept behind its own lock so it can be read from any thread.
    private let failure = OSAllocatedUnfairLock<String?>(initialState: nil)

    // Touched only on `queue`.
    private var phase = Phase.idle
    private var connection: NWConnection?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    /// What Network.framework last reported while it kept waiting for a
    /// route. Used to explain a timeout.
    private var waitingFailure: MarionetteOpenFailure?
    private var pendingRead: CheckedContinuation<Data?, Error>?
    /// Set when the stream has ended or failed. A read made afterwards gets
    /// this at once.
    private var ending: Ending?

    init(host: String, port: UInt16, onReady: @escaping @Sendable () -> Void) {
        self.host = host
        self.port = port
        self.onReady = onReady
    }

    /// The last transport failure, in words safe to show. Nil if none.
    var failureSummary: String? { failure.withLock { $0 } }

    // MARK: Opening

    /// Opens the connection. Throws a `TransportError` when it cannot be
    /// opened, and `CancellationError` when the task is cancelled or the
    /// stream is closed first; the back end reports that as "cancelled".
    func connect() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { self.beginConnecting(continuation) }
            }
        } onCancel: {
            closeNow()
        }
    }

    // MARK: ByteStream

    func read(upTo maxLength: Int) async throws -> Data? {
        guard maxLength > 0 else { throw TransportError.other(detail: "A read of no bytes was asked for.") }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
            queue.async { self.beginRead(upTo: maxLength, continuation) }
        }
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { self.beginWrite(data, continuation) }
        }
    }

    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.closeOnQueue()
                continuation.resume()
            }
        }
    }

    // `isMetered` keeps the protocol's default (nil). The library reads it
    // only to choose a media profile for its High Performance mode
    // (`AppleScreenSharingBackend.swift:228-235`), which MiniBeach never enters.

    /// Closes without waiting. Used by the engine when it stops, so the
    /// socket is shut even while the library is busy with something else.
    func closeNow() {
        queue.async { self.closeOnQueue() }
    }

    // MARK: Connecting (on `queue`)

    private func beginConnecting(_ continuation: CheckedContinuation<Void, Error>) {
        switch phase {
        case .ready:
            continuation.resume()
            return
        case .connecting:
            continuation.resume(throwing: TransportError.other(detail: "The connection is already opening."))
            return
        case .closed:
            continuation.resume(throwing: CancellationError())
            return
        case .idle:
            break
        }
        guard port != 0, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            failConnecting(.other(code: 0), continuation)
            return
        }

        let tcp = NWProtocolTCP.Options()
        // Input events are a few bytes each and must not wait to be bundled.
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = Self.keepaliveIdleSeconds
        tcp.keepaliveInterval = Self.keepaliveIntervalSeconds
        tcp.keepaliveCount = Self.keepaliveProbeCount
        // No limit of this file's own on retransmission
        // (`connectionDropTime`). Whether a silent Mac is gone is the
        // library's decision, after fifteen seconds; a shorter limit here
        // would end sessions the library still counts as healthy.
        tcp.connectionTimeout = Int(Self.connectTimeout)

        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.preferNoProxies = true
        parameters.serviceClass = .responsiveData

        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        self.connection = connection
        phase = .connecting
        connectContinuation = continuation
        connection.stateUpdateHandler = { [weak self] state in self?.stateChanged(state) }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in self?.connectTimedOut() }
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            guard phase == .connecting else { return }
            phase = .ready
            // Before resuming the library, so the engine already knows the
            // TCP connection is open when the first handshake byte moves.
            onReady()
            finishConnecting(throwing: nil)

        case .waiting(let error):
            guard phase == .connecting else { return }
            // TN3179: a Local Network denial shows up as a waiting
            // connection whose path gives this reason. The accompanying
            // error number varies, so it is not consulted.
            //
            // It is not reported at once. On the first run the same reason
            // is expected while the system's permission prompt is still on
            // screen (read from Apple's guidance; not yet seen on a device),
            // and failing here would put an error next to the prompt. The
            // connection is left waiting: if access is granted it goes
            // ahead, and if not, the timeout below reports the denial.
            if connection?.currentPath?.unsatisfiedReason == .localNetworkDenied {
                waitingFailure = .localNetworkDenied
                return
            }
            let reported = MarionetteOpenFailure(error)
            if reported == .refused {
                // A definite answer from the Mac; waiting would not change it.
                failConnecting(.refused)
            } else {
                // No route yet. Network.framework retries when the path
                // changes (a VPN coming up, Wi-Fi joining); the timeout
                // below ends the wait and reports this reason.
                waitingFailure = reported
            }

        case .failed(let error):
            switch phase {
            case .connecting: failConnecting(MarionetteOpenFailure(error))
            case .ready: streamEnded(.failed(Self.streamError(for: error)))
            case .idle, .closed: break
            }

        case .cancelled:
            // Only this class cancels the connection, and it clears the
            // handler first, so this is not expected. Handled for safety.
            if phase == .connecting { closeOnQueue() }

        case .setup, .preparing:
            break

        @unknown default:
            break
        }
    }

    private func connectTimedOut() {
        guard phase == .connecting else { return }
        failConnecting(waitingFailure ?? .timedOut)
    }

    private func failConnecting(_ reason: MarionetteOpenFailure, _ continuation: CheckedContinuation<Void, Error>? = nil) {
        phase = .closed
        failure.withLock { $0 = reason.summary }
        discardConnection()
        if let continuation {
            continuation.resume(throwing: reason.transportError)
        } else {
            finishConnecting(throwing: reason.transportError)
        }
    }

    private func finishConnecting(throwing error: Error?) {
        guard let continuation = connectContinuation else { return }
        connectContinuation = nil
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    private func discardConnection() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    // MARK: Reading (on `queue`)

    private func beginRead(upTo maximum: Int, _ continuation: CheckedContinuation<Data?, Error>) {
        switch phase {
        case .ready:
            break
        case .closed:
            // "Pending and later reads end" (`Transport.swift:52-53`).
            continuation.resume(returning: nil)
            return
        case .idle, .connecting:
            continuation.resume(throwing: TransportError.other(detail: "The connection is not open."))
            return
        }
        if let ending {
            finish(continuation, with: ending)
            return
        }
        // The library reads one piece at a time from a single task. Two
        // reads at once would mean the byte stream is being shared, and
        // serving them in either order would corrupt it.
        guard pendingRead == nil, let connection else {
            continuation.resume(throwing: TransportError.other(detail: "Overlapping reads on one connection."))
            return
        }
        pendingRead = continuation
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
            self.received(data, isComplete: isComplete, error: error)
        }
    }

    private func received(_ data: Data?, isComplete: Bool, error: NWError?) {
        // After a local close the waiting read has already been released.
        guard phase == .ready, let read = pendingRead else { return }
        if let error {
            noteEnding(.failed(Self.streamError(for: error)))
        } else if isComplete {
            noteEnding(.endOfStream)
        }
        pendingRead = nil
        if let data, !data.isEmpty {
            // Bytes that came with the end are delivered first; the next
            // read reports the end itself.
            read.resume(returning: data)
        } else if let ending {
            finish(read, with: ending)
        } else {
            // Neither bytes nor an end: nothing the contract allows to be
            // returned. Not expected from a TCP connection.
            noteEnding(.failed(.other(detail: "The connection failed.")))
            read.resume(throwing: TransportError.other(detail: "The connection failed."))
        }
    }

    private func finish(_ read: CheckedContinuation<Data?, Error>, with ending: Ending) {
        switch ending {
        case .endOfStream: read.resume(returning: nil)
        case .failed(let error): read.resume(throwing: error)
        }
    }

    // MARK: Writing (on `queue`)

    private func beginWrite(_ data: Data, _ continuation: CheckedContinuation<Void, Error>) {
        guard phase == .ready, let connection else {
            continuation.resume(throwing: TransportError.closed)
            return
        }
        if case .failed(let error) = ending {
            continuation.resume(throwing: error)
            return
        }
        connection.send(content: data, completion: .contentProcessed { error in
            guard let error else {
                continuation.resume()
                return
            }
            if self.phase == .closed {
                continuation.resume(throwing: TransportError.closed)
            } else {
                let failure = Self.streamError(for: error)
                self.streamEnded(.failed(failure))
                continuation.resume(throwing: failure)
            }
        })
    }

    // MARK: Ending and close (on `queue`)

    /// Records how the stream ended, once. The first cause is the one kept.
    private func noteEnding(_ newEnding: Ending) {
        guard ending == nil else { return }
        ending = newEnding
        let summary = switch newEnding {
        case .endOfStream: "The Mac closed the connection."
        case .failed(let error): Self.summary(of: error)
        }
        failure.withLock { $0 = summary }
    }

    /// A stream failure in words written in this file. The library's own
    /// wording for its cases (`Transport.swift:35-43`) is not used, so the
    /// text shown never depends on the library.
    private static func summary(of error: TransportError) -> String {
        switch error {
        case .timedOut: "The Mac stopped responding."
        case .closed: "The connection to the Mac was reset."
        case .unreachable(let detail), .other(let detail): detail
        default: "The connection failed."
        }
    }

    /// The open connection failed underneath the library. A waiting read is
    /// told now; a later read or write gets the same error.
    private func streamEnded(_ newEnding: Ending) {
        guard phase == .ready else { return }
        noteEnding(newEnding)
        if let read = pendingRead, let ending {
            pendingRead = nil
            finish(read, with: ending)
        }
    }

    private func closeOnQueue() {
        guard phase != .closed else { return }
        phase = .closed
        discardConnection()
        if let read = pendingRead {
            pendingRead = nil
            read.resume(returning: nil)
        }
        // A stream closed while it was still opening was abandoned by the
        // engine or by the library's own cancellation.
        finishConnecting(throwing: CancellationError())
    }

    // MARK: Error translation

    /// A failure of an open connection as the library's `TransportError`.
    /// The text is written here and names no machine.
    ///
    /// The case decides how the session that owns the connection ends.
    /// `.closed` is the Mac ending it: the library turns that into "closed
    /// by peer" (`ARDError.swift:48`) and the session ends as closed by the
    /// Mac, which is not recoverable (`ARDSessionCore.swift:1310`,
    /// `Errors.swift:116-121`). Every other case ends it as "connection
    /// lost", which is recoverable (`ARDSessionCore.swift:1311`).
    ///
    /// Which error numbers count as the Mac ending it is taken from the
    /// library's own transport, which is not vendored: `map(_:)` in upstream
    /// `Packages/RemoteDesktopTransport/Sources/RemoteDesktopTransport/TCPByteStream.swift:262-280`
    /// at the pinned commit. A reset is among them. `ECONNABORTED` is not:
    /// there it is an ordinary failure, and so it is here.
    static func streamError(for error: NWError) -> TransportError {
        switch error {
        case .posix(.ETIMEDOUT):
            .timedOut
        case .posix(.ECONNRESET), .posix(.EPIPE), .posix(.ENOTCONN), .posix(.ECANCELED):
            .closed
        case .posix(.ECONNABORTED):
            .other(detail: "The connection to the Mac was aborted.")
        case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN):
            .unreachable(detail: "The network path to the Mac was lost.")
        case .posix(let code):
            .other(detail: "The connection failed (error \(code.rawValue)).")
        default:
            .other(detail: "The connection failed.")
        }
    }
}
