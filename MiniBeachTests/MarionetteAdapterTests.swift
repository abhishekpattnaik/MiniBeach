import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import Metal
import Network
import RemoteDesktopCore
import Testing
@testable import MiniBeach

// Offline tests of the Marionette adapter. None of them signs in to
// anything, and none connects to a Mac's Screen Sharing service: the network
// tests talk only to a listener they create themselves on the loopback
// interface, and the only "credentials" in this file are made-up strings.

// MARK: - Helpers

/// One keysym going down or up, as it would be written to the Mac.
private struct WireKey: Equatable, CustomStringConvertible {
    let keysym: UInt32
    let isDown: Bool
    var description: String { "\(isDown ? "down" : "up") 0x\(String(keysym, radix: 16))" }
}

/// What the library writes to a Mac for key and text events: the same two
/// calls it makes itself (`ARDSessionCore.swift:425`, `:443-446`).
private func wireKeys(_ events: [InputEvent]) -> [WireKey] {
    events.flatMap { event -> [WireKey] in
        switch event {
        case .key(let key):
            guard let keysym = X11Keysym.forEvent(key, style: .mac) else { return [] }
            return [WireKey(keysym: keysym, isDown: key.phase == .down)]
        case .text(let text):
            return text.flatMap { X11Keysym.keysyms(for: $0, style: .mac) }.flatMap {
                [WireKey(keysym: $0, isDown: true), WireKey(keysym: $0, isDown: false)]
            }
        default:
            return []
        }
    }
}

private func keysym(_ character: Character) -> UInt32 {
    Keysym.forCharacter(character.unicodeScalars.first!)!
}

private let testTarget = MarionetteInputTarget(display: DisplayID(7), size: PixelSize(width: 3840, height: 2160),
                                               scale: 2, layoutGeneration: 5)

// MARK: - Keys

