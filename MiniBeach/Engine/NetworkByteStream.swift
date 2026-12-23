import Foundation
import Network
import os
import RFBProtocol
import RFBTransport

/// Why the TCP connection to the Mac could not be opened.
///
/// `NetworkByteStream.connect()` throws these. The library calls `connect()`
/// from `TransportSession.connect()` and lets its error pass through
/// unchanged, so the engine can tell the cases apart without guessing from
/// an error number.
enum NetworkConnectFailure: Error, Sendable, Equatable {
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
    /// The engine closed the stream while it was still connecting.
    case closedLocally
    /// Any other failure. The number is a POSIX error code, kept so a
    /// report can name it; it says nothing about the Mac or the user.
    case other(code: Int32)

    /// A short sentence for the user. Never contains an address or a name.
    var summary: String {
        switch self {
        case .localNetworkDenied: "Local Network access is turned off for MiniBeach."
        case .timedOut: "The Mac did not answer in time."
        case .refused: "The Mac refused the connection. Screen Sharing may be turned off."
        case .nameNotFound: "The Mac's name could not be found on this network."
        case .noRoute: "There is no network route to the Mac."
        case .closedLocally: "The connection was closed before it opened."
        case .other(let code): code == 0 ? "The connection could not be opened." : "The connection could not be opened (error \(code))."
        }
    }
}

/// The TCP connection that carries one Screen Sharing session, given to the
/// library as its `RFBConnection`.
///
/// The library has its own `TCPConnection`. This one is used instead because
/// MiniBeach needs four things that one does not offer:
///
/// - It never follows a system SOCKS proxy (`preferNoProxies`), so the
///   desktop stream cannot be routed through a third machine by a proxy
///   setting.
/// - TCP keepalive is tuned so a Mac that has vanished is noticed in about
///   eleven seconds (5 s idle, then 3 probes 2 s apart) instead of about
///   eighty, and unacknowledged data is given up on after the same time.
/// - Opening the connection has one bounded timeout and reports distinct
///   failures.
/// - A Local Network denial is detected from the path's own reason, as Apple's
///   TN3179 describes, and not from an error number.
///
/// Threading: every mutable property is touched only on `queue`, which is
/// also the queue Network.framework calls back on. The async methods hop
/// onto it and wait with a continuation. That is what makes the class safe
/// to share, and why it is marked `@unchecked Sendable`.
///
/// Reading is pull-based: bytes are taken from the socket only while the
/// library is waiting for some. When the library stops reading because the
/// decoder is behind, the kernel's receive window fills and the Mac slows
/// down, so nothing piles up in memory here.
/// Sends the sign-in method choice and the first sign-in message as one
/// write instead of two.
///
/// Why: with the SRP method (security type 36) the library writes the
/// one-byte method choice, then the first SRP message, as separate writes.
/// On the first live attempt against macOS 27.3 the Mac's Screen Sharing
/// service read the choice on its own, and then treated the first bytes of
/// the SRP message as a second method choice with value 0 and closed the
/// connection, before any credential was checked. The library already joins
/// these two for its other Mac sign-in method for the same reason
/// (`TransportSession.swift:4061-4065`), and a second independent client
/// documents the same Mac behaviour.
///
/// What it does not guarantee: TCP is a byte stream, so one write is not
/// promised to arrive in one read. Joining makes the two parts leave in one
/// segment, which is the most the sender controls. Whether that is enough
/// over Wi-Fi or a VPN has to be tested there.
///
/// Scope: only the second write of a connection (the first is the protocol
/// version line), and only when it is exactly the byte 36. Nothing else is
/// ever held, delayed or changed, and the bytes themselves are not altered,
/// so the sign-in method and everything the library sends are the same as
/// before; only the write boundary moves.
struct SignInWriteJoiner {
    /// RFB security type 36, Apple's SRP sign-in.
    static let srpMethodChoice: UInt8 = 36

    private var writesSeen = 0
    private var held: Data?

    /// Returns the bytes to put on the wire now, or nil when `data` is being
    /// held to go out with the next write.
    mutating func next(_ data: Data) -> Data? {
        defer { writesSeen += 1 }
        if let held {
            self.held = nil
            return held + data
        }
        if writesSeen == 1, data.count == 1, data.first == Self.srpMethodChoice {
            held = data
            return nil
        }
        return data
    }
}

final class NetworkByteStream: RFBConnection, @unchecked Sendable {
    private enum Phase { case idle, connecting, ready, closed }

    private struct PendingRead: Sendable {
        let minimum: Int
        let maximum: Int
        let continuation: CheckedContinuation<Data, Error>
    }

    /// Long enough for a sleeping Mac to wake its network interface, short
    /// enough that a wrong address is reported while the user is still
    /// looking at the screen.
    private static let connectTimeout: TimeInterval = 12
    private static let keepaliveIdleSeconds = 5
    private static let keepaliveIntervalSeconds = 2
    private static let keepaliveProbeCount = 3
    private static let receiveChunk = 256 * 1024
    private static let largestReceive = 4 * 1024 * 1024
    private static let compactionThreshold = 256 * 1024

