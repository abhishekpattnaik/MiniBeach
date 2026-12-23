import CoreGraphics
import Foundation
import Observation

enum MacModifier: String, CaseIterable, Sendable, Hashable {
    case command, option, control, shift

    var symbol: String {
        switch self {
        case .command: "⌘"
        case .option: "⌥"
        case .control: "⌃"
        case .shift: "⇧"
        }
    }

    var accessibilityName: String {
        switch self {
        case .command: "Command"
        case .option: "Option"
        case .control: "Control"
        case .shift: "Shift"
        }
    }
}

/// Turns gestures and keystrokes into ordered input events for the Mac, and
/// owns the viewport that maps the phone's view onto the desktop.
///
/// This is the only place that decides what is held down. Gesture
/// recognizers call the intent methods below; they never build events
/// themselves, so every press has exactly one matching release path.
@MainActor
@Observable
final class InputController {
    enum Mode: Sendable {
        /// One finger drives the Mac's pointer like a laptop trackpad.
        case trackpad
        /// One finger pans the magnified view. Nothing is sent to the Mac.
        case viewOnly
    }

    private(set) var mode: Mode = .trackpad
    /// Modifiers currently held down on the Mac, for the accessory row.
    private(set) var heldModifiers: Set<MacModifier> = []
    private(set) var isDragging = false

    /// Set by the session. The second argument is the originating touch
    /// time, for latency measurement only.
    @ObservationIgnored var send: (RemoteInputEvent, UInt64?) -> Void = { _, _ in }
    /// Called whenever the viewport changes so the renderer redraws.
    @ObservationIgnored var onViewportChanged: (() -> Void)?

    @ObservationIgnored private(set) var viewport = ViewportTransform(framebufferSize: .zero, viewSize: .zero) {
        didSet { if viewport != oldValue { onViewportChanged?() } }
    }
    @ObservationIgnored private var pointer = RelativePointer(framebufferSize: .zero)
    @ObservationIgnored private var state = InputState()
    @ObservationIgnored private var isScrolling = false

    /// Keysyms that the Mac's Screen Sharing server treats as each Mac
    /// modifier. The engine adapter may replace this to match its protocol
    /// path.
    @ObservationIgnored var modifierKeysyms: [MacModifier: UInt32] = [
        .command: Keysym.altLeft,
        .option: Keysym.metaLeft,
        .control: Keysym.controlLeft,
        .shift: Keysym.shiftLeft,
    ]

    /// Pointer position in framebuffer pixels.
    var pointerPosition: CGPoint { pointer.position }
    /// Called when the pointer position changes, so the pointer image moves
    /// in the same frame as the finger.
    @ObservationIgnored var onPointerMoved: (() -> Void)?

    /// The pointer was moved on the Mac itself; follow it.
    func pointerMovedRemotely(to point: CGPoint) {
        pointer.set(point)
        onPointerMoved?()
    }

    // MARK: Geometry

    func setFramebufferSize(_ size: CGSize) {
        viewport.setFramebufferSize(size)
        pointer.setFramebufferSize(size)
    }

    func setViewSize(_ size: CGSize) {
        viewport.setViewSize(size)
        // When the keyboard shrinks the view while zoomed, keep the pointer
        // (where typing will land) in sight.
        if !viewport.isFitted, mode == .trackpad {
            viewport.reveal(framebufferPoint: pointer.position)
        }
    }

    func fit() { viewport.fit() }

    func zoom(by factor: CGFloat, around anchor: CGPoint) {
        viewport.zoom(by: factor, around: anchor)
    }

    func panViewport(by translation: CGSize) {
        viewport.pan(byViewTranslation: translation)
    }

    // MARK: Mode

    func setMode(_ newMode: Mode) {
        guard newMode != mode else { return }
        if newMode == .viewOnly {
            // Nothing may stay held on the Mac once touches stop reaching it.
            sendAll(releaseAllHeld(), touchTime: nil)
        }
        mode = newMode
    }

    // MARK: Trackpad intents

    func glide(by translation: CGSize, speed: CGFloat, touchTime: UInt64?) {
        guard mode == .trackpad, viewport.isValid else { return }
        pointer.move(byViewTranslation: translation, pointsPerPixel: viewport.scale, speed: speed)
        let pixel = pointer.pixel
        send(state.move(toX: pixel.x, y: pixel.y), touchTime)
        viewport.reveal(framebufferPoint: pointer.position)
        onPointerMoved?()
    }

