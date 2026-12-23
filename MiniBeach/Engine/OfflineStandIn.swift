#if DEBUG
import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import os
import RemoteDesktopCore

// The library side of offline UI test mode (see `OfflineUITestMode`). Debug
// builds only: this whole file is compiled out of a Release build. It is in
// `Engine/` because it is written against the protocol library's types, and
// only this folder may know them.
//
// Everything the app does up to `MarionetteEngine`'s call of
// `session.input.send(_:)` is the real code. What is replaced is the
// library's back end and the session it returns, by the stand-ins below,
// which implement the library's public protocols (`Session.swift:94-123`,
// `:224-234`, `Input.swift:369-371`). They connect to nothing.

/// Makes the engines of offline test mode and holds the session of the
/// current attempt, so the test can make it drop.
final class OfflineStandIn: Sendable {
    static let display = DisplayID(1)
    /// A 4K display at two pixels per point: the full backing resolution a
    /// Mac sends, which is what MiniBeach's framebuffer pixels are.
    static let desktopSize = PixelSize(width: 3840, height: 2160)
    static let desktopScale = 2.0

    fileprivate let recorder: OfflineUITestRecorder
    private let current = OSAllocatedUnfairLock<OfflineStandInSession?>(initialState: nil)

    init(recorder: OfflineUITestRecorder) {
        self.recorder = recorder
        recorder.update {
            $0.desktopWidth = Self.desktopSize.width
            $0.desktopHeight = Self.desktopSize.height
        }
    }

    /// The real engine, over the stand-in back end.
    func makeEngine() -> RemoteDesktopEngine {
        MarionetteEngine(backend: OfflineStandInBackend(owner: self))
    }

    /// Ends the current stand-in session the way the library ends one whose
    /// connection was lost (`Errors.swift:105-122`).
    func dropConnection() {
        guard let session = current.withLock({ $0 }) else { return }
        recorder.update { $0.dropsPerformed += 1 }
        recorder.mark("stand-in.drop")
        session.finish(.connectionLost(detail: "offline test"))
    }

    fileprivate func opened(_ session: OfflineStandInSession) {
        current.withLock { $0 = session }
    }
}

/// The back end of offline test mode. `connect` opens no connection: it
/// never asks the request's transport for a stream.
struct OfflineStandInBackend: RemoteDesktopBackend {
    let descriptor = BackendDescriptor(id: "offline-test-stand-in", displayName: "Offline test stand-in",
                                       defaultPort: 59999, bonjourServiceType: nil, supportedModes: [.standard])
    let owner: OfflineStandIn

    func connect(_ request: ConnectionRequest) async throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession {
        let recorder = owner.recorder
        let asked = OfflineUITestSnapshot.Request(
            requiresServerAuthentication: request.options.requiresServerAuthentication,
            requiresEncryption: request.options.requiresEncryption,
            transportIsTunnelled: request.transport.isTunnelled,
            transportSupportsDatagrams: request.transport.supportsDatagrams,
            standardModeRequired: request.options.mode == .require(.standard),
            wantsClipboard: request.options.wantsClipboard,
            wantsAudio: request.options.wantsAudio)
        recorder.update {
            $0.connectCalls += 1
            $0.lastRequest = asked
        }
        recorder.mark("stand-in.connect")

        // The real back end asks for the credentials once per connection
        // (`AppleScreenSharingBackend.swift:159-177`); so does this one.
        // What it is handed is counted and then dropped.
        let prompt = SessionPrompt.credentials(CredentialRequest(context: .remoteDesktop(host: request.transport.peer.host),
                                                                 attempt: 1))
        guard case .credentials = await request.prompts.resolve(prompt) else { throw .cancelled }
        recorder.update { $0.credentialAnswers += 1 }
        guard !Task.isCancelled else { throw .cancelled }

        let session = OfflineStandInSession(recorder: recorder)
        // Like the library, the session is handed over with its first
        // picture already in it (`AppleScreenSharingBackend.swift:254-321`).
        guard session.publishTestPattern() else {
            throw .protocolViolation(detail: "offline test: no pixel buffer for the test pattern")
        }
        owner.opened(session)
        recorder.update { $0.sessionsOpened += 1 }
        recorder.mark("stand-in.session-opened")
        return session
    }
}

