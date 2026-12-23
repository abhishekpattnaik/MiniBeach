import Foundation
import RemoteDesktopCore

/// Translation of MiniBeach's input events into the library's.
///
/// Everything here is plain data in, plain data out: no session, no network,
/// no clock. `MarionetteEngine`'s sender calls it; the unit tests call it
/// directly.
///
/// MiniBeach's events carry X11 keysyms and framebuffer pixels
/// (`RemoteInputEvent`). The library takes physical keys, characters and
/// positions inside one display (`Input.swift:348-362`), and turns them back
/// into keysyms itself when it writes to a Mac (`ARDSessionCore.swift:422-446`,
/// `X11Keysym.swift:190-211`). The tables below are therefore checked against
/// the library's own in the unit tests, by asking the library which keysym it
/// would send for each event this file produces.

/// Where pointer and scroll events are aimed: one display of the Mac, as the
/// library's current layout describes it.
struct MarionetteInputTarget: Sendable, Equatable {
    var display: DisplayID
    /// The display's size in its own pixels, which are MiniBeach's
    /// framebuffer pixels. Nil when the layout no longer has the display.
    var size: PixelSize?
    /// The display's pixels per point (`Display.swift:39-40`).
    var scale: Double
    /// The layout the positions are computed against. The library drops the
    /// position of a pointer event made for any other generation, and keeps
    /// only its press or release (`ARDSessionCore.swift:448-461`), so this is
    /// read fresh for every batch.
    var layoutGeneration: UInt64

    /// A framebuffer pixel as a position inside the display, kept on it.
    func position(x: Int, y: Int) -> PixelPoint {
        guard let size, !size.isEmpty else { return PixelPoint(x: Double(max(x, 0)), y: Double(max(y, 0))) }
        return PixelPoint(x: Double(min(max(x, 0), size.width - 1)),
                          y: Double(min(max(y, 0), size.height - 1)))
    }
}

/// Turns keysyms into the library's key events.
///
/// It follows what the library's own viewer sends for a software keyboard,
/// so that a Mac is written the same keys by MiniBeach as by that viewer.
/// The viewer's rules are in upstream
/// `Packages/RemoteDesktopInteraction/Sources/RemoteDesktopInteraction/KeyTranslator.swift:57-120`
/// at the pinned commit (Copyright © 2026 Turing Software, LLC; Apache-2.0,
/// whose text is in `Vendor/Marionette/LICENSE-APACHE`). That package is not
/// vendored. Two things in this file come from that one, and both are
/// listed in `THIRD-PARTY-NOTICES.md`:
///
/// - The rows of `usLayout` are reproduced from its US-layout table
///   (`KeyTranslator.swift:134-144`) unchanged, with a row for the space bar
///   added.
/// - The rules below were read there and written out again here for keysym
///   input.
///
/// The rules:
///
/// - A key with a name (Return, Tab, arrows and so on) and each modifier is
///   sent as that physical key.
/// - A character a US keyboard can type is sent as the key that types it,
///   with the character. While Command, Control or Option is held the press
///   is a shortcut: the key is what matters, and a character that needs
///   Shift ("?" for Command-?) gets a Shift press around it when Shift is not
///   already held.
/// - With Shift latched and no other modifier, such a character is sent as
///   what its key types with Shift. This one is MiniBeach's own rule: the
///   viewer sends the text as typed, which leaves a latched Shift without
///   effect on a letter.
/// - Any other character (an accented letter, an emoji) is sent as text
///   (`InputEvent.text`, `Input.swift:350-352`), which the library types as
///   one keysym press and release per Unicode scalar, or per UTF-16 unit for
///   a Mac above U+FFFF (`ARDSessionCore.swift:442-446`,
///   `X11Keysym.swift:121-130`). A key event cannot carry those: it has room
///   for one keysym (`X11Keysym.swift:202-204`).
///
/// One difference from the viewer in form, none on the wire: the viewer
/// hands plainly typed text to the library as text, a press and release at
/// once. MiniBeach's press and release arrive separately, so a US-layout
/// character goes as its key, down and then up. Either way the Mac is
/// written that character's keysym down and up. The latched-Shift rule
/// above is the one case where the keysym written differs from the
/// viewer's.
///
/// The one piece of state is which modifiers are down, which the library
/// wants on every key event (`Input.swift:164-165`) and uses to decide
/// whether a press is a shortcut (`X11Keysym.swift:194-201`).
struct MarionetteKeyMapper: Sendable {
    /// The keysym MiniBeach's input layer sends for each Mac modifier.
    ///
    /// These are the keysyms the library itself puts on the wire to a Mac for
    /// the left-hand modifier keys (`X11Keysym.swift:71-77` with the Mac
    /// style: Meta for Option, Super for Command), so what the input layer
    /// records as held is what the Mac was sent.
    static let modifierKeysyms: [MacModifier: UInt32] = [
        .command: Keysym.superLeft,
        .option: Keysym.metaLeft,
        .control: Keysym.controlLeft,
        .shift: Keysym.shiftLeft,
    ]