struct MarionetteKeyMappingTests {
    @Test func lettersAreSentAsTheirKeyWithTheCharacter() {
        var keys = MarionetteKeyMapper()
        #expect(keys.map(keysym: keysym("a"), down: true) == [
            .key(KeyEvent(key: .a, characters: "a", charactersIgnoringModifiers: "a", phase: .down)),
        ])
        #expect(keys.map(keysym: keysym("a"), down: false) == [
            .key(KeyEvent(key: .a, characters: "a", charactersIgnoringModifiers: "a", phase: .up)),
        ])
        // A capital from the iOS keyboard is the same key, typing "A". No
        // Shift key is invented for it: the Mac takes Shift from the letter.
        #expect(keys.map(keysym: keysym("A"), down: true) == [
            .key(KeyEvent(key: .a, characters: "A", charactersIgnoringModifiers: "A", phase: .down)),
        ])
    }

    @Test func shiftedSymbolsAndDigitsUseTheirUSKey() {
        var keys = MarionetteKeyMapper()
        let expected: [(Character, KeyCode)] = [
            ("1", .digit1), ("!", .digit1), ("@", .digit2), ("0", .digit0), (")", .digit0),
            ("-", .hyphen), ("_", .hyphen), ("=", .equal), ("+", .equal), ("[", .openBracket), ("{", .openBracket),
            ("\\", .backslash), ("|", .backslash), (";", .semicolon), (":", .semicolon), ("'", .quote), ("\"", .quote),
            ("`", .graveAccent), ("~", .graveAccent), (",", .comma), ("<", .comma), (".", .period), (">", .period),
            ("/", .slash), ("?", .slash), (" ", .space),
        ]
        for (character, key) in expected {
            let typed = String(character)
            #expect(keys.map(keysym: keysym(character), down: true) == [
                .key(KeyEvent(key: key, characters: typed, charactersIgnoringModifiers: typed, phase: .down)),
            ], "\(typed)")
        }
    }

    @Test func namedKeysAreSentAsPhysicalKeys() {
        var keys = MarionetteKeyMapper()
        let expected: [(UInt32, KeyCode)] = [
            (Keysym.return, .returnOrEnter), (Keysym.backspace, .deleteBackward), (Keysym.tab, .tab),
            (Keysym.escape, .escape), (Keysym.left, .leftArrow), (Keysym.right, .rightArrow),
            (Keysym.up, .upArrow), (Keysym.down, .downArrow), (Keysym.home, .home), (Keysym.end, .end),
            (Keysym.pageUp, .pageUp), (Keysym.pageDown, .pageDown), (Keysym.forwardDelete, .deleteForward),
        ]
        for (keysym, key) in expected {
            #expect(keys.map(keysym: keysym, down: true) == [.key(KeyEvent(key: key, phase: .down))])
            #expect(keys.map(keysym: keysym, down: false) == [.key(KeyEvent(key: key, phase: .up))])
        }
        // Return typed on the iOS keyboard arrives as "\n".
        #expect(keys.map(keysym: Keysym.forCharacter("\n")!, down: true) == [.key(KeyEvent(key: .returnOrEnter, phase: .down))])
    }

    /// Every table in the adapter, checked against the library's own: the
    /// library is asked which keysym it would write for the key.
    @Test func tablesAgreeWithTheLibrary() {
        for (keysym, key) in MarionetteKeyMapper.namedKeys {
            #expect(X11Keysym.forKey(key, style: .mac) == keysym)
        }
        for (keysym, key) in MarionetteKeyMapper.modifierKeys {
            #expect(X11Keysym.forKey(key, style: .mac) == keysym)
            #expect(key.modifier != nil)
        }
        // With no characters given, the library falls back on its own US
        // layout for the key (`X11Keysym.swift:205-209`).
        for row in MarionetteKeyMapper.usLayout {
            let plain = X11Keysym.forEvent(KeyEvent(key: row.key, phase: .down), style: .mac)
            let shifted = X11Keysym.forEvent(KeyEvent(key: row.key, modifiers: .leftShift, phase: .down), style: .mac)
            #expect(plain == keysym(row.plain), "\(row.plain)")
            #expect(shifted == keysym(row.shifted), "\(row.shifted)")
        }
        #expect(MarionetteKeyMapper.usLayout.count == 48)
    }

    @Test func theEngineDeclaresTheModifierKeysymsItRecognises() {
        let declared = MarionetteEngine().modifierKeysyms
        #expect(declared == [
            .command: Keysym.superLeft, .option: Keysym.metaLeft,
            .control: Keysym.controlLeft, .shift: Keysym.shiftLeft,
        ])
        #expect(Set(declared.values).count == 4)
        for keysym in declared.values {
            #expect(MarionetteKeyMapper.modifierKeys[keysym] != nil)
        }
    }

    @Test func commandCCarriesTheHeldModifier() {
        var keys = MarionetteKeyMapper()
        var events: [InputEvent] = []
        events += keys.map(keysym: Keysym.superLeft, down: true)
        #expect(keys.held == .leftCommand)
        events += keys.map(keysym: keysym("c"), down: true)
        events += keys.map(keysym: keysym("c"), down: false)
        events += keys.map(keysym: Keysym.superLeft, down: false)
        #expect(keys.held == [])

        #expect(events == [
            // A modifier's own event does not count itself as held.
            .key(KeyEvent(key: .leftCommand, modifiers: [], phase: .down)),
            .key(KeyEvent(key: .c, characters: "c", charactersIgnoringModifiers: "c", modifiers: .leftCommand, phase: .down)),
            .key(KeyEvent(key: .c, characters: "c", charactersIgnoringModifiers: "c", modifiers: .leftCommand, phase: .up)),
            .key(KeyEvent(key: .leftCommand, modifiers: [], phase: .up)),
        ])
        #expect(wireKeys(events) == [
            WireKey(keysym: Keysym.superLeft, isDown: true),
            WireKey(keysym: 0x63, isDown: true),
            WireKey(keysym: 0x63, isDown: false),
            WireKey(keysym: Keysym.superLeft, isDown: false),
        ])
    }

    @Test func aShortcutWithLatchedShiftSendsTheShiftedLetter() {
        var keys = MarionetteKeyMapper()
        _ = keys.map(keysym: Keysym.superLeft, down: true)
        _ = keys.map(keysym: Keysym.shiftLeft, down: true)
        // The input layer sends the plain letter while a shortcut modifier
        // is held; with Shift held too the stroke is the shifted one.
        let down = keys.map(keysym: keysym("z"), down: true)
        #expect(down == [
            .key(KeyEvent(key: .z, characters: "Z", charactersIgnoringModifiers: "Z",
                          modifiers: [.leftCommand, .leftShift], phase: .down)),
        ])
        #expect(wireKeys(down) == [WireKey(keysym: 0x5A, isDown: true)])
    }

    /// Shift latched on the accessory row with no other modifier, then a
    /// key: the Mac is written the shifted character's keysym. Written the
    /// lowercase one it would drop the held Shift (`X11Keysym.swift:8-10`)
    /// and type a small letter.
    @Test func latchedShiftAloneTypesWhatTheKeyTypesWithShift() {
        var keys = MarionetteKeyMapper()
        var events: [InputEvent] = []
        events += keys.map(keysym: Keysym.shiftLeft, down: true)
        #expect(keys.held == .leftShift)
        events += keys.map(keysym: keysym("a"), down: true)
        events += keys.map(keysym: keysym("a"), down: false)
        events += keys.map(keysym: Keysym.shiftLeft, down: false)
        #expect(keys.held == [])

        #expect(events == [
            .key(KeyEvent(key: .leftShift, modifiers: [], phase: .down)),
            .key(KeyEvent(key: .a, characters: "A", charactersIgnoringModifiers: "A", modifiers: .leftShift, phase: .down)),
            .key(KeyEvent(key: .a, characters: "A", charactersIgnoringModifiers: "A", modifiers: .leftShift, phase: .up)),
            .key(KeyEvent(key: .leftShift, modifiers: [], phase: .up)),
        ])
        #expect(wireKeys(events) == [
            WireKey(keysym: Keysym.shiftLeft, isDown: true),
            WireKey(keysym: 0x41, isDown: true),
            WireKey(keysym: 0x41, isDown: false),
            WireKey(keysym: Keysym.shiftLeft, isDown: false),
        ])

        // Every key of the US layout, from either of its characters.
        for row in MarionetteKeyMapper.usLayout {
            for typed in [row.plain, row.shifted] {
                var shifted = MarionetteKeyMapper()
                _ = shifted.map(keysym: Keysym.shiftLeft, down: true)
                let down = shifted.map(keysym: keysym(typed), down: true)
                let produced = String(row.shifted)
                #expect(down == [
                    .key(KeyEvent(key: row.key, characters: produced, charactersIgnoringModifiers: produced,
                                  modifiers: .leftShift, phase: .down)),
                ], "\(typed)")
                #expect(wireKeys(down) == [WireKey(keysym: keysym(row.shifted), isDown: true)], "\(typed)")
            }
        }

        // A character with no US key is still sent as it was typed.
        var other = MarionetteKeyMapper()
        _ = other.map(keysym: Keysym.shiftLeft, down: true)
        #expect(other.map(keysym: 0xE9, down: true) == [.text("é")])

        // With Shift let go again, the same key is plain.
        #expect(keys.map(keysym: keysym("a"), down: true) == [
            .key(KeyEvent(key: .a, characters: "a", charactersIgnoringModifiers: "a", phase: .down)),
        ])
    }

    @Test func aShortcutOnAShiftedSymbolGetsAShiftPressOfItsOwn() {
        var keys = MarionetteKeyMapper()
        _ = keys.map(keysym: Keysym.superLeft, down: true)
        let down = keys.map(keysym: keysym("?"), down: true)
        let up = keys.map(keysym: keysym("?"), down: false)
        #expect(down == [
            .key(KeyEvent(key: .leftShift, modifiers: .leftCommand, phase: .down)),
            .key(KeyEvent(key: .slash, characters: "?", charactersIgnoringModifiers: "?",
                          modifiers: [.leftCommand, .leftShift], phase: .down)),
        ])
        #expect(up == [
            .key(KeyEvent(key: .slash, characters: "?", charactersIgnoringModifiers: "?",
                          modifiers: [.leftCommand, .leftShift], phase: .up)),
            .key(KeyEvent(key: .leftShift, modifiers: .leftCommand, phase: .up)),
        ])
        #expect(wireKeys(down + up) == [
            WireKey(keysym: Keysym.shiftLeft, isDown: true), WireKey(keysym: 0x3F, isDown: true),
            WireKey(keysym: 0x3F, isDown: false), WireKey(keysym: Keysym.shiftLeft, isDown: false),
        ])
        // The added Shift is gone again: the next plain key has none.
        #expect(keys.held == .leftCommand)
        _ = keys.map(keysym: Keysym.superLeft, down: false)
        #expect(keys.map(keysym: keysym("?"), down: true) == [
            .key(KeyEvent(key: .slash, characters: "?", charactersIgnoringModifiers: "?", phase: .down)),
        ])
    }

    @Test func withOptionOrControlNoProducedCharacterIsClaimed() {
        var keys = MarionetteKeyMapper()
        _ = keys.map(keysym: Keysym.metaLeft, down: true)
        let down = keys.map(keysym: keysym("e"), down: true)
        #expect(down == [
            .key(KeyEvent(key: .e, characters: nil, charactersIgnoringModifiers: "e", modifiers: .leftOption, phase: .down)),
        ])
        #expect(wireKeys(down) == [WireKey(keysym: 0x65, isDown: true)])
    }

    @Test func charactersWithNoUSKeyAreSentAsText() {
        var keys = MarionetteKeyMapper()
        // Latin-1: the keysym is the code point.
        #expect(keys.map(keysym: 0xE9, down: true) == [.text("é")])
        #expect(keys.map(keysym: 0xE9, down: false) == [])
        // Everything else: 0x01000000 plus the code point.
        #expect(keys.map(keysym: 0x0100_20AC, down: true) == [.text("€")])
        #expect(keys.map(keysym: 0x0101_F44D, down: true) == [.text("👍")])
        #expect(keys.map(keysym: 0x0101_F44D, down: false) == [])
        // A Mac is sent a character above U+FFFF as its two UTF-16 units.
        #expect(wireKeys([.text("👍")]).map(\.keysym) == [0x0100_D83D, 0x0100_D83D, 0x0100_DC4D, 0x0100_DC4D])
        #expect(wireKeys([.text("é")]) == [WireKey(keysym: 0xE9, isDown: true), WireKey(keysym: 0xE9, isDown: false)])
    }

    @Test func keysymsMiniBeachDoesNotProduceSendNothing() {
        var keys = MarionetteKeyMapper()
        for keysym: UInt32 in [0, 0x1F, 0x7F, 0xFFBE, Keysym.altLeft, 0xFFE2, 0x0100_0041, 0x0111_0000, 0x0100_D800] {
            #expect(keys.map(keysym: keysym, down: true) == [], "0x\(String(keysym, radix: 16))")
            #expect(keys.map(keysym: keysym, down: false) == [])
        }
        #expect(keys.held == [])
    }

    /// Typing a sentence the way the input layer does it: one press and one
    /// release per character. The Mac is written exactly those keysyms.
    @Test func typingASentenceWritesItsKeysymsInOrder() {
        var mapper = MarionetteInputMapper()
        let sentence = "Hello, MiniBeach! It's 4:20 (naïve café)."
        var events: [InputEvent] = []
        var expected: [WireKey] = []
        for scalar in sentence.unicodeScalars {
            let keysym = Keysym.forCharacter(scalar)!
            events += mapper.map(.key(keysym: keysym, down: true), target: testTarget)
            events += mapper.map(.key(keysym: keysym, down: false), target: testTarget)
            expected += [WireKey(keysym: keysym, isDown: true), WireKey(keysym: keysym, isDown: false)]
        }
        #expect(wireKeys(events) == expected)
        // Followed by Return.
        let enter = mapper.map(.key(keysym: Keysym.return, down: true), target: testTarget)
            + mapper.map(.key(keysym: Keysym.return, down: false), target: testTarget)
        #expect(wireKeys(enter) == [WireKey(keysym: 0xFF0D, isDown: true), WireKey(keysym: 0xFF0D, isDown: false)])
    }
}

