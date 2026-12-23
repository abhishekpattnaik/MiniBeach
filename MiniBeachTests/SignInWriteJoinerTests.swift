import Foundation
import Network
import Testing
@testable import MiniBeach

/// The one change made to the sign-in exchange: the method choice leaves in
/// the same write as the message after it. These tests use no credentials
/// and connect only to a listener created inside the test itself.
struct SignInWriteJoinerTests {
    static let version = Data("RFB 003.889\n".utf8)
    static let choice = Data([SignInWriteJoiner.srpMethodChoice])
    /// Stand-in for the first sign-in message: same shape (a length prefix
    /// starting with zero bytes), made-up contents.
    static let firstMessage = Data([0, 0, 0, 6, 1, 2, 3, 4, 5, 6])

    @Test func methodChoiceIsHeldAndLeavesWithTheNextWrite() {
        var joiner = SignInWriteJoiner()
        #expect(joiner.next(Self.version) == Self.version)
        #expect(joiner.next(Self.choice) == nil)                       // held
        #expect(joiner.next(Self.firstMessage) == Self.choice + Self.firstMessage)
        // Everything afterwards passes straight through, including a lone 36.
        #expect(joiner.next(Self.choice) == Self.choice)
        #expect(joiner.next(Self.firstMessage) == Self.firstMessage)
    }

    @Test func onlyTheSecondWriteIsEverHeld() {
        // A lone 36 as the very first write is not the method choice.
        var first = SignInWriteJoiner()
        #expect(first.next(Self.choice) == Self.choice)
        #expect(first.next(Self.choice) == nil)
        #expect(first.next(Self.firstMessage) == Self.choice + Self.firstMessage)

        // As the third write it is not held either.
        var third = SignInWriteJoiner()
        #expect(third.next(Self.version) == Self.version)
        #expect(third.next(Self.firstMessage) == Self.firstMessage)
        #expect(third.next(Self.choice) == Self.choice)
    }

    @Test func otherMethodChoicesAndLongerWritesAreNeverHeld() {
        for other: UInt8 in [1, 2, 30, 33, 35] {
            var joiner = SignInWriteJoiner()
            #expect(joiner.next(Self.version) == Self.version)
            #expect(joiner.next(Data([other])) == Data([other]))
        }
        var joiner = SignInWriteJoiner()
        #expect(joiner.next(Self.version) == Self.version)
        #expect(joiner.next(Data([36, 0])) == Data([36, 0]))
    }

    @Test func bytesAreNeverChangedOrReordered() {
        var joiner = SignInWriteJoiner()
        let writes = [Self.version, Self.choice, Self.firstMessage, Data([9, 9]), Data([7])]
        let wire = writes.compactMap { joiner.next($0) }.reduce(Data(), +)
        #expect(wire == writes.reduce(Data(), +))
    }

    /// The real transport against a loopback listener owned by this test:
    /// after the method choice is "written", nothing new is on the wire
    /// until the next write, and then both arrive together and in order.
    @Test func transportPutsTheChoiceOnTheWireOnlyWithTheNextWrite() async throws {
        let server = try LoopbackRecorder()
        let port = try await server.start()
        let stream = NetworkByteStream(host: "127.0.0.1", port: port) {}
        try await stream.connect()

        try await stream.send(Self.version)
        try await server.waitForBytes(Self.version.count)
        #expect(server.received == Self.version)

        try await stream.send(Self.choice)                 // returns at once, nothing sent
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.received == Self.version)

        try await stream.send(Self.firstMessage)
        let total = Self.version.count + 1 + Self.firstMessage.count
        try await server.waitForBytes(total)
        #expect(server.received == Self.version + Self.choice + Self.firstMessage)
        // The choice and the message arrived in one delivery on loopback.
        #expect(server.deliverySizes.last == 1 + Self.firstMessage.count)

        await stream.close()
        server.stop()
    }
}

/// A TCP listener on the loopback interface that records what it receives.
final class LoopbackRecorder: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "MiniBeachTests.loopback")
    private let lock = NSLock()
    private var bytes = Data()
    private var sizes: [Int] = []
    private var connection: NWConnection?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
    }

    var received: Data { lock.lock(); defer { lock.unlock() }; return bytes }
    var deliverySizes: [Int] { lock.lock(); defer { lock.unlock() }; return sizes }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let resumed = NSLock()
            nonisolated(unsafe) var done = false
            listener.newConnectionHandler = { [self] connection in
                self.connection = connection
                connection.start(queue: queue)
                receive(on: connection)
            }
            listener.stateUpdateHandler = { [listener] state in
                resumed.lock(); defer { resumed.unlock() }
                guard !done else { return }
                switch state {
                case .ready:
                    done = true
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    done = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                lock.lock()
                bytes.append(data)
                sizes.append(data.count)
                lock.unlock()
            }
            if error == nil, !isComplete { receive(on: connection) }
        }
    }

    func waitForBytes(_ count: Int, timeout: Duration = .seconds(3)) async throws {
        let deadline = ContinuousClock.now + timeout
        while received.count < count {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func stop() {
        connection?.cancel()
        listener.cancel()
    }
}
