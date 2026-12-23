import Testing
@testable import MiniBeach

/// Ordered release of held buttons and modifiers, and input queue coalescing.
struct InputStateTests {
    @Test func releaseAllLiftsButtonsFirstThenKeysNewestFirst() {
        var state = InputState()
        _ = state.keyDown(Keysym.superLeft)        // Command
        _ = state.keyDown(Keysym.shiftLeft)
        _ = state.move(toX: 100, y: 200)
        _ = state.press(.primary)
        _ = state.move(toX: 300, y: 400)           // dragging
        _ = state.keyDown(0x61)                    // "a" still down

        let released = state.releaseAll()

        #expect(released == [
            .buttonChange(x: 300, y: 400, buttons: []),
            .key(keysym: 0x61, down: false),
            .key(keysym: Keysym.shiftLeft, down: false),
            .key(keysym: Keysym.superLeft, down: false),
        ])
        #expect(state.buttons.isEmpty)
        #expect(state.heldKeys.isEmpty)
        // Nothing is held any more, so a second call sends nothing.
        #expect(state.releaseAll().isEmpty)
    }

    @Test func releaseAllWithNothingHeldSendsNothing() {
        var state = InputState()
        _ = state.move(toX: 10, y: 10)
        #expect(state.releaseAll().isEmpty)
    }

    @Test func repeatedPressOrReleaseIsSentOnce() {
        var state = InputState()
        #expect(state.press(.primary) != nil)
        #expect(state.press(.primary) == nil)
        #expect(state.release(.primary) != nil)
        #expect(state.release(.primary) == nil)
        #expect(state.keyDown(Keysym.altLeft) != nil)
        #expect(state.keyDown(Keysym.altLeft) == nil)
        #expect(state.keyUp(Keysym.altLeft) != nil)
        #expect(state.keyUp(Keysym.altLeft) == nil)
    }

    @Test func resetForgetsHeldStateWithoutSendingReleases() {
        var state = InputState()
        _ = state.press(.primary)
        _ = state.keyDown(Keysym.controlLeft)
        state.reset()
        #expect(state.buttons.isEmpty && state.heldKeys.isEmpty)
        #expect(state.releaseAll().isEmpty)
    }

    @Test func queueCoalescesMovesButKeepsTheFinalPosition() {
        let queue = InputQueue()
        queue.enqueue(.pointerMove(x: 1, y: 1, buttons: []))
        queue.enqueue(.pointerMove(x: 2, y: 2, buttons: []))
        queue.enqueue(.pointerMove(x: 9, y: 7, buttons: []))
        #expect(queue.drain().events == [.pointerMove(x: 9, y: 7, buttons: [])])
        #expect(queue.count == 0)
    }

    @Test func queueNeverMergesAcrossClicksOrKeys() {
        let queue = InputQueue()
        let sent: [RemoteInputEvent] = [
            .pointerMove(x: 5, y: 5, buttons: []),
            .buttonChange(x: 5, y: 5, buttons: .primary),         // press: position must survive
            .pointerMove(x: 6, y: 6, buttons: .primary),
            .pointerMove(x: 40, y: 40, buttons: .primary),        // merges with the move above only
            .buttonChange(x: 40, y: 40, buttons: []),
            .pointerMove(x: 41, y: 41, buttons: []),
            .key(keysym: 0x61, down: true),
            .key(keysym: 0x61, down: false),
            .pointerMove(x: 50, y: 50, buttons: []),
        ]
        sent.forEach { queue.enqueue($0) }
        #expect(queue.drain().events == [
            .pointerMove(x: 5, y: 5, buttons: []),
            .buttonChange(x: 5, y: 5, buttons: .primary),
            .pointerMove(x: 40, y: 40, buttons: .primary),
            .buttonChange(x: 40, y: 40, buttons: []),
            .pointerMove(x: 41, y: 41, buttons: []),
            .key(keysym: 0x61, down: true),
            .key(keysym: 0x61, down: false),
            .pointerMove(x: 50, y: 50, buttons: []),
        ])
    }

    @Test func queueAddsScrollDistancesButKeepsGestureBoundaries() {
        let queue = InputQueue()
        queue.enqueue(.scroll(x: 1, y: 1, deltaX: 0, deltaY: 0, phase: .began, buttons: []))
        queue.enqueue(.scroll(x: 1, y: 1, deltaX: 0, deltaY: 2, phase: .changed, buttons: []))
        queue.enqueue(.scroll(x: 3, y: 4, deltaX: 1, deltaY: 3, phase: .changed, buttons: []))
        queue.enqueue(.scroll(x: 3, y: 4, deltaX: 0, deltaY: 0, phase: .ended, buttons: []))
        #expect(queue.drain().events == [
            .scroll(x: 1, y: 1, deltaX: 0, deltaY: 0, phase: .began, buttons: []),
            .scroll(x: 3, y: 4, deltaX: 1, deltaY: 5, phase: .changed, buttons: []),
            .scroll(x: 3, y: 4, deltaX: 0, deltaY: 0, phase: .ended, buttons: []),
        ])
    }

    @Test func typedCharactersMapToKeysyms() {
        #expect(Keysym.forCharacter("a") == 0x61)
        #expect(Keysym.forCharacter("A") == 0x41)
        #expect(Keysym.forCharacter("\n") == Keysym.return)
        #expect(Keysym.forCharacter("\t") == Keysym.tab)
        #expect(Keysym.forCharacter("é") == 0xE9)
        #expect(Keysym.forCharacter("€") == 0x0100_20AC)
        #expect(Keysym.forCharacter("\u{01}") == nil)
    }
}