// MARK: - Pointer and scroll

struct MarionetteInputMappingTests {
    private func pointer(_ x: Double, _ y: Double, _ buttons: RemoteDesktopCore.PointerButtons) -> InputEvent {
        .pointer(PointerEvent(display: DisplayID(7), position: PixelPoint(x: x, y: y), buttons: buttons, layoutGeneration: 5))
    }

    /// Dragging a window: press, moves with the button held, release.
    @Test func aDragIsAPressMovesWithTheButtonAndARelease() {
        var mapper = MarionetteInputMapper()
        let drag: [RemoteInputEvent] = [
            .pointerMove(x: 400, y: 30, buttons: []),
            .buttonChange(x: 400, y: 30, buttons: .primary),
            .pointerMove(x: 420, y: 45, buttons: .primary),
            .pointerMove(x: 900, y: 610, buttons: .primary),
            .buttonChange(x: 900, y: 610, buttons: []),
        ]
        #expect(drag.flatMap { mapper.map($0, target: testTarget) } == [
            pointer(400, 30, []),
            pointer(400, 30, .primary),
            pointer(420, 45, .primary),
            pointer(900, 610, .primary),
            pointer(900, 610, []),
        ])
    }

    @Test func aClickIsAPressAndAReleaseAtTheSamePlace() {
        var mapper = MarionetteInputMapper()
        let click: [RemoteInputEvent] = [
            .buttonChange(x: 1920, y: 1080, buttons: .primary), .buttonChange(x: 1920, y: 1080, buttons: []),
        ]
        #expect(click.flatMap { mapper.map($0, target: testTarget) } == [pointer(1920, 1080, .primary), pointer(1920, 1080, [])])
    }

    @Test func positionsAreKeptOnTheDisplay() {
        var mapper = MarionetteInputMapper()
        #expect(mapper.map(.pointerMove(x: -5, y: 99_999, buttons: []), target: testTarget) == [pointer(0, 2159, [])])
        #expect(mapper.map(.pointerMove(x: 3840, y: -1, buttons: []), target: testTarget) == [pointer(3839, 0, [])])
        // A display the layout no longer has: the library ignores the
        // position and keeps the press or release, so nothing is clamped to.
        var gone = testTarget
        gone.size = nil
        #expect(mapper.map(.buttonChange(x: 10, y: 20, buttons: []), target: gone) == [pointer(10, 20, [])])
    }

    @Test func buttonsAreTranslatedByName() {
        #expect(MarionetteInputMapper.buttons([]) == [])
        #expect(MarionetteInputMapper.buttons(.primary) == .primary)
        #expect(MarionetteInputMapper.buttons(.secondary) == .secondary)
        #expect(MarionetteInputMapper.buttons(.middle) == .middle)
        #expect(MarionetteInputMapper.buttons([.primary, .secondary, .middle]) == [.primary, .secondary, .middle])
        // The two number them differently, which is why it is done by name.
        #expect(MiniBeach.PointerButtons.secondary.rawValue != RemoteDesktopCore.PointerButtons.secondary.rawValue)
    }

    @Test func scrollKeepsItsDirectionAndBecomesDisplayPixels() {
        var mapper = MarionetteInputMapper()
        let down = mapper.map(.scroll(x: 100, y: 200, deltaX: 0, deltaY: 12.5, phase: .began, buttons: []), target: testTarget)
        #expect(down == [.scroll(ScrollEvent(display: DisplayID(7), position: PixelPoint(x: 100, y: 200),
                                             deltaX: 0, deltaY: 25, isPrecise: true, phase: .began,
                                             momentumPhase: .none, layoutGeneration: 5))])
        guard case .scroll(let leftUp)? = mapper.map(
            .scroll(x: 100, y: 200, deltaX: -3, deltaY: -4, phase: .changed, buttons: []), target: testTarget).first
        else {
            Issue.record("no scroll event")
            return
        }
        // Content moving up and to the left stays negative on both axes.
        #expect(leftUp.deltaX == -6)
        #expect(leftUp.deltaY == -8)
        #expect(leftUp.phase == .changed)
        #expect(leftUp.isPrecise)

        // On a display with one pixel per point the figures are unchanged.
        var plain = testTarget
        plain.scale = 1
        guard case .scroll(let same)? = mapper.map(
            .scroll(x: 0, y: 0, deltaX: 7, deltaY: -9, phase: .changed, buttons: []), target: plain).first
        else {
            Issue.record("no scroll event")
            return
        }
        #expect(same.deltaX == 7)
        #expect(same.deltaY == -9)
    }

    @Test func scrollPhasesAndTheEndOfAGesture() {
        #expect(MarionetteInputMapper.scrollPhase(.began) == .began)
        #expect(MarionetteInputMapper.scrollPhase(.changed) == .changed)
        #expect(MarionetteInputMapper.scrollPhase(.ended) == .ended)
        var mapper = MarionetteInputMapper()
        let ended = mapper.map(.scroll(x: 5, y: 6, deltaX: 0, deltaY: 0, phase: .ended, buttons: []), target: testTarget)
        #expect(ended == [.scroll(ScrollEvent(display: DisplayID(7), position: PixelPoint(x: 5, y: 6), deltaX: 0, deltaY: 0,
                                              isPrecise: true, phase: .ended, momentumPhase: .none, layoutGeneration: 5))])
    }

    @Test func scrollCarriesHeldModifiersAndIgnoresUnusableDistances() {
        var mapper = MarionetteInputMapper()
        _ = mapper.map(.key(keysym: Keysym.metaLeft, down: true), target: testTarget)
        guard case .scroll(let scroll)? = mapper.map(
            .scroll(x: 1, y: 1, deltaX: .nan, deltaY: .infinity, phase: .changed, buttons: []), target: testTarget).first
        else {
            Issue.record("no scroll event")
            return
        }
        #expect(scroll.modifiers == .leftOption)
        #expect(scroll.deltaX == 0)
        #expect(scroll.deltaY == 0)
    }
}