/// The session of offline test mode: one display showing a drawn test
/// pattern, and an input sink that records what it is sent.
final class OfflineStandInSession: RemoteDesktopCore.RemoteSession, InputSink, @unchecked Sendable {
    /// `isEncrypted` and `isServerAuthenticated` are true because this is a
    /// test double and the engine opens nothing without them. Nothing here
    /// is encrypted or authenticated: there is no connection and no Mac.
    /// The engine's refusal of a session that says false is covered by the
    /// unit tests, not by this mode.
    let info = SessionInfo(backendID: "offline-test-stand-in", mode: .standard, remoteName: "Offline Test Mac",
                           securityDescription: "none: offline test stand-in", isTunnelled: false,
                           isEncrypted: true, isServerAuthenticated: true)

    private let recorder: OfflineUITestRecorder
    private let lock = NSLock()
    private var currentState = RemoteDesktopCore.SessionState.connected
    private var buffers = SnapshotBuffers()
    private let hub = FrameHub()
    private let eventsOut = Broadcaster<SessionEvent>()
    private let cursorOut = Broadcaster<CursorState>(replaysLatest: true, bufferingPolicy: .bufferingNewest(1))

    let layout = DesktopLayout(generation: 1, displays: [
        RemoteDisplay(id: OfflineStandIn.display, name: "Offline test pattern", kind: .physical,
                      frameInDesktop: PixelRect(size: OfflineStandIn.desktopSize), scale: OfflineStandIn.desktopScale),
    ])

    init(recorder: OfflineUITestRecorder) {
        self.recorder = recorder
        // No shape and no position: the app draws its own arrow where it
        // has put the pointer.
        cursorOut.send(CursorState())
    }

    // MARK: RemoteSession

    var state: RemoteDesktopCore.SessionState { lock.withLock { currentState } }
    var capabilities: SessionCapabilities { SessionCapabilities() }
    var input: any InputSink { self }

    func events() -> AsyncStream<SessionEvent> { eventsOut.subscribe() }
    func cursor() -> AsyncStream<CursorState> { cursorOut.subscribe() }

    func frames(for display: DisplayID) -> RemoteDesktopCore.FrameMailbox {
        if display == OfflineStandIn.display { return hub.subscribe() }
        let empty = RemoteDesktopCore.FrameMailbox()
        empty.finish()
        return empty
    }

    /// Everything the adapter sends ends here and goes no further.
    func send(_ event: InputEvent) {
        recorder.record(library: Self.describe(event))
    }

    func suspend() async { recorder.mark("library.suspend") }
    func resume() async { recorder.mark("library.resume") }

    func disconnect() async {
        recorder.mark("library.disconnect")
        finish(.userInitiated)
    }

    // MARK: Controls

    /// Ends the session for a reason, as the library does: the event, then
    /// the end of every stream.
    func finish(_ reason: RemoteDesktopCore.DisconnectReason) {
        let ended = lock.withLock { () -> Bool in
            guard !currentState.isDisconnected else { return false }
            currentState = .disconnected(reason)
            return true
        }
        guard ended else { return }
        hub.finish()
        eventsOut.send(.stateChanged(.disconnected(reason)))
        eventsOut.finish()
        cursorOut.finish()
    }

    /// Publishes the one picture of this session. False if no pixel buffer
    /// could be had.
    func publishTestPattern() -> Bool {
        let size = OfflineStandIn.desktopSize
        let buffer = lock.withLock { buffers.buffer(width: size.width, height: size.height) }
        guard let buffer, OfflineTestPattern.draw(into: buffer) else { return false }
        hub.publish(DisplayFrame(display: OfflineStandIn.display, surface: .adopting(buffer), pixelSize: size,
                                 damage: .full(size), layoutGeneration: layout.generation))
        return true
    }

