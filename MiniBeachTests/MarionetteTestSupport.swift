import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import Network
import RemoteDesktopCore
@testable import MiniBeach

// Shared by the Marionette adapter tests. Nothing here reaches a Mac: the
// listener is on the loopback interface and belongs to the test that makes
// it, and the "session" and "back end" are stand-ins that implement the
// library's public protocols inside the test process.

func eventually(within timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}


/// A stand-in for whatever answers on the other end: a TCP listener on the
/// loopback interface, created by the test, that sends a fixed greeting and
/// records what it is sent.
final class LoopbackPeer: @unchecked Sendable {
    enum Behaviour {
        /// Send these bytes to each connection and keep it open.
        case greet(Data)
        /// Accept and say nothing.
        case silent
        /// Accept and close at once.
        case hangUp
    }

    private let listener: NWListener
    private let behaviour: Behaviour
    private let queue = DispatchQueue(label: "MiniBeachTests.marionette.peer")
    private let lock = NSLock()
    private var bytes = Data()
    private var connections: [NWConnection] = []
    private var closedByClient = 0

    init(_ behaviour: Behaviour) throws {
        self.behaviour = behaviour
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
    }

    var received: Data { lock.withLock { bytes } }
    var connectionCount: Int { lock.withLock { connections.count } }
    /// How many connections the client has closed.
    var clientClosures: Int { lock.withLock { closedByClient } }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let resumed = OnceFlag()
            listener.newConnectionHandler = { [self] connection in
                lock.withLock { connections.append(connection) }
                connection.start(queue: queue)
                switch behaviour {
                case .greet(let greeting):
                    connection.send(content: greeting, completion: .contentProcessed { _ in })
                    receive(on: connection)
                case .silent:
                    receive(on: connection)
                case .hangUp:
                    connection.cancel()
                }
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

    func send(_ data: Data) {
        let connection = lock.withLock { connections.last }
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    /// Closes the newest connection from this side, in good order.
    func closeConnection() {
        let connection = lock.withLock { connections.last }
        connection?.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty { lock.withLock { bytes.append(data) } }
            if isComplete || error != nil {
                lock.withLock { closedByClient += 1 }
            } else {
                receive(on: connection)
            }
        }
    }

    func stop() {
        let all = lock.withLock { connections }
        for connection in all { connection.cancel() }
        listener.cancel()
    }
}

/// A once-only flag for the listener's start continuation.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}

/// Records what an engine tells the session, in order.
final class RecordingSink: EngineEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var phaseLog: [EnginePhase] = []
    private var endLog: [EngineEndReason] = []
    private var protectionLog: [StreamProtection] = []
    private var shapeLog: [CGSize?] = []
    private var hotspotLog: [CGPoint?] = []
    private var moveLog: [[Int]] = []
    private var pendingReply: (@Sendable (MacCredentials?) -> Void)?
    private let credentials: MacCredentials?

    /// - Parameter credentials: what to answer the engine's request with at
    ///   once. Nil keeps the request waiting until `answer(_:)`.
    init(credentials: MacCredentials?) {
        self.credentials = credentials
    }

    /// Every callback as a word, in the order it arrived. `note(_:)` adds
    /// to the same list, so other events can be placed among them.
    var log: [String] { lock.withLock { entries } }
    var phases: [EnginePhase] { lock.withLock { phaseLog } }
    var ends: [EngineEndReason] { lock.withLock { endLog } }
    var protections: [StreamProtection] { lock.withLock { protectionLog } }
    /// The pixel size of each pointer shape forwarded; nil for "hidden".
    var cursorShapes: [CGSize?] { lock.withLock { shapeLog } }
    var cursorHotspots: [CGPoint?] { lock.withLock { hotspotLog } }
    var pointerMoves: [[Int]] { lock.withLock { moveLog } }
    var cursorAndPointerCallbacks: Int { lock.withLock { shapeLog.count + moveLog.count } }
    var isWaitingForCredentials: Bool { lock.withLock { pendingReply != nil } }