// MARK: - Sign-in questions

struct MarionettePromptPolicyTests {
    private static let credentials = MacCredentials(username: "example-user", password: "example-password")
    private static func request(attempt: Int) -> SessionPrompt {
        .credentials(CredentialRequest(context: .remoteDesktop(host: "mac-mini.local"), attempt: attempt,
                                       previousFailure: attempt > 1 ? "refused" : nil))
    }

    @Test func theFirstRequestIsAnswered() {
        #expect(MarionettePromptPolicy.response(to: Self.request(attempt: 1), credentials: Self.credentials)
                == .credentials(username: "example-user", password: "example-password"))
    }

    @Test func aRequestAfterARefusalIsCancelled() {
        for attempt in [2, 3, 0, -1] {
            #expect(MarionettePromptPolicy.response(to: Self.request(attempt: attempt), credentials: Self.credentials) == .cancel)
        }
        // And there is nothing to answer with once they have been given.
        #expect(MarionettePromptPolicy.response(to: Self.request(attempt: 1), credentials: nil) == .cancel)
    }

    @Test func everyOtherQuestionIsDeclined() {
        let prompts: [SessionPrompt] = [
            .sessionSelect(SessionSelectRequest(consoleUser: "Someone Else")),
            .sessionSelect(SessionSelectRequest(consoleUser: "Someone Else", choices: [.askToShareConsole])),
            .sessionSelect(SessionSelectRequest(consoleUser: "Someone Else", choices: [.logInAsSelf])),
            .hostKey(HostKeyChallenge(host: "mac-mini.local", port: 22, algorithm: "ssh-ed25519",
                                      fingerprint: "SHA256:example", status: .unknown)),
            .keyPassphrase(KeyPassphraseRequest(keyName: "example")),
            .keyboardInteractive(KeyboardInteractiveRequest(context: .sshTunnel(host: "mac-mini.local"), title: "",
                                                            instruction: "", questions: [])),
        ]
        for prompt in prompts {
            #expect(MarionettePromptPolicy.response(to: prompt, credentials: Self.credentials) == .cancel)
        }
    }

    @Test func theHandlerGivesTheCredentialsOutOnce() async {
        let handler = MarionettePrompts(credentials: Self.credentials)
        #expect(await handler.resolve(Self.request(attempt: 1)) == .credentials(username: "example-user", password: "example-password"))
        #expect(!handler.declinedRepeatSignIn)
        // Asked again, in any form, it has nothing to give.
        #expect(await handler.resolve(Self.request(attempt: 1)) == .cancel)
        #expect(await handler.resolve(Self.request(attempt: 2)) == .cancel)
        #expect(handler.declinedRepeatSignIn)
        #expect(!handler.declinedSessionChoice)
    }

    @Test func theHandlerRemembersADeclinedSessionChoiceAndForgets() async {
        let handler = MarionettePrompts(credentials: Self.credentials)
        #expect(await handler.resolve(.sessionSelect(SessionSelectRequest(consoleUser: "Someone Else"))) == .cancel)
        #expect(handler.declinedSessionChoice)
        handler.forget()
        #expect(await handler.resolve(Self.request(attempt: 1)) == .cancel)
    }
}

// MARK: - Failures

struct MarionetteFailureMappingTests {
    private func reason(_ failure: ConnectionFailure, step: MarionetteFailureContext.Step = .signingIn,
                        refused: Bool = false, declinedSession: Bool = false,
                        transport: String? = nil) -> EngineEndReason {
        MarionetteFailureContext.endReason(for: failure, context: MarionetteFailureContext(
            step: step, signInWasRefused: refused, declinedSessionChoice: declinedSession, transportFailure: transport))
    }

    private func isIncompatible(_ reason: EngineEndReason) -> Bool {
        if case .incompatible = reason { true } else { false }
    }

    @Test func aRefusedSignInIsAuthenticationFailed() {
        #expect(reason(.authenticationFailed(detail: "server words")) == .authenticationFailed)
        // The refused request for a second connection, and the declined
        // second question, both reach the engine as "cancelled".
        #expect(reason(.cancelled, refused: true) == .authenticationFailed)
    }

    @Test func aDeclinedSessionChoiceIsExplainedAndNotRetried() {
        let result = reason(.cancelled, declinedSession: true)
        #expect(isIncompatible(result))
        #expect(isIncompatible(reason(.cancelled)))
    }