    /// The physical key for each of those four keysyms.
    static let modifierKeys: [UInt32: KeyCode] = [
        Keysym.superLeft: .leftCommand,
        Keysym.metaLeft: .leftOption,
        Keysym.controlLeft: .leftControl,
        Keysym.shiftLeft: .leftShift,
    ]

    /// Keys that are named by what they do, not by a character.
    static let namedKeys: [UInt32: KeyCode] = [
        Keysym.return: .returnOrEnter,
        Keysym.tab: .tab,
        Keysym.backspace: .deleteBackward,
        Keysym.escape: .escape,
        Keysym.left: .leftArrow,
        Keysym.right: .rightArrow,
        Keysym.up: .upArrow,
        Keysym.down: .downArrow,
        Keysym.home: .home,
        Keysym.end: .end,
        Keysym.pageUp: .pageUp,
        Keysym.pageDown: .pageDown,
        Keysym.forwardDelete: .deleteForward,
    ]

    /// A US keyboard: each key that types a character, with what it types
    /// alone and with Shift. Every row but the last is reproduced from
    /// upstream `KeyTranslator.swift:134-144` (Apache-2.0; see the note on
    /// this type). The library has the same table for its own use
    /// (`X11Keysym.swift:153-183`) but does not make it public.
    static let usLayout: [(key: KeyCode, plain: Character, shifted: Character)] = [
        (.a, "a", "A"), (.b, "b", "B"), (.c, "c", "C"), (.d, "d", "D"), (.e, "e", "E"), (.f, "f", "F"),
        (.g, "g", "G"), (.h, "h", "H"), (.i, "i", "I"), (.j, "j", "J"), (.k, "k", "K"), (.l, "l", "L"),
        (.m, "m", "M"), (.n, "n", "N"), (.o, "o", "O"), (.p, "p", "P"), (.q, "q", "Q"), (.r, "r", "R"),
        (.s, "s", "S"), (.t, "t", "T"), (.u, "u", "U"), (.v, "v", "V"), (.w, "w", "W"), (.x, "x", "X"),
        (.y, "y", "Y"), (.z, "z", "Z"),
        (.digit1, "1", "!"), (.digit2, "2", "@"), (.digit3, "3", "#"), (.digit4, "4", "$"),
        (.digit5, "5", "%"), (.digit6, "6", "^"), (.digit7, "7", "&"), (.digit8, "8", "*"),
        (.digit9, "9", "("), (.digit0, "0", ")"),
        (.hyphen, "-", "_"), (.equal, "=", "+"), (.openBracket, "[", "{"), (.closeBracket, "]", "}"),
        (.backslash, "\\", "|"), (.semicolon, ";", ":"), (.quote, "'", "\""), (.graveAccent, "`", "~"),
        (.comma, ",", "<"), (.period, ".", ">"), (.slash, "/", "?"),
        (.space, " ", " "),
    ]

    private struct Position: Sendable {
        let key: KeyCode
        let needsShift: Bool
        let plain: Character
        let shifted: Character
    }