    func note(_ entry: String) { lock.withLock { entries.append(entry) } }

    func answer(_ credentials: MacCredentials?) {
        let reply = lock.withLock { () -> (@Sendable (MacCredentials?) -> Void)? in
            defer { pendingReply = nil }
            return pendingReply
        }
        reply?(credentials)
    }

    func engineDidChangePhase(_ phase: EnginePhase) {
        lock.withLock {
            phaseLog.append(phase)
            entries.append("phase:\(phase)")
        }
    }

    func engineDidDetermineProtection(_ protection: StreamProtection) {
        lock.withLock {
            protectionLog.append(protection)
            entries.append("protection")
        }
    }

    func engineNeedsCredentials(_ kind: CredentialKind, reply: @escaping @Sendable (MacCredentials?) -> Void) {
        if let credentials {
            reply(credentials)
        } else {
            lock.withLock { pendingReply = reply }
        }
    }

    func engineDidUpdateCursor(_ cursor: RemoteCursorImage?) {
        lock.withLock {
            shapeLog.append(cursor.map { CGSize(width: $0.image.width, height: $0.image.height) })
            hotspotLog.append(cursor?.hotspot)
            entries.append(cursor == nil ? "cursor:hidden" : "cursor:shape")
        }
    }

    func engineDidMovePointer(x: Int, y: Int) {
        lock.withLock {
            moveLog.append([x, y])
            entries.append("pointer")
        }
    }

    func engineDidEnd(_ reason: EngineEndReason) {
        lock.withLock {
            endLog.append(reason)
            entries.append("end")
        }
    }
}

// MARK: - Stand-ins for the library

/// A session as the library's back end would return it, with every part
/// under the test's control. It implements the library's public session
/// protocol (`Session.swift:94-123`) with the library's own public building
/// blocks: `FrameHub` for pictures, `Broadcaster` for events and the cursor,
/// and `SnapshotBuffers` for pixel buffers like the real ones.
final class FakeLibrarySession: RemoteDesktopCore.RemoteSession, InputSink, @unchecked Sendable {
    let info: SessionInfo

    private let lock = NSLock()
    private var currentState = RemoteDesktopCore.SessionState.connected
    private var currentLayout: DesktopLayout
    private var hubs: [DisplayID: FrameHub] = [:]
    private var buffers = SnapshotBuffers()
    private var callLog: [String] = []
    private var sentEvents: [InputEvent] = []
    private let eventsOut = Broadcaster<SessionEvent>()
    private let cursorOut = Broadcaster<CursorState>(replaysLatest: true, bufferingPolicy: .bufferingNewest(1))

    init(isEncrypted: Bool = true, isServerAuthenticated: Bool = true, displays: [RemoteDisplay]) {
        info = SessionInfo(backendID: "stand-in", mode: .standard, remoteName: "Stand-in", securityDescription: "",
                           isTunnelled: false, isEncrypted: isEncrypted, isServerAuthenticated: isServerAuthenticated)
        currentLayout = DesktopLayout(generation: 1, displays: displays)
        for display in displays { hubs[display.id] = FrameHub() }
        cursorOut.send(CursorState())
    }

    static func display(_ id: UInt32, width: Int, height: Int, x: Int = 0, scale: Double = 2) -> RemoteDisplay {
        RemoteDisplay(id: DisplayID(id), name: "Display", kind: .physical,
                      frameInDesktop: PixelRect(x: x, y: 0, width: width, height: height), scale: scale)
    }

    // MARK: RemoteSession

    var state: RemoteDesktopCore.SessionState { lock.withLock { currentState } }
    var layout: DesktopLayout { lock.withLock { currentLayout } }
    var capabilities: SessionCapabilities { SessionCapabilities() }
    var input: any InputSink { self }