    private let host: String
    private let port: UInt16
    private let onReady: @Sendable () -> Void
    private let queue = DispatchQueue(label: "MiniBeach.engine.network", qos: .userInitiated)
    /// The last transport failure in words chosen here, for the engine's
    /// error detail. Kept behind its own lock so it can be read from any
    /// thread, including from `onReady`.
    private let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// When bytes last arrived from the Mac (uptime ns, the clock
    /// `Diagnostics.now()` uses); zero until the first. A time only.
    private let lastReceived = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    // Touched only on `queue`.
    private var phase = Phase.idle
    private var connection: NWConnection?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    /// What Network.framework last reported while it kept waiting for a
    /// route. Used to explain a timeout.
    private var waitingFailure: NetworkConnectFailure?
    private var buffer = Data()
    private var offset = 0
    private var pendingRead: PendingRead?
    private var receiveInFlight = false
    /// Set when the stream has ended or failed. Buffered bytes are still
    /// served first; a read that needs more than is left throws this.
    private var terminalError: VNCProtocolError?
    private var disconnectHandler: (@Sendable (VNCProtocolError) -> Void)?
    /// Joins the sign-in method choice to the message that follows it.
    private var signInJoiner = SignInWriteJoiner()

    /// - Parameter onReady: called once, on the stream's own queue, at the
    ///   moment the TCP connection opens and before the library sends or
    ///   reads anything.
    init(host: String, port: UInt16, onReady: @escaping @Sendable () -> Void) {
        self.host = host
        self.port = port
        self.onReady = onReady
    }

    /// The last transport failure, in words safe to show. Nil if none.
    var failureSummary: String? { failure.withLock { $0 } }

    /// When bytes last arrived from the Mac; zero if none have. The engine
    /// uses it to tell a Mac that has gone silent from one that is still
    /// sending a large update.
    var lastReceivedAt: UInt64 { lastReceived.withLock { $0 } }