    private static let positions: [Character: Position] = {
        var table: [Character: Position] = [:]
        for row in usLayout {
            table[row.plain] = Position(key: row.key, needsShift: false, plain: row.plain, shifted: row.shifted)
            if row.shifted != row.plain {
                table[row.shifted] = Position(key: row.key, needsShift: true, plain: row.plain, shifted: row.shifted)
            }
        }
        return table
    }()

    /// The modifiers currently down, as the key events so far left them.
    private(set) var held: KeyModifiers = []
    /// Keysyms whose press was given a Shift press of its own, so the
    /// release takes it away again.
    private var shiftAddedFor: Set<UInt32> = []

    /// The library events for one key event from MiniBeach, in send order.
    /// Empty when there is nothing to send: the release of a character that
    /// went out as text, or a keysym MiniBeach does not produce.
    mutating func map(keysym: UInt32, down: Bool) -> [InputEvent] {
        let phase: KeyEvent.Phase = down ? .down : .up

        if let key = Self.modifierKeys[keysym], let flag = key.modifier {
            // "Modifiers held while this event happened, not counting the
            // key itself" (`Input.swift:164`).
            if down {
                let event = KeyEvent(key: key, modifiers: held, phase: .down)
                held.insert(flag)
                return [.key(event)]
            }
            held.remove(flag)
            return [.key(KeyEvent(key: key, modifiers: held, phase: .up))]
        }

        if let key = Self.namedKeys[keysym] {
            return [.key(KeyEvent(key: key, modifiers: held, phase: phase))]
        }

        guard let character = Self.character(for: keysym) else { return [] }
        guard let position = Self.positions[character] else {
            // Not on a US keyboard. The library types text as a press and a
            // release together, so the release from MiniBeach sends nothing.
            return down ? [.text(String(character))] : []
        }

        let shiftWasAdded = !down && shiftAddedFor.remove(keysym) != nil
        let isShortcut = held.hasCommand || held.hasControl || held.hasOption
        guard isShortcut || shiftWasAdded else {
            // Plain typing. With Shift latched on the accessory row and
            // nothing else, the key types what it types with Shift: "a"
            // becomes "A" and "1" becomes "!". The character has to say so
            // itself, because the library writes the character's keysym
            // (`X11Keysym.swift:202-204`) and a Mac takes Shift from that
            // keysym: sent a lowercase letter, it drops the held Shift
            // (`X11Keysym.swift:8-10`).
            let typed = String(held.hasShift ? position.shifted : character)
            return [.key(KeyEvent(key: position.key, characters: typed, charactersIgnoringModifiers: typed,
                                  modifiers: held, phase: phase))]
        }

        // A shortcut. The Mac's server takes Shift from the character it is
        // sent (`X11Keysym.swift:8-10`), and the library picks that character
        // from the key and from whether Shift is held (`X11Keysym.swift:194-201`).
        // So a character that needs Shift is sent with Shift down, pressed
        // here if the user has not latched it.
        let addsShift = down ? position.needsShift && !held.hasShift : shiftWasAdded
        var modifiers = held
        if addsShift { modifiers.insert(.leftShift) }
        let stroke = InputEvent.key(Self.shortcutStroke(position, modifiers: modifiers, phase: phase))
        guard addsShift else { return [stroke] }
        let shift = InputEvent.key(KeyEvent(key: .leftShift, modifiers: held, phase: phase))
        if down {
            shiftAddedFor.insert(keysym)
            return [shift, stroke]
        }
        return [stroke, shift]
    }

    /// One half of a shortcut's key stroke. What Control or Option turn a
    /// key into depends on the Mac's keyboard layout, so with either held no
    /// produced character is claimed; the key and what it types with Shift
    /// alone are.
    private static func shortcutStroke(_ position: Position, modifiers: KeyModifiers, phase: KeyEvent.Phase) -> KeyEvent {
        let base = String(modifiers.hasShift ? position.shifted : position.plain)
        let produced = modifiers.hasControl || modifiers.hasOption ? nil : base
        return KeyEvent(key: position.key, characters: produced, charactersIgnoringModifiers: base,
                        modifiers: modifiers, phase: phase)
    }