    @Test func unreachableMeansTheConnectionNeverOpened() {
        #expect(reason(.unreachable(host: "mac-mini.local", detail: "library words"), step: .opening,
                       transport: "The Mac refused the connection. Screen Sharing may be turned off.")
                == .unreachable(detail: "The Mac refused the connection. Screen Sharing may be turned off."))
        #expect(reason(.timedOut(phase: .reachingHost), step: .opening) == .unreachable(detail: "The Mac did not answer in time."))
        // Once TCP was open the same failures are not retried: the session
        // would sign in again by itself after `.unreachable`.
        for step in [MarionetteFailureContext.Step.negotiating, .signingIn, .awaitingPicture] {
            #expect(isIncompatible(reason(.unreachable(host: "mac-mini.local", detail: "x"), step: step)))
            #expect(isIncompatible(reason(.timedOut(phase: .reachingHost), step: step)))
            #expect(isIncompatible(reason(.timedOut(phase: .negotiating), step: step)))
        }
        #expect(reason(.timedOut(phase: .preparingDisplays), step: .awaitingPicture)
                == .incompatible(detail: "The Mac signed in but its screen did not arrive."))
    }

    @Test func securityRefusalsKeepTheirMeaning() {
        #expect(reason(.serverNotAuthenticated(detail: "x")) == .serverNotAuthenticated)
        #expect(reason(.identityUnverifiable(detail: "x")) == .serverNotAuthenticated)
        #expect(reason(.notEncrypted(detail: "x")) == .streamNotEncrypted)
        // The library's sentence for a server with no SRP sign-in, as written
        // at `ARDConnection.swift:167`.
        #expect(reason(.unsupportedServer(detail: "the server offers no login that proves its identity (offered [Diffie-Hellman (30)])"))
                == .serverNotAuthenticated)
        #expect(isIncompatible(reason(.unsupportedServer(detail: "the server offers no login this client can perform (offered [])"))))
        #expect(reason(.localNetworkDenied) == .localNetworkDenied)
    }

    @Test func noTextFromTheLibraryOrTheMacIsPassedOn() {
        let marker = "MARKER-7731"
        let failures: [ConnectionFailure] = [
            .unreachable(host: marker, detail: marker), .timedOut(phase: .negotiating),
            .authenticationFailed(detail: marker), .permissionDenied(detail: marker), .hostKeyRejected(host: marker),
            .localNetworkDenied, .tunnelFailed(detail: marker), .unsupportedServer(detail: marker),
            .otherProtocol(detail: marker), .modeUnavailable(mode: .highPerformance, reason: .notSupportedByServer),
            .busy(detail: marker), .protocolViolation(detail: marker), .serverNotAuthenticated(detail: marker),
            .identityUnverifiable(detail: marker), .notEncrypted(detail: marker), .cancelled,
        ]
        for failure in failures {
            for step in [MarionetteFailureContext.Step.opening, .negotiating, .signingIn, .awaitingPicture] {
                #expect(!"\(reason(failure, step: step))".contains(marker))
            }
        }
        for ended in [RemoteDesktopCore.DisconnectReason.remoteClosed(detail: marker), .connectionLost(detail: marker),
                      .protocolViolation(detail: marker), .mediaStalled(.silent), .userInitiated] {
            #expect(!"\(MarionetteEngine.endReason(for: ended, transportFailure: nil))".contains(marker))
        }
    }

    @Test func onlyRecoverableEndsOfASessionAreReportedAsALostConnection() {
        let reasons: [RemoteDesktopCore.DisconnectReason] = [
            .userInitiated, .remoteClosed(detail: nil), .connectionLost(detail: "x"),
            .mediaStalled(.silent), .mediaStalled(.lossy), .protocolViolation(detail: "x"),
        ]
        for ended in reasons {
            let result = MarionetteEngine.endReason(for: ended, transportFailure: nil)
            let isLost = if case .connectionLost = result { true } else { false }
            #expect(isLost == ended.isRecoverable, "\(ended)")
            #expect(isLost || isIncompatible(result))
        }
        #expect(MarionetteEngine.endReason(for: .connectionLost(detail: "x"), transportFailure: "The network path to the Mac was lost.")
                == .connectionLost(detail: "The network path to the Mac was lost."))
    }
}

// MARK: - Pointer image and position

struct MarionetteCursorTests {
    private static func shape(width: Int, height: Int, scale: Double = 1) -> CursorImage {
        CursorImage(id: 1, pixelSize: PixelSize(width: width, height: height),
                    bgraPixels: Data(repeating: 0xFF, count: width * height * 4),
                    hotspot: PixelPoint(x: 1, y: 2), scale: scale)
    }

    @Test func theShapeIsScaledToTheDisplaysPixels() throws {
        // A point-sized shape on a display with two pixels per point.
        let doubled = try #require(MarionetteCursor.image(from: Self.shape(width: 4, height: 6), displayScale: 2))
        #expect(doubled.image.width == 8)
        #expect(doubled.image.height == 12)
        #expect(doubled.hotspot == CGPoint(x: 2, y: 4))
        // One pixel per point: used as it is.
        let same = try #require(MarionetteCursor.image(from: Self.shape(width: 4, height: 6), displayScale: 1))
        #expect(same.image.width == 4)
        #expect(same.image.height == 6)
        #expect(same.hotspot == CGPoint(x: 1, y: 2))
        #expect(same.image.bitsPerPixel == 32)
        #expect(same.image.bytesPerRow == 16)
        // A shape that already has two pixels per point.
        let dense = try #require(MarionetteCursor.image(from: Self.shape(width: 4, height: 6, scale: 2), displayScale: 2))
        #expect(dense.image.width == 4)
    }

    @Test func aShapeThatDoesNotMatchItsSizeIsRefused() {
        let short = CursorImage(id: 2, pixelSize: PixelSize(width: 4, height: 4), bgraPixels: Data(count: 60),
                                hotspot: .zero)
        #expect(MarionetteCursor.image(from: short, displayScale: 1) == nil)
        #expect(MarionetteCursor.image(from: Self.shape(width: 0, height: 4), displayScale: 1) == nil)
        #expect(MarionetteCursor.scaleFactor(imageScale: 0, displayScale: 2) == 1)
        #expect(MarionetteCursor.scaleFactor(imageScale: 1, displayScale: .nan) == 1)
        #expect(MarionetteCursor.scaleFactor(imageScale: 1, displayScale: 2) == 2)
    }

    @Test func aDesktopPositionBecomesAPixelOfTheDisplay() {
        let display = PixelRect(x: 1920, y: 0, width: 3840, height: 2160)
        let inside = MarionetteCursor.position(PixelPoint(x: 2020.7, y: 15.2), in: display)
        #expect(inside?.x == 100)
        #expect(inside?.y == 15)
        // On another display: not reported.
        #expect(MarionetteCursor.position(PixelPoint(x: 100, y: 100), in: display) == nil)
        #expect(MarionetteCursor.position(PixelPoint(x: .nan, y: 0), in: display) == nil)
    }

    @Test func aReportSoonAfterTheEnginesOwnMoveIsAnEcho() {
        let window = MarionetteEngine.pointerEchoWindow
        #expect(!MarionetteEngine.isEchoOfOwnPointer(now: 5_000, lastOwnPointerAt: 0))
        #expect(MarionetteEngine.isEchoOfOwnPointer(now: 10_000 + window - 1, lastOwnPointerAt: 10_000))
        #expect(!MarionetteEngine.isEchoOfOwnPointer(now: 10_000 + window, lastOwnPointerAt: 10_000))
    }
}

// MARK: - The library's picture buffers

