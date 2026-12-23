import Foundation
import IOSurface
import os
@testable import MiniBeach

/// A deterministic engine for unit tests only. It never touches the network:
/// the test decides when each callback fires, including after the session
/// has moved on to a newer attempt. The app itself always uses the real
/// engine.
final class FakeEngine: RemoteDesktopEngine, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var events: EngineEventSink?
        var frames: FrameMailbox?
        var input: InputQueue?
        var sent: [RemoteInputEvent] = []
        var stopCount = 0
        var log: [String] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var events: EngineEventSink? { state.withLock { $0.events } }
    var frames: FrameMailbox? { state.withLock { $0.frames } }
    let modifierKeysyms: [MacModifier: UInt32] = [
        .command: Keysym.altLeft, .option: Keysym.metaLeft,
        .control: Keysym.controlLeft, .shift: Keysym.shiftLeft,
    ]
    var sent: [RemoteInputEvent] { state.withLock { $0.sent } }
    var isStopped: Bool { state.withLock { $0.stopCount > 0 } }
    /// "send" and "stop" in the order they happened.
    var log: [String] { state.withLock { $0.log } }

    func start(target: EngineTarget, events: EngineEventSink, frames: FrameMailbox, input: InputQueue) {
        state.withLock { $0.events = events; $0.frames = frames; $0.input = input }
    }

    /// Like a real engine's sender: take everything queued and "write" it.
    func inputAvailable() {
        state.withLock { state in
            guard state.stopCount == 0, let batch = state.input?.drain().events, !batch.isEmpty else { return }
            state.sent.append(contentsOf: batch)
            state.log.append("send")
        }
    }

    func requestFullRefresh() {}

    /// Flushes what is still queued, then closes, as the protocol requires.
    func stop() {
        state.withLock { state in
            if state.stopCount == 0, let batch = state.input?.drain().events, !batch.isEmpty {
                state.sent.append(contentsOf: batch)
                state.log.append("send")
            }
            state.stopCount += 1
            state.log.append("stop")
        }
    }

    /// Simulates the Mac sending a picture.
    func deliverFirstFrame(width: Int = 64, height: Int = 48) {
        guard let frames else { return }
        let properties: [IOSurfacePropertyKey: any Sendable] = [
            .width: width, .height: height, .bytesPerElement: 4,
            .pixelFormat: UInt32(0x42475241),        // 'BGRA'
        ]
        guard let surface = IOSurface(properties: properties) else { return }
        frames.publish(FrameMailbox.Frame(surface: surface, width: width, height: height,
                                          owner: nil, appliedAt: Diagnostics.now()))
    }
}

/// Hands out fake engines and remembers them in creation order.
@MainActor
final class FakeEngineFactory {
    private(set) var engines: [FakeEngine] = []

    func make() -> RemoteDesktopEngine {
        let engine = FakeEngine()
        engines.append(engine)
        return engine
    }

    var latest: FakeEngine { engines[engines.count - 1] }
}

/// Lets everything already queued on the main queue, and then on the
/// session's input queue, run.
@MainActor
func drainQueues() async {
    for _ in 0..<3 {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
}