    // MARK: RFBConnection

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { self.beginConnecting(continuation) }
        }
    }

    func read(exactly count: Int) async throws -> Data {
        guard count >= 0 else { throw VNCProtocolError.protocolViolation("Negative read length") }
        guard count > 0 else { return Data() }
        return try await read(minimum: count, maximum: count)
    }

    func read(upTo maxCount: Int) async throws -> Data {
        guard maxCount > 0 else { throw VNCProtocolError.protocolViolation("Read length must be positive") }
        return try await read(minimum: 1, maximum: maxCount)
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { self.write(data, continuation) }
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

    func setDisconnectHandler(_ handler: (@Sendable (VNCProtocolError) -> Void)?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // A closed stream reports nothing further.
                self.disconnectHandler = self.phase == .closed ? nil : handler
                continuation.resume()
            }
        }
    }

    // `pathCharacteristics()` and `remoteEndpointHost()` keep the protocol's
    // defaults (nil). The library only uses them for its UDP media path,
    // which MiniBeach never asks for, and for its own log lines; leaving
    // them nil keeps the Mac's address out of those lines.

    // MARK: Engine side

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
            continuation.resume(throwing: VNCProtocolError.protocolViolation("Connection is already opening"))
            return
        case .closed:
            continuation.resume(throwing: NetworkConnectFailure.closedLocally)
            return
        case .idle:
            break
        }
        guard port != 0, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            phase = .closed
            continuation.resume(throwing: NetworkConnectFailure.other(code: 0))
            return
        }

        let tcp = NWProtocolTCP.Options()
        // Input events are a few bytes each and must not wait to be bundled.
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = Self.keepaliveIdleSeconds
        tcp.keepaliveInterval = Self.keepaliveIntervalSeconds
        tcp.keepaliveCount = Self.keepaliveProbeCount
        // Keepalive only runs on an idle socket. While input is being sent
        // to a Mac that has vanished, it is this limit on retransmission
        // that ends the connection in the same eleven seconds.
        tcp.connectionDropTime = Self.keepaliveIdleSeconds + Self.keepaliveIntervalSeconds * Self.keepaliveProbeCount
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
            let reported = Self.connectFailure(for: error)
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
            case .connecting: failConnecting(Self.connectFailure(for: error))
            case .ready: streamFailed(Self.streamError(for: error))
            case .idle, .closed: break
            }

        case .cancelled:
            // Only this class cancels the connection, and it clears the
            // handler first, so this is not expected. Handled for safety.
            if phase == .connecting { failConnecting(.closedLocally) }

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

    private func failConnecting(_ reason: NetworkConnectFailure) {
        phase = .closed
        if reason != .closedLocally { failure.withLock { $0 = reason.summary } }
        discardConnection()
        finishConnecting(throwing: reason)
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

    private func read(minimum: Int, maximum: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                self.begin(PendingRead(minimum: minimum, maximum: maximum, continuation: continuation))
            }
        }
    }

    private func begin(_ read: PendingRead) {
        guard phase == .ready else {
            read.continuation.resume(throwing: VNCProtocolError.connectionClosed)
            return
        }
        // The library reads one field at a time from a single task. Two
        // reads at once would mean the byte stream is being shared, and
        // serving them in either order would corrupt it.
        guard pendingRead == nil else {
            read.continuation.resume(throwing: VNCProtocolError.protocolViolation("Overlapping reads on one connection"))
            return
        }
        pendingRead = read
        servePendingRead()
    }

    private func servePendingRead() {
        guard let read = pendingRead else { return }
        let available = buffer.count - offset
        if available >= read.minimum {
            pendingRead = nil
            read.continuation.resume(returning: take(min(available, read.maximum)))
            return
        }
        if let terminalError {
            // Includes a read cut short by the end of the stream.
            pendingRead = nil
            read.continuation.resume(throwing: terminalError)
            return
        }
        receive(atLeast: read.minimum - available)
    }

    private func receive(atLeast needed: Int) {
        guard !receiveInFlight, let connection else { return }
        receiveInFlight = true
        let maximum = min(max(needed, Self.receiveChunk), Self.largestReceive)
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
            self.received(data, isComplete: isComplete, error: error)
        }
    }

    private func received(_ data: Data?, isComplete: Bool, error: NWError?) {
        receiveInFlight = false
        // After a local close the waiting read has already been released.
        guard phase == .ready else { return }
        if let data, !data.isEmpty {
            lastReceived.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
            if offset == buffer.count {
                buffer = data
                offset = 0
            } else {
                buffer.append(data)
            }
        }
        if let error {
            streamFailed(Self.streamError(for: error))
            return
        }
        if isComplete, terminalError == nil {
            terminalError = .connectionClosed
            failure.withLock { $0 = "The Mac closed the connection." }
        }
        servePendingRead()
    }

    private func take(_ count: Int) -> Data {
        if offset == 0, count == buffer.count {
            let whole = buffer
            buffer = Data()
            return whole
        }
        let start = buffer.startIndex + offset
        let result = buffer.subdata(in: start..<(start + count))
        offset += count
        if offset == buffer.count {
            buffer = Data()
            offset = 0
        } else if offset > Self.compactionThreshold {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            offset = 0
        }
        return result
    }

    // MARK: Writing (on `queue`)

    private func write(_ data: Data, _ continuation: CheckedContinuation<Void, Error>) {
        guard phase == .ready, let connection else {
            continuation.resume(throwing: VNCProtocolError.connectionClosed)
            return
        }
        // The method choice is held and goes out with the next write (see
        // `SignInWriteJoiner`). The library is told the byte was written so
        // it carries on and produces that next write.
        guard let data = signInJoiner.next(data) else {
            continuation.resume()
            return
        }
        connection.send(content: data, completion: .contentProcessed { error in
            guard let error else {
                continuation.resume()
                return
            }
            if self.phase == .closed {
                continuation.resume(throwing: VNCProtocolError.connectionClosed)
            } else {
                let failure = Self.streamError(for: error)
                self.streamFailed(failure)
                continuation.resume(throwing: failure)
            }
        })
    }

    // MARK: Failure and close (on `queue`)

    /// The open connection failed underneath the library. A waiting read
    /// gets the error once buffered bytes run out; the disconnect handler
    /// covers the case where nothing is being read at that moment.
    private func streamFailed(_ error: VNCProtocolError) {
        guard phase == .ready, terminalError == nil else { return }
        terminalError = error
        if case .ioError(let text) = error { failure.withLock { $0 = text } }
        servePendingRead()
        disconnectHandler?(error)
    }

    private func closeOnQueue() {
        guard phase != .closed else { return }
        let wasConnecting = phase == .connecting
        phase = .closed
        // A local close is not a failure: the handler is dropped unused.
        disconnectHandler = nil
        discardConnection()
        buffer = Data()
        offset = 0
        if let read = pendingRead {
            pendingRead = nil
            read.continuation.resume(throwing: VNCProtocolError.connectionClosed)
        }
        if wasConnecting { finishConnecting(throwing: NetworkConnectFailure.closedLocally) }
    }

    // MARK: Error translation

    private static func connectFailure(for error: NWError) -> NetworkConnectFailure {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: .refused
            case .ETIMEDOUT: .timedOut
            case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN, .EHOSTDOWN, .EADDRNOTAVAIL: .noRoute
            default: .other(code: code.rawValue)
            }
        case .dns:
            .nameNotFound
        default:
            .other(code: 0)
        }
    }

    /// Errors on an open connection, as the library's contract asks: an
    /// `ioError` whose text is written here and names no machine.
    private static func streamError(for error: NWError) -> VNCProtocolError {
        switch error {
        case .posix(.ETIMEDOUT):
            .ioError("The Mac stopped responding.")
        case .posix(.ECONNRESET), .posix(.EPIPE), .posix(.ENOTCONN), .posix(.ECONNABORTED):
            .ioError("The connection to the Mac was reset.")
        case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN):
            .ioError("The network path to the Mac was lost.")
        case .posix(let code):
            .ioError("The connection failed (error \(code.rawValue)).")
        default:
            .ioError("The connection failed.")
        }
    }
}