/// The adapter publishes the library's own pixel buffers and relies on the
/// pool behind them for two things: that a buffer something still holds is
/// never handed out again, and that the way MiniBeach holds pictures always
/// leaves the library one to fill. These tests exercise the library's real
/// pool (`SnapshotBuffers`, used by `Framebuffer.swift:24`) with pictures
/// held the way the app holds them. Simulator only.
struct MarionettePictureBufferTests {
    /// Who holds a picture: the library's hub (its newest), MiniBeach's
    /// mailbox (the one waiting), and the renderer (the one on screen).
    private final class Holders {
        var pool = SnapshotBuffers()
        let region = PixelRect(x: 0, y: 0, width: 256, height: 144)
        var hubLatest: CVReadOnlyPixelBuffer?
        var waiting: CVReadOnlyPixelBuffer?
        var onScreen: CVReadOnlyPixelBuffer?
        var surfacesSeen = Set<IOSurfaceID>()
        var textures: [IOSurfaceID: MTLTexture] = [:]
        let device = MTLCreateSystemDefaultDevice()

        static func surfaceID(_ buffer: CVReadOnlyPixelBuffer) -> IOSurfaceID {
            buffer.withUnsafeBuffer { IOSurfaceGetID(CVPixelBufferGetIOSurface($0)!.takeUnretainedValue()) }
        }

        /// The library makes a picture and publishes it. False when its
        /// pool has no buffer to give.
        func libraryPublishes() -> Bool {
            guard let picture = pool.buffer(for: region)?.finish() else { return false }
            hubLatest = picture
            surfacesSeen.insert(Self.surfaceID(picture))
            return true
        }

        /// The adapter's one task hands the newest picture to the mailbox.
        func adapterForwards() {
            waiting = hubLatest
        }

        /// The renderer takes the waiting picture and keeps a texture for
        /// its surface, as `DesktopRenderer` does.
        func rendererTakes() {
            guard let picture = waiting else { return }
            onScreen = picture
            waiting = nil
            let id = Self.surfaceID(picture)
            guard textures[id] == nil, let device else { return }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: region.width,
                                                                      height: region.height, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            picture.withUnsafeBuffer { buffer in
                textures[id] = device.makeTexture(descriptor: descriptor,
                                                  iosurface: CVPixelBufferGetIOSurface(buffer)!.takeUnretainedValue(), plane: 0)
            }
        }

        var heldSurfaces: Set<IOSurfaceID> {
            Set([hubLatest, waiting, onScreen].compactMap { $0 }.map(Self.surfaceID))
        }
    }

    @Test func aHeldPictureIsNeverHandedOutAgainAndOneBufferIsAlwaysLeft() throws {
        let holders = Holders()
        #expect(holders.pool.limit == 3)

        #expect(holders.libraryPublishes())
        holders.adapterForwards()
        holders.rendererTakes()                     // A on screen
        #expect(holders.libraryPublishes())
        holders.adapterForwards()                   // B waiting, A on screen
        #expect(holders.heldSurfaces.count == 2)

        // The renderer is behind. The library can still make a picture, and
        // it is in neither surface the renderer may read.
        let reserved = holders.heldSurfaces
        #expect(holders.libraryPublishes())         // C: newest, not yet forwarded
        let newest = try #require(holders.hubLatest)
        #expect(!reserved.contains(Holders.surfaceID(newest)))

        // All three are held for this moment only. The pool gives nothing,
        // which is what the library retries after.
        #expect(holders.heldSurfaces.count == 3)
        #expect(holders.pool.buffer(for: holders.region) == nil)

        // The adapter forwards C, which replaces B in the mailbox. One
        // buffer is free again, and it is not one the renderer may read.
        holders.adapterForwards()
        #expect(holders.heldSurfaces.count == 2)
        let stillReserved = holders.heldSurfaces
        #expect(holders.libraryPublishes())
        #expect(!stillReserved.contains(Holders.surfaceID(try #require(holders.hubLatest))))
    }

    /// A renderer that has stopped taking pictures (the app in the
    /// background) does not starve the library either.
    @Test func aStoppedRendererStillLeavesABufferToFill() {
        let holders = Holders()
        #expect(holders.libraryPublishes())
        holders.adapterForwards()
        holders.rendererTakes()
        for _ in 0..<50 {
            #expect(holders.libraryPublishes())
            holders.adapterForwards()
        }
        #expect(holders.surfacesSeen.count <= 3)
    }

    /// The renderer keeps one texture per surface for the life of a
    /// connection. That stays small only if the pool keeps handing out the
    /// same few surfaces, also across a pause longer than the pool's
    /// one-second buffer age.
    @Test func theSameFewSurfacesComeBackAfterAPause() async throws {
        let holders = Holders()
        func burst() {
            for step in 0..<40 {
                #expect(holders.libraryPublishes())
                holders.adapterForwards()
                // Every other picture is skipped by the renderer.
                if step.isMultiple(of: 2) { holders.rendererTakes() }
            }
            holders.rendererTakes()
        }
        burst()
        for _ in 0..<2 {
            try await Task.sleep(for: .milliseconds(1300))
            burst()
        }
        #expect(holders.surfacesSeen.count <= 3)
        #expect(holders.textures.count <= 3)
    }
}

// MARK: - Transport

