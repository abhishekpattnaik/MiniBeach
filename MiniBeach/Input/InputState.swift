import Foundation

/// The app's record of what it is currently holding down on the Mac.
///
/// Every button press and key press goes through here, so the app can always
/// produce the exact set of releases needed to leave the Mac in a clean state.
/// That matters because a button or modifier that is never released stays
/// "stuck" on the Mac: the next click becomes a drag, or the next letter
/// becomes a shortcut.
struct InputState: Sendable {
    private(set) var x = 0
    private(set) var y = 0
    private(set) var buttons: PointerButtons = []
    /// Held keysyms in the order they were pressed.
    private(set) var heldKeys: [UInt32] = []

    mutating func move(toX x: Int, y: Int) -> RemoteInputEvent {
        self.x = x
        self.y = y
        return .pointerMove(x: x, y: y, buttons: buttons)
    }

    /// Returns nil when the button is already down, so a repeated press can
    /// never be sent twice.
    mutating func press(_ button: PointerButtons) -> RemoteInputEvent? {
        guard !buttons.contains(button) else { return nil }
        buttons.insert(button)
        return .buttonChange(x: x, y: y, buttons: buttons)
    }

    mutating func release(_ button: PointerButtons) -> RemoteInputEvent? {
        guard buttons.contains(button) else { return nil }
        buttons.remove(button)
        return .buttonChange(x: x, y: y, buttons: buttons)
    }

    func scroll(deltaX: Double, deltaY: Double, phase: ScrollPhase) -> RemoteInputEvent {
        .scroll(x: x, y: y, deltaX: deltaX, deltaY: deltaY, phase: phase, buttons: buttons)
    }

    mutating func keyDown(_ keysym: UInt32) -> RemoteInputEvent? {
        guard !heldKeys.contains(keysym) else { return nil }
        heldKeys.append(keysym)
        return .key(keysym: keysym, down: true)
    }

    mutating func keyUp(_ keysym: UInt32) -> RemoteInputEvent? {
        guard let index = heldKeys.firstIndex(of: keysym) else { return nil }
        heldKeys.remove(at: index)
        return .key(keysym: keysym, down: false)
    }

    /// Releases everything that is held, in a fixed order:
    ///
    /// 1. Mouse buttons first, in one pointer event. A drag therefore ends
    ///    while any modifier is still down, so a modified drag (for example
    ///    Option-drag) finishes as the modified action the user started, not
    ///    as a different one.
    /// 2. Then keys, newest first. Modifiers are pressed before the key they
    ///    modify, so this lifts the ordinary key before its modifiers and the
    ///    Mac never sees a bare letter from a half-released shortcut.
    ///
    /// Used on gesture cancellation, disconnect, app interruption and on
    /// entering view-only mode.
    mutating func releaseAll() -> [RemoteInputEvent] {
        var events: [RemoteInputEvent] = []
        if !buttons.isEmpty {
            buttons = []
            events.append(.buttonChange(x: x, y: y, buttons: []))
        }
        for keysym in heldKeys.reversed() {
            events.append(.key(keysym: keysym, down: false))
        }
        heldKeys.removeAll()
        return events
    }

    /// Forgets held state without producing events. Used when a new
    /// connection starts: the old connection is gone, so there is nothing to
    /// release on it, and the new one must start with nothing held.
    mutating func reset() {
        buttons = []
        heldKeys.removeAll()
    }
}
