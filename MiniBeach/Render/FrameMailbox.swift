import Foundation
import IOSurface
import os

/// The hand-off point for desktop pictures between the engine's decode
/// thread and the renderer, for one connection attempt.
///
/// The engine keeps the one authoritative framebuffer and applies every
/// protocol rectangle to it in order. After each complete update it publishes
/// a display-ready surface here. The mailbox holds only the newest one:
/// publishing replaces any surface the renderer has not picked up yet. So
/// when the renderer is behind, obsolete *presentations* are skipped, while
/// the framebuffer itself has still received every update needed to
/// reconstruct the current desktop. The mailbox can never hold more than one
/// waiting frame, which is what bounds the queue between decode and display.
final class FrameMailbox: @unchecked Sendable {
    struct Frame: @unchecked Sendable {
        /// 32-bit BGRX pixels, the full desktop.
        let surface: IOSurface
        let width: Int
        let height: Int
        /// The engine object that reserves `surface`. The engine must not
        /// write into a surface whose owner is listed in `reservedOwners`.
        let owner: AnyObject?
        /// When the newest pixels in this surface were applied (uptime ns).
        let appliedAt: UInt64
    }

    private struct State {
        var pending: Frame?
        var displayed: Frame?
        var oldestUnpresentedChange: UInt64 = 0
        var size: (width: Int, height: Int) = (0, 0)
        var hasPublished = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let onChange: @Sendable () -> Void
    private let onResize: @Sendable (_ width: Int, _ height: Int) -> Void
    private let onFirstFrame: @Sendable () -> Void

    /// All three closures are called on the engine's thread.
    init(onChange: @escaping @Sendable () -> Void = {},
         onResize: @escaping @Sendable (Int, Int) -> Void = { _, _ in },
         onFirstFrame: @escaping @Sendable () -> Void = {}) {
        self.onChange = onChange
        self.onResize = onResize
        self.onFirstFrame = onFirstFrame
    }

    // MARK: Engine side

    /// Publishes the newest picture. Replaces an unconsumed one.
    func publish(_ frame: Frame) {
        let (resized, first) = state.withLockUnchecked { state -> (Bool, Bool) in
            let resized = state.size.width != frame.width || state.size.height != frame.height
            let first = !state.hasPublished
            if state.pending != nil { Diagnostics.shared.add(.presentsSkipped) }
            state.pending = frame
            state.size = (frame.width, frame.height)
            state.hasPublished = true
            if state.oldestUnpresentedChange == 0 { state.oldestUnpresentedChange = frame.appliedAt }
            return (resized, first)
        }
        if resized { onResize(frame.width, frame.height) }
        if first { onFirstFrame() }
        onChange()
    }

    /// Owners of the surfaces the renderer may still read: the one on
    /// screen and the one waiting. The engine excludes these when choosing a
    /// surface to fill next.
    var reservedOwners: [AnyObject] {
        state.withLockUnchecked { [$0.displayed?.owner, $0.pending?.owner].compactMap { $0 } }
    }

    // MARK: Renderer side

    /// The picture to draw now: the newest published one if there is one,
    /// otherwise the one already on screen. `changedAt` is non-zero only
    /// when this call picked up new pixels, and is the time the oldest of
    /// them was applied.
    func takeLatest() -> (frame: Frame, changedAt: UInt64)? {
        state.withLockUnchecked { state in
            var changedAt: UInt64 = 0
            if let pending = state.pending {
                state.displayed = pending
                state.pending = nil
                changedAt = state.oldestUnpresentedChange
                state.oldestUnpresentedChange = 0
            }
            guard let displayed = state.displayed else { return nil }
            return (displayed, changedAt)
        }
    }

    var hasPendingFrame: Bool {
        state.withLockUnchecked { $0.pending != nil }
    }
}