struct MarionetteTransportTests {
    @Test func itNeverClaimsToBeATunnelOrToCarryDatagrams() async {
        // A name that cannot be looked up, so that nothing here could reach
        // anything even if a channel were opened.
        let transport = MarionetteTransport(host: "offline.invalid", port: 59999) {}
        // A tunnel would switch the library's encryption requirement off
        // (`AppleScreenSharingBackend.swift:156`).
        #expect(transport.isTunnelled == false)
        #expect(transport.supportsDatagrams == false)
        #expect(transport.peer == Endpoint(host: "offline.invalid", port: 59999))
        await #expect(throws: TransportError.self) {
            _ = try await transport.openDatagramChannel(DatagramOptions(remotePort: 59999))
        }
        // Nothing was opened by any of that.
        #expect(transport.refusedSecondStream == false)
        #expect(transport.failureSummary == nil)
    }

    @Test func openFailuresBecomeTheLibrarysCases() {
        #expect(MarionetteOpenFailure.localNetworkDenied.transportError == .localNetworkDenied)
        #expect(MarionetteOpenFailure.timedOut.transportError == .timedOut)
        #expect(MarionetteOpenFailure(.posix(.ECONNREFUSED)) == .refused)
        #expect(MarionetteOpenFailure(.posix(.ETIMEDOUT)) == .timedOut)
        #expect(MarionetteOpenFailure(.posix(.EHOSTUNREACH)) == .noRoute)
        #expect(MarionetteOpenFailure(.posix(.ENETDOWN)) == .noRoute)
        #expect(MarionetteOpenFailure(.posix(.EACCES)) == .other(code: EACCES))
        #expect(MarionetteOpenFailure(.dns(-65538)) == .nameNotFound)
        for failure in [MarionetteOpenFailure.refused, .nameNotFound, .noRoute] {
            #expect(failure.transportError == .unreachable(detail: failure.summary))
        }
        #expect(MarionetteOpenFailure.other(code: 13).transportError == .other(detail: "The connection could not be opened (error 13)."))
        // An open stream that fails.
        #expect(MarionetteByteStream.streamError(for: .posix(.ETIMEDOUT)) == .timedOut)
        // The library's own transport reports these four as the Mac closing
        // the connection, which ends a session without a reconnect.
        for code in [POSIXErrorCode.ECONNRESET, .EPIPE, .ENOTCONN, .ECANCELED] {
            #expect(MarionetteByteStream.streamError(for: .posix(code)) == .closed)
        }
        #expect(MarionetteByteStream.streamError(for: .posix(.ECONNABORTED)) == .other(detail: "The connection to the Mac was aborted."))
        #expect(MarionetteByteStream.streamError(for: .posix(.ENETUNREACH)) == .unreachable(detail: "The network path to the Mac was lost."))
    }

    @Test func bytesPassBothWaysUnchangedAndEachWriteLeavesAtOnce() async throws {
        let peer = try LoopbackPeer(.greet(Data("0123456789".utf8)))
        let port = try await peer.start()
        defer { peer.stop() }
        let opened = TestBox(0)
        let transport = MarionetteTransport(host: "127.0.0.1", port: port) { opened.update { $0 += 1 } }
        let stream = try await transport.openStream(port: port)
        #expect(opened.value == 1)

        // Reading: never more than asked for, everything in order.
        let first = try #require(try await stream.read(upTo: 4))
        #expect(first.count >= 1 && first.count <= 4)
        var read = first
        while read.count < 10 {
            let more = try #require(try await stream.read(upTo: 4))
            #expect(more.count >= 1 && more.count <= 4)
            read.append(more)
        }
        #expect(read == Data("0123456789".utf8))

        // Writing: a one-byte write is on the wire before the next one is
        // made. Nothing is held back or joined to a later write here.
        try await stream.write(Data("RFB 003.889\n".utf8))
        try await stream.write(Data([36]))
        #expect(await eventually { peer.received == Data("RFB 003.889\n".utf8) + Data([36]) })
        try await stream.write(Data([1, 2, 3]))
        #expect(await eventually { peer.received == Data("RFB 003.889\n".utf8) + Data([36, 1, 2, 3]) })

        // The peer closes in good order: the end of the stream is nil, and
        // stays nil.
        peer.closeConnection()
        #expect(try await stream.read(upTo: 16) == nil)
        #expect(try await stream.read(upTo: 16) == nil)

        // Closing is safe to repeat, ends later reads and refuses writes.
        await stream.close()
        await stream.close()
        transport.closeNow()
        #expect(try await stream.read(upTo: 16) == nil)
        await #expect(throws: TransportError.closed) { try await stream.write(Data([9])) }
        #expect(await eventually { peer.clientClosures == 1 })
    }

    @Test func aLocalCloseEndsAWaitingRead() async throws {
        let peer = try LoopbackPeer(.silent)
        let port = try await peer.start()
        defer { peer.stop() }
        let transport = MarionetteTransport(host: "127.0.0.1", port: port) {}
        let stream = try await transport.openStream(port: port)
        let reader = Task { try await stream.read(upTo: 64) }
        try await Task.sleep(for: .milliseconds(100))
        transport.closeNow()
        #expect(try await reader.value == nil)
    }

    @Test func onlyOneStreamIsEverOpened() async throws {
        let peer = try LoopbackPeer(.silent)
        let port = try await peer.start()
        defer { peer.stop() }
        let transport = MarionetteTransport(host: "127.0.0.1", port: port) {}
        let stream = try await transport.openStream(port: port)
        #expect(transport.refusedSecondStream == false)

        // What the library does after a refused sign-in: close, and ask for
        // a new connection. It gets none.
        await stream.close()
        await #expect(throws: CancellationError.self) { _ = try await transport.openStream(port: port) }
        #expect(transport.refusedSecondStream)
        try await Task.sleep(for: .milliseconds(200))
        #expect(peer.connectionCount == 1)
    }

    @Test func aClosedTransportOpensNothing() async throws {
        let peer = try LoopbackPeer(.silent)
        let port = try await peer.start()
        defer { peer.stop() }
        let transport = MarionetteTransport(host: "127.0.0.1", port: port) {}
        transport.closeNow()
        await #expect(throws: CancellationError.self) { _ = try await transport.openStream(port: port) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(peer.connectionCount == 0)
    }
}

// MARK: - The engine against something that is not the Mac

/// The whole engine, library included, against a loopback listener that
/// behaves like something the engine must refuse. In each case the engine
/// has to end once, with the right reason, having opened one connection and
/// sent nothing that depends on the account.
///
/// The name and password here are made-up strings. In every case below the
/// library refuses the server before it would send either.
struct MarionetteEngineRefusalTests {
    private static let madeUp = MacCredentials(username: "example-user", password: "example-password")
    private static let appleVersion = Data("RFB 003.889\n".utf8)

    private struct Outcome {
        let sink: RecordingSink
        let frames: MiniBeach.FrameMailbox
        let peer: LoopbackPeer
        let engine: MarionetteEngine
    }

    private func run(_ behaviour: LoopbackPeer.Behaviour, credentials: MacCredentials? = Self.madeUp) async throws -> Outcome {
        let peer = try LoopbackPeer(behaviour)
        let port = try await peer.start()
        let sink = RecordingSink(credentials: credentials)
        let frames = MiniBeach.FrameMailbox()
        let engine = MarionetteEngine()
        engine.start(target: EngineTarget(host: "127.0.0.1", port: Int(port)), events: sink, frames: frames, input: InputQueue())
        return Outcome(sink: sink, frames: frames, peer: peer, engine: engine)
    }

    /// Nothing was shown, the end was reported exactly once, and the engine
    /// closed what it had opened. `closures` is how many connections the
    /// listener should see the engine close.
    private func expectClosedWithNothingShown(_ outcome: Outcome, connections: Int = 1, closures: Int? = nil) async {
        let closures = closures ?? connections
        #expect(await eventually { outcome.peer.clientClosures == closures })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(outcome.sink.ends.count == 1)
        #expect(outcome.sink.protections.isEmpty)
        #expect(outcome.sink.cursorAndPointerCallbacks == 0)
        #expect(outcome.frames.takeLatest() == nil)
        #expect(!outcome.sink.phases.contains(.waitingForFirstFrame))
        #expect(outcome.peer.connectionCount == connections)
        // Stopping afterwards is silent.
        outcome.engine.stop()
        outcome.engine.stop()
        #expect(outcome.sink.ends.count == 1)
        outcome.peer.stop()
    }

    @Test func aServerThatIsNotAMacIsSentNothing() async throws {
        let outcome = try await run(.greet(Data("RFB 003.008\n".utf8)))
        #expect(await eventually { !outcome.sink.ends.isEmpty })
        #expect(outcome.sink.ends == [.incompatible(detail: "The computer that answered is not a Mac with Screen Sharing.")])
        #expect(outcome.sink.phases == [.connecting, .connecting, .authenticating])
        await expectClosedWithNothingShown(outcome)
        #expect(outcome.peer.received.isEmpty)
    }