    func events() -> AsyncStream<SessionEvent> { eventsOut.subscribe() }
    func cursor() -> AsyncStream<CursorState> { cursorOut.subscribe() }

    func frames(for display: DisplayID) -> RemoteDesktopCore.FrameMailbox {
        if let hub = lock.withLock({ hubs[display] }) { return hub.subscribe() }
        let empty = RemoteDesktopCore.FrameMailbox()
        empty.finish()
        return empty
    }

    func send(_ event: InputEvent) {
        lock.withLock {
            sentEvents.append(event)
            callLog.append("send")
        }
    }

    func suspend() async { lock.withLock { callLog.append("suspend") } }
    func resume() async { lock.withLock { callLog.append("resume") } }

    func disconnect() async {
        lock.withLock { callLog.append("disconnect") }
        finish(.userInitiated)
    }

    // MARK: Test controls

    /// The library events the engine sent, in order.
    var sent: [InputEvent] { lock.withLock { sentEvents } }
    /// "send", "suspend", "resume" and "disconnect", in the order they came.
    var calls: [String] { lock.withLock { callLog } }

    /// Publishes a picture of a display, as the library does after an
    /// update. Returns the id of the surface it is in.
    @discardableResult
    func publishPicture(on display: DisplayID) -> IOSurfaceID? {
        let prepared = lock.withLock { () -> (FrameHub, DisplayFrame)? in
            guard let hub = hubs[display], let size = currentLayout[display]?.pixelSize,
                  let surface = buffers.buffer(for: PixelRect(size: size))?.finish() else { return nil }
            return (hub, DisplayFrame(display: display, surface: surface, pixelSize: size, damage: .full(size),
                                      layoutGeneration: currentLayout.generation))
        }
        guard let (hub, frame) = prepared else { return nil }
        hub.publish(frame)
        return frame.surface.withUnsafeBuffer { IOSurfaceGetID(CVPixelBufferGetIOSurface($0)!.takeUnretainedValue()) }
    }

    /// Replaces the displays, as a layout from the Mac does: a new
    /// generation, hubs for the new displays, the old ones finished.
    func setLayout(_ displays: [RemoteDisplay]) {
        let (layout, retired) = lock.withLock { () -> (DesktopLayout, [FrameHub]) in
            var next: [DisplayID: FrameHub] = [:]
            for display in displays { next[display.id] = hubs[display.id] ?? FrameHub() }
            let retired = hubs.filter { next[$0.key] == nil }.map(\.value)
            hubs = next
            currentLayout = DesktopLayout(generation: currentLayout.generation + 1, displays: displays)
            return (currentLayout, retired)
        }
        for hub in retired { hub.finish() }
        eventsOut.send(.layoutChanged(layout))
    }

    func sendCursor(_ state: CursorState) {
        cursorOut.send(state)
    }

    /// Ends the session for a reason, as the library does: the event, then
    /// the end of every stream.
    func finish(_ reason: RemoteDesktopCore.DisconnectReason) {
        let ended = lock.withLock { () -> [FrameHub]? in
            guard !currentState.isDisconnected else { return nil }
            currentState = .disconnected(reason)
            defer { hubs.removeAll() }
            return Array(hubs.values)
        }
        guard let ended else { return }
        for hub in ended { hub.finish() }
        eventsOut.send(.stateChanged(.disconnected(reason)))
        eventsOut.finish()
        cursorOut.finish()
    }
}

/// A back end whose `connect` is whatever the test says.
struct FakeLibraryBackend: RemoteDesktopBackend {
    let descriptor = BackendDescriptor(id: "stand-in", displayName: "Stand-in", defaultPort: 5900,
                                       bonjourServiceType: nil, supportedModes: [.standard])
    let script: @Sendable (ConnectionRequest) async throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession

    func connect(_ request: ConnectionRequest) async throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession {
        try await script(request)
    }
}

/// A value shared between a test and the closures it hands out.
final class TestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
