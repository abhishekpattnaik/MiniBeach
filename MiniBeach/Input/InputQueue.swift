import Foundation
import os

/// Thread-safe outbound input queue that sits between touch handling (main
/// thread) and the network sender. Each connection attempt gets its own, so
/// input queued for one connection can never be replayed into the next.
///
/// When the sender keeps up, every event is sent as it arrives. When the
/// sender is behind, the queue shrinks itself instead of growing:
///
/// - Consecutive pointer moves with the same button state collapse into the
///   newest one. Only the position changed, and only the final position
///   matters. A move never replaces a button change, because the position of
///   a press is where the click or drag starts.
/// - Consecutive mid-gesture scroll events add their distances together, so
///   the total distance is preserved. The begin and end of a scroll gesture
///   are never merged away.
///
/// Button changes and key events are never merged, dropped or reordered.
/// Because moves and scrolls collapse, the queue can only grow as fast as a
/// person can click and type, which keeps it bounded in practice. The
/// "coalesced" counter also counts merged scroll samples.
final class InputQueue: Sendable {
    private struct State {
        var events: [RemoteInputEvent] = []
        /// When the oldest event still waiting was queued (uptime ns).
        var oldestEnqueuedAt: UInt64 = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Adds an event, merging it into the previous one when that loses
    /// nothing (see the type comment).
    func enqueue(_ event: RemoteInputEvent) {
        state.withLock { state in
            if state.events.isEmpty { state.oldestEnqueuedAt = DispatchTime.now().uptimeNanoseconds }
            if let last = state.events.last, let merged = Self.merge(last, event) {
                state.events[state.events.count - 1] = merged
                Diagnostics.shared.add(.pointerMovesCoalesced)
            } else {
                state.events.append(event)
                Diagnostics.shared.noteMaximum(.inputQueueHighWater, state.events.count)
            }
        }
    }

    /// Removes and returns everything queued, in send order, with the time
    /// the oldest of them was queued (for latency measurement).
    func drain() -> (events: [RemoteInputEvent], oldestEnqueuedAt: UInt64) {
        state.withLock { state in
            let drained = (state.events, state.oldestEnqueuedAt)
            state.events.removeAll(keepingCapacity: true)
            state.oldestEnqueuedAt = 0
            return drained
        }
    }

    var count: Int { state.withLock { $0.events.count } }

    private static func merge(_ older: RemoteInputEvent, _ newer: RemoteInputEvent) -> RemoteInputEvent? {
        switch (older, newer) {
        case let (.pointerMove(_, _, oldButtons), .pointerMove(_, _, newButtons)) where oldButtons == newButtons:
            return newer
        case let (.scroll(_, _, dx1, dy1, .changed, b1), .scroll(x, y, dx2, dy2, .changed, b2)) where b1 == b2:
            return .scroll(x: x, y: y, deltaX: dx1 + dx2, deltaY: dy1 + dy2, phase: .changed, buttons: b2)
        default:
            return nil
        }
    }
}