    /// The owner's rule, end to end: something that speaks the Mac's
    /// protocol but offers no sign-in that proves it is the Mac gets the
    /// version line and nothing else, and no other sign-in is tried.
    @Test func aServerWithoutTheMutualSignInGetsOnlyTheVersionLine() async throws {
        // One method offered: 30, which would send the password to whoever
        // answered.
        let outcome = try await run(.greet(Self.appleVersion + Data([1, 30])))
        #expect(await eventually { !outcome.sink.ends.isEmpty })
        #expect(outcome.sink.ends == [.serverNotAuthenticated])
        await expectClosedWithNothingShown(outcome)
        #expect(outcome.peer.received == Self.appleVersion)
    }

    @Test func aServerOfferingOnlyAnUnencryptedSessionGetsOnlyTheVersionLine() async throws {
        // One method offered: 2, after which a session cannot be encrypted.
        let outcome = try await run(.greet(Self.appleVersion + Data([1, 2])))
        #expect(await eventually { !outcome.sink.ends.isEmpty })
        #expect(outcome.sink.ends == [.streamNotEncrypted])
        await expectClosedWithNothingShown(outcome)
        #expect(outcome.peer.received == Self.appleVersion)
    }

    @Test func aRefusalBeforeSignInIsReportedWithoutTheServersWords() async throws {
        let words = Data("MARKER-7731 too many attempts".utf8)
        var refusal = Self.appleVersion + Data([0, 0, 0, 0, UInt8(words.count)])
        refusal.append(words)
        let outcome = try await run(.greet(refusal))
        #expect(await eventually { !outcome.sink.ends.isEmpty })
        #expect(outcome.sink.ends == [.incompatible(detail: "The Mac refused the connection.")])
        await expectClosedWithNothingShown(outcome)
        #expect(outcome.peer.received == Self.appleVersion)
    }

    /// A connection that opens and then closes is not "unreachable": the
    /// session would answer that by signing in again by itself.
    @Test func aHangUpAfterConnectingIsNotRetried() async throws {
        let outcome = try await run(.hangUp)
        #expect(await eventually { !outcome.sink.ends.isEmpty })
        #expect(outcome.sink.ends == [.incompatible(detail: "The connection to the Mac ended before sign-in began.")])
        // The listener closed this one itself and does not watch it further.
        await expectClosedWithNothingShown(outcome, connections: 1, closures: 0)
        #expect(outcome.peer.received.isEmpty)
    }

    @Test func stoppingWhileConnectingIsSilentAndClosesTheConnection() async throws {
        let outcome = try await run(.silent)
        #expect(await eventually { outcome.sink.phases.contains(.authenticating) })
        outcome.engine.stop()
        #expect(await eventually { outcome.peer.clientClosures == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(outcome.sink.ends.isEmpty)
        #expect(outcome.sink.phases == [.connecting, .connecting, .authenticating])
        #expect(outcome.peer.received.isEmpty)
        #expect(outcome.peer.connectionCount == 1)
        outcome.peer.stop()
    }

    @Test func nothingIsOpenedForAnEmptyOrOverlongName() async throws {
        let empty = try await run(.silent, credentials: MacCredentials(username: "  ", password: "example-password"))
        #expect(await eventually { !empty.sink.ends.isEmpty })
        #expect(empty.sink.ends == [.authenticationFailed])
        await expectClosedWithNothingShown(empty, connections: 0)

        let long = try await run(.silent, credentials: MacCredentials(username: String(repeating: "n", count: 256),
                                                                      password: "example-password"))
        #expect(await eventually { !long.sink.ends.isEmpty })
        #expect(long.sink.ends == [.incompatible(detail: "The name or password is longer than the Mac's sign-in can carry.")])
        await expectClosedWithNothingShown(long, connections: 0)
    }

    @Test func stoppingBeforeCredentialsAreGivenOpensNothing() async throws {
        let outcome = try await run(.silent, credentials: nil)
        #expect(outcome.sink.isWaitingForCredentials)
        outcome.engine.stop()
        // Credentials that arrive after the stop are not used.
        outcome.sink.answer(Self.madeUp)
        try await Task.sleep(for: .milliseconds(300))
        #expect(outcome.sink.ends.isEmpty)
        #expect(outcome.sink.phases == [.connecting])
        #expect(outcome.peer.connectionCount == 0)
        outcome.peer.stop()
    }

    @Test func decliningToGiveCredentialsEndsQuietly() async throws {
        let outcome = try await run(.silent, credentials: nil)
        outcome.sink.answer(nil)
        #expect(await eventually { !outcome.sink.ends.isEmpty })
        #expect(outcome.sink.ends == [.stopped])
        #expect(outcome.peer.connectionCount == 0)
        outcome.peer.stop()
    }

    /// The check is the engine's own, and it comes first: before the engine
    /// asks for credentials and before it asks the back end for anything.
    /// So the back end here is a stand-in that counts the calls it gets and
    /// opens nothing, and the addresses are ones that lead nowhere even if
    /// the check were to let them through.
    @Test func anAddressThatCannotBeOneIsRefusedBeforeAnythingElse() async {
        let invalid = [EngineTarget(host: "   ", port: 59999), EngineTarget(host: "offline.invalid", port: 0),
                       EngineTarget(host: "offline.invalid", port: 70_000)]
        for target in invalid {
            let connects = TestBox(0)
            let backend = FakeLibraryBackend { (_: ConnectionRequest) throws(ConnectionFailure) -> any RemoteDesktopCore.RemoteSession in
                connects.update { $0 += 1 }
                throw ConnectionFailure.cancelled
            }

            // A sink with credentials to hand over at once: were the engine
            // to ask, it would go on to the back end.
            let ready = RecordingSink(credentials: Self.madeUp)
            MarionetteEngine(backend: backend).start(target: target, events: ready, frames: MiniBeach.FrameMailbox(),
                                                     input: InputQueue())
            #expect(ready.ends == [.unreachable(detail: "The Mac's address is not valid.")])

            // A sink that keeps a request waiting: the engine never asked.
            let waiting = RecordingSink(credentials: nil)
            MarionetteEngine(backend: backend).start(target: target, events: waiting, frames: MiniBeach.FrameMailbox(),
                                                     input: InputQueue())
            #expect(waiting.ends == [.unreachable(detail: "The Mac's address is not valid.")])
            #expect(!waiting.isWaitingForCredentials)

            // Time for a call to the back end to have been made.
            try? await Task.sleep(for: .milliseconds(300))
            #expect(connects.value == 0, "host \"\(target.host)\" port \(target.port)")
            #expect(ready.ends.count == 1 && waiting.ends.count == 1)
            #expect(ready.phases == [.connecting] && waiting.phases == [.connecting])
        }
    }
}