    private static func describe(_ event: InputEvent) -> OfflineUITestSnapshot.LibraryEvent {
        switch event {
        case .key(let key):
            return .init(kind: "key", key: key.key?.rawValue, characters: key.characters,
                         charactersIgnoringModifiers: key.charactersIgnoringModifiers,
                         modifiers: key.modifiers.rawValue, phase: key.phase == .down ? "down" : "up",
                         isRepeat: key.isRepeat)
        case .text(let text):
            return .init(kind: "text", text: text)
        case .pointer(let pointer):
            return .init(kind: "pointer", display: pointer.display.rawValue, x: pointer.position.x,
                         y: pointer.position.y, buttons: pointer.buttons.rawValue,
                         layoutGeneration: pointer.layoutGeneration)
        case .scroll(let scroll):
            return .init(kind: "scroll", modifiers: scroll.modifiers.rawValue, phase: "\(scroll.phase)",
                         display: scroll.display.rawValue, x: scroll.position.x, y: scroll.position.y,
                         layoutGeneration: scroll.layoutGeneration, deltaX: scroll.deltaX, deltaY: scroll.deltaY,
                         isPrecise: scroll.isPrecise)
        case .gesture:
            return .init(kind: "gesture")
        case .touch:
            return .init(kind: "touch")
        case .releaseAll:
            return .init(kind: "releaseAll")
        }
    }
}

/// The picture of offline test mode: drawn here, not captured from
/// anywhere. Colour bars, a grid, and words saying what it is.
enum OfflineTestPattern {
    static func draw(into buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        // 32-bit BGRX, as the library's pictures are (`SnapshotBuffers.swift:125-134`).
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
                                      bitmapInfo: bitmapInfo) else { return false }
        let w = CGFloat(width), h = CGFloat(height)

        context.setFillColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // Colour bars along the top of the picture. In a bitmap context
        // the top row is at y = height.
        let bars: [(CGFloat, CGFloat, CGFloat)] = [
            (0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0),
            (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75), (0.2, 0.2, 0.2),
        ]
        let barWidth = w / CGFloat(bars.count), barHeight = h * 0.22
        for (index, bar) in bars.enumerated() {
            context.setFillColor(red: bar.0, green: bar.1, blue: bar.2, alpha: 1)
            context.fill(CGRect(x: CGFloat(index) * barWidth, y: h - barHeight, width: barWidth + 1, height: barHeight))
        }

        // A grid, so movement of the view is visible.
        context.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.18)
        context.setLineWidth(2)
        let step: CGFloat = 240
        var x: CGFloat = 0
        while x <= w {
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: h - barHeight))
            x += step
        }
        var y: CGFloat = 0
        while y <= h - barHeight {
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: w, y: y))
            y += step
        }
        context.strokePath()

        context.setStrokeColor(red: 1, green: 0.8, blue: 0, alpha: 1)
        context.setLineWidth(12)
        context.stroke(CGRect(x: 6, y: 6, width: w - 12, height: h - 12))

        drawLine("OFFLINE TEST PATTERN", size: h * 0.11, centredAt: h * 0.50, in: context, width: w,
                 red: 1, green: 0.8, blue: 0)
        drawLine("This is not a Mac. Nothing is connected.", size: h * 0.06, centredAt: h * 0.36, in: context,
                 width: w, red: 1, green: 1, blue: 1)
        return true
    }

    private static func drawLine(_ text: String, size: CGFloat, centredAt y: CGFloat, in context: CGContext,
                                 width: CGFloat, red: CGFloat, green: CGFloat, blue: CGFloat) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let color = CGColor(colorSpace: colorSpace, components: [red, green, blue, 1]) else { return }
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color] as CFDictionary
        guard let string = CFAttributedStringCreate(nil, text as CFString, attributes) else { return }
        let line = CTLineCreateWithAttributedString(string)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.textPosition = CGPoint(x: (width - bounds.width) / 2 - bounds.minX, y: y - bounds.midY)
        CTLineDraw(line, context)
    }
}
#endif
