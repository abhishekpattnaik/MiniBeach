import Foundation

/// Mouse buttons, using the bit positions of an RFB PointerEvent button mask.
struct PointerButtons: OptionSet, Sendable, Hashable {
    let rawValue: UInt8

    static let primary = PointerButtons(rawValue: 1 << 0)
    static let middle = PointerButtons(rawValue: 1 << 1)
    static let secondary = PointerButtons(rawValue: 1 << 2)
}

enum ScrollPhase: Sendable, Equatable {
    case began, changed, ended
}

/// One input event for the Mac, in the engine-neutral form the app works with.
///
/// Positions are framebuffer pixels (not points, not view coordinates).
/// Pointer events always carry the complete button state, as the RFB protocol
/// does. Moves and button changes are separate cases on purpose: a move may be
/// replaced by a newer move, but the position of a press or release is part
/// of the click and must reach the Mac exactly.
enum RemoteInputEvent: Equatable, Sendable {
    /// The pointer moved; the button state did not change.
    case pointerMove(x: Int, y: Int, buttons: PointerButtons)
    /// A button went down or up at this position. `buttons` is the new state.
    case buttonChange(x: Int, y: Int, buttons: PointerButtons)
    /// A two-finger scroll at a position. Deltas are in points and follow
    /// the content: positive `deltaY` moves the content down, as the fingers
    /// did. `phase` lets the Mac treat the gesture as one continuous scroll.
    case scroll(x: Int, y: Int, deltaX: Double, deltaY: Double, phase: ScrollPhase, buttons: PointerButtons)
    case key(keysym: UInt32, down: Bool)
}