    /// Makes sure the Mac's pointer is where the app draws it before any
    /// event that acts at the pointer position. Until the first glide the
    /// Mac has been told nothing, and after the pointer was moved on the Mac
    /// itself the last position sent is stale; without this a first tap
    /// would land wherever the Mac's pointer happened to be.
    private func syncPointerPosition(touchTime: UInt64?) {
        let pixel = pointer.pixel
        guard state.x != pixel.x || state.y != pixel.y else { return }
        send(state.move(toX: pixel.x, y: pixel.y), touchTime)
    }

    func click(_ button: PointerButtons = .primary, touchTime: UInt64?) {
        guard mode == .trackpad, !isDragging, viewport.isValid else { return }
        syncPointerPosition(touchTime: touchTime)
        if let down = state.press(button) { send(down, touchTime) }
        if let up = state.release(button) { send(up, nil) }
    }

    func beginDrag(touchTime: UInt64?) {
        guard mode == .trackpad, !isDragging, viewport.isValid else { return }
        syncPointerPosition(touchTime: touchTime)
        if let down = state.press(.primary) {
            isDragging = true
            send(down, touchTime)
        }
    }

    func endDrag() {
        guard isDragging else { return }
        isDragging = false
        if let up = state.release(.primary) { send(up, nil) }
    }

    /// Two-finger swipe. The content follows the fingers ("natural"
    /// scrolling), and the distance is passed on in points so the Mac can
    /// scroll smoothly instead of in wheel clicks.
    func scroll(by translation: CGSize, touchTime: UInt64?) {
        guard mode == .trackpad, viewport.isValid else { return }
        if !isScrolling { syncPointerPosition(touchTime: touchTime) }
        let phase: ScrollPhase = isScrolling ? .changed : .began
        isScrolling = true
        send(state.scroll(deltaX: translation.width, deltaY: translation.height, phase: phase), touchTime)
    }

    func endScroll() {
        guard isScrolling else { return }
        isScrolling = false
        send(state.scroll(deltaX: 0, deltaY: 0, phase: .ended), nil)
    }

    /// A gesture was cancelled by the system (incoming call, edge swipe,
    /// another recognizer taking over). Everything held is released so a
    /// drag or a shortcut can never be left half-finished on the Mac.
    func cancelGestures() {
        endScroll()
        sendAll(releaseAllHeld(), touchTime: nil)
    }

    // MARK: Keyboard intents

    /// Text from the iOS keyboard. Each character is sent as a key press
    /// and release. Held modifiers apply to the first character and are then
    /// released, so tapping Command and then "c" sends Command-C once.
    func type(_ text: String) {
        guard mode == .trackpad else { return }
        // With Command, Option or Control held, send the unshifted letter:
        // the iOS keyboard may be in caps, and "Command-C" means the C key.
        let shortcut = !heldModifiers.subtracting([.shift]).isEmpty
        for scalar in (shortcut ? text.lowercased() : text).unicodeScalars {
            guard let keysym = Keysym.forCharacter(scalar) else { continue }
            tapKey(keysym)
        }
    }

    /// Return, Backspace, Tab, Esc and arrows.
    func pressKey(_ keysym: UInt32) {
        guard mode == .trackpad else { return }
        tapKey(keysym)
    }

    func toggle(_ modifier: MacModifier) {
        guard mode == .trackpad, let keysym = modifierKeysyms[modifier] else { return }
        if heldModifiers.contains(modifier) {
            heldModifiers.remove(modifier)
            if let up = state.keyUp(keysym) { send(up, nil) }
        } else {
            heldModifiers.insert(modifier)
            if let down = state.keyDown(keysym) { send(down, nil) }
        }
    }

    private func tapKey(_ keysym: UInt32) {
        if let down = state.keyDown(keysym) { send(down, nil) }
        if let up = state.keyUp(keysym) { send(up, nil) }
        releaseModifiers()
    }

    private func releaseModifiers() {
        // Newest first, mirroring `InputState.releaseAll`.
        for keysym in state.heldKeys.reversed() where modifierKeysyms.values.contains(keysym) {
            if let up = state.keyUp(keysym) { send(up, nil) }
        }
        heldModifiers.removeAll()
    }

    // MARK: Release and reset

    /// Returns the events that release everything held, in the order they
    /// must be sent, and clears the local record. The caller sends them.
    func releaseAllHeld() -> [RemoteInputEvent] {
        isDragging = false
        heldModifiers.removeAll()
        return state.releaseAll()
    }

    /// A new connection starts with nothing held and no pending scroll.
    func resetForNewConnection() {
        state.reset()
        isDragging = false
        heldModifiers.removeAll()
        isScrolling = false
    }

    private func sendAll(_ events: [RemoteInputEvent], touchTime: UInt64?) {
        for event in events { send(event, touchTime) }
    }
}