    /// The character a keysym stands for, by the rule `Keysym.forCharacter`
    /// uses to make one: Latin-1 is its own code point, everything else is
    /// `0x01000000` plus the code point.
    static func character(for keysym: UInt32) -> Character? {
        let scalar: Unicode.Scalar? = switch keysym {
        case 0x20...0x7E, 0xA0...0xFF: Unicode.Scalar(keysym)
        case 0x0100_0100...0x0110_FFFF: Unicode.Scalar(keysym - 0x0100_0000)
        default: nil
        }
        return scalar.map(Character.init)
    }
}

/// Turns one MiniBeach input event into the library events to send for it.
struct MarionetteInputMapper: Sendable {
    private(set) var keys = MarionetteKeyMapper()

    mutating func map(_ event: RemoteInputEvent, target: MarionetteInputTarget) -> [InputEvent] {
        switch event {
        case .pointerMove(let x, let y, let buttons), .buttonChange(let x, let y, let buttons):
            // The library tells a move from a press or release itself, by
            // comparing the buttons with the ones it last sent
            // (`ARDSessionCore.swift:462-466`).
            return [.pointer(PointerEvent(display: target.display, position: target.position(x: x, y: y),
                                          buttons: Self.buttons(buttons),
                                          layoutGeneration: target.layoutGeneration))]

        case .scroll(let x, let y, let deltaX, let deltaY, let phase, _):
            // Units. MiniBeach measures a scroll in points of finger travel.
            // The library's precise scroll is in the display's pixels
            // (`Input.swift:240`) and it divides by the display's pixels per
            // point before sending the Mac a distance in points
            // (`ARDSessionCore.swift:492-496`). Multiplying by the same
            // figure here makes one point under the finger one point on the
            // Mac, whatever the display's density.
            //
            // Direction. No sign changes. MiniBeach: positive `deltaY` moves
            // the content down with the fingers. Library: "Positive moves
            // content down (reveals what is above)", positive `deltaX` moves
            // it right (`Input.swift:236-239`), passed to the wire unchanged
            // (`ARDSessionCore.swift:525-528`), where positive means the
            // Mac's "scrolls up and to the left" (`ClientMessages.swift:266`),
            // which is the content moving down and right.
            //
            // The library keeps the fraction of a point left over between
            // events itself, and holds a "began" that has not moved yet until
            // the first movement (`ARDSessionCore.swift:494-523`).
            let scale = target.scale.isFinite && target.scale > 0 ? target.scale : 1
            return [.scroll(ScrollEvent(display: target.display, position: target.position(x: x, y: y),
                                        deltaX: deltaX.isFinite ? deltaX * scale : 0,
                                        deltaY: deltaY.isFinite ? deltaY * scale : 0,
                                        isPrecise: true, phase: Self.scrollPhase(phase), momentumPhase: .none,
                                        modifiers: keys.held, layoutGeneration: target.layoutGeneration))]

        case .key(let keysym, let down):
            return keys.map(keysym: keysym, down: down)
        }
    }

    /// MiniBeach numbers buttons as RFB does (bit 1 middle, bit 2 secondary);
    /// the library numbers them differently (`Input.swift:195-197`) and
    /// renumbers again for the Mac (`Keysyms.swift:45-52`), so they are
    /// translated by name.
    static func buttons(_ buttons: PointerButtons) -> RemoteDesktopCore.PointerButtons {
        var result: RemoteDesktopCore.PointerButtons = []
        if buttons.contains(.primary) { result.insert(.primary) }
        if buttons.contains(.secondary) { result.insert(.secondary) }
        if buttons.contains(.middle) { result.insert(.middle) }
        return result
    }

    static func scrollPhase(_ phase: ScrollPhase) -> ScrollEvent.Phase {
        switch phase {
        case .began: .began
        case .changed: .changed
        case .ended: .ended
        }
    }
}
