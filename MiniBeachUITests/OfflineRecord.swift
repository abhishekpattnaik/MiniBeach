import Foundation

/// What the app wrote while in offline test mode. The fields are those of
/// `OfflineUITestSnapshot` in the app target; a UI test bundle cannot import
/// app code, so the shape is repeated here.
struct OfflineRecord: Decodable {
    struct Mark: Decodable, Equatable {
        let seq: Int
        let name: String
    }

    /// One of MiniBeach's own events, as `RemoteSession` queued it for the
    /// engine and before the queue merged anything.
    struct AppEvent: Decodable, Equatable, CustomStringConvertible {
        let seq: Int
        let kind: String
        let x: Int?
        let y: Int?
        /// MiniBeach's numbering: 1 primary, 2 middle, 4 secondary.
        let buttons: UInt8?
        let deltaX: Double?
        let deltaY: Double?
        let phase: String?
        let keysym: UInt32?
        let down: Bool?

        var description: String {
            switch kind {
            case "key": "key(0x\(String(keysym ?? 0, radix: 16)) \(down == true ? "down" : "up"))"
            case "scroll": "scroll(\(x ?? -1),\(y ?? -1) d=\(deltaX ?? 0),\(deltaY ?? 0) \(phase ?? ""))"
            default: "\(kind)(\(x ?? -1),\(y ?? -1) buttons=\(buttons ?? 255))"
            }
        }
    }

    /// One event the adapter handed to the library's session.
    struct LibraryEvent: Decodable, Equatable, CustomStringConvertible {
        let seq: Int
        let kind: String
        /// USB HID keyboard usage, the library's `KeyCode`.
        let key: UInt16?
        let characters: String?
        let charactersIgnoringModifiers: String?
        /// The library's `KeyModifiers`.
        let modifiers: UInt16?
        let phase: String?
        let isRepeat: Bool?
        let text: String?
        let display: UInt32?
        let x: Double?
        let y: Double?
        /// The library's numbering: 1 primary, 2 secondary, 4 middle.
        let buttons: UInt8?
        let layoutGeneration: UInt64?
        let deltaX: Double?
        let deltaY: Double?
        let isPrecise: Bool?

        var description: String {
            switch kind {
            case "key":
                "key(0x\(String(key ?? 0, radix: 16)) \(phase ?? "") chars=\(characters.map { "\"\($0)\"" } ?? "nil") mods=\(modifiers ?? 0))"
            case "text": "text(\"\(text ?? "")\")"
            case "pointer": "pointer(\(x ?? -1),\(y ?? -1) buttons=\(buttons ?? 255))"
            default: kind
            }
        }
    }

    struct Request: Decodable, Equatable {
        let requiresServerAuthentication: Bool
        let requiresEncryption: Bool
        let transportIsTunnelled: Bool
        let transportSupportsDatagrams: Bool
        let standardModeRequired: Bool
        let wantsClipboard: Bool
        let wantsAudio: Bool
    }

    let schema: Int
    let nextSequence: Int
    let connectCalls: Int
    let credentialAnswers: Int
    let sessionsOpened: Int
    let dropsPerformed: Int
    let lastRequest: Request?
    let commands: [String]
    let marks: [Mark]
    let sessionStates: [Mark]
    let inputMode: String
    let desktopWidth: Int
    let desktopHeight: Int
    let appEvents: [AppEvent]
    let libraryEvents: [LibraryEvent]

    var currentState: String { sessionStates.last?.name ?? "" }
    var stateNames: [String] { sessionStates.map(\.name) }

    func marks(named name: String) -> [Mark] { marks.filter { $0.name == name } }
}

// MARK: - What the two layers are expected to hold

/// MiniBeach's own event, without its place in the record.
enum AppExpectation: Equatable, CustomStringConvertible {
    case pointerMove(x: Int, y: Int, buttons: UInt8)
    case buttonChange(x: Int, y: Int, buttons: UInt8)
    case key(keysym: UInt32, down: Bool)
    case other(String)

    init(_ event: OfflineRecord.AppEvent) {
        switch event.kind {
        case "pointerMove": self = .pointerMove(x: event.x ?? -1, y: event.y ?? -1, buttons: event.buttons ?? 255)
        case "buttonChange": self = .buttonChange(x: event.x ?? -1, y: event.y ?? -1, buttons: event.buttons ?? 255)
        case "key": self = .key(keysym: event.keysym ?? 0, down: event.down ?? false)
        default: self = .other(event.kind)
        }
    }

    var description: String {
        switch self {
        case .pointerMove(let x, let y, let buttons): "pointerMove(\(x),\(y) buttons=\(buttons))"
        case .buttonChange(let x, let y, let buttons): "buttonChange(\(x),\(y) buttons=\(buttons))"
        case .key(let keysym, let down): "key(0x\(String(keysym, radix: 16)) \(down ? "down" : "up"))"
        case .other(let kind): kind
        }
    }
}

/// The library's event, without its place in the record.
enum LibraryExpectation: Equatable, CustomStringConvertible {
    case pointer(x: Double, y: Double, buttons: UInt8)
    case key(key: UInt16, characters: String?, charactersIgnoringModifiers: String?, modifiers: UInt16, down: Bool)
    case text(String)
    case other(String)

    init(_ event: OfflineRecord.LibraryEvent) {
        switch event.kind {
        case "pointer": self = .pointer(x: event.x ?? -1, y: event.y ?? -1, buttons: event.buttons ?? 255)
        case "key":
            self = .key(key: event.key ?? 0, characters: event.characters,
                        charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                        modifiers: event.modifiers ?? 0xFFFF, down: event.phase == "down")
        case "text": self = .text(event.text ?? "")
        default: self = .other(event.kind)
        }
    }

    var description: String {
        switch self {
        case .pointer(let x, let y, let buttons): "pointer(\(x),\(y) buttons=\(buttons))"
        case .key(let key, let characters, let ignoring, let modifiers, let down):
            "key(0x\(String(key, radix: 16)) chars=\(characters ?? "nil")/\(ignoring ?? "nil") mods=\(modifiers) \(down ? "down" : "up"))"
        case .text(let text): "text(\"\(text)\")"
        case .other(let kind): kind
        }
    }
}

/// The values the tests expect, written out here from the documented rules
/// and not taken from the app.
///
/// - X11 keysyms: RFC 6143 section 7.5.4 and the X11 keysym definitions it
///   refers to. Printable ASCII is its own code point
///   (`MiniBeach/Input/Keysym.swift`).
/// - Physical keys: USB HID keyboard-page usages, which the library's
///   `KeyCode` uses (`RemoteDesktopCore/Input.swift:4-98`).
/// - Modifier flags: the library's `KeyModifiers` (`Input.swift:125-134`).
/// - Modifier keysyms: Super for Command and Meta for Option, which is what
///   `MarionetteKeyMapper.modifierKeysyms` documents.
enum Expected {
    enum Keysym {
        static let backspace: UInt32 = 0xFF08
        static let tab: UInt32 = 0xFF09
        static let `return`: UInt32 = 0xFF0D
        static let escape: UInt32 = 0xFF1B
        static let left: UInt32 = 0xFF51
        static let shiftLeft: UInt32 = 0xFFE1
        static let controlLeft: UInt32 = 0xFFE3
        static let metaLeft: UInt32 = 0xFFE7      // Option
        static let superLeft: UInt32 = 0xFFEB     // Command
    }

    enum Usage {
        static let returnOrEnter: UInt16 = 0x28
        static let escape: UInt16 = 0x29
        static let deleteBackward: UInt16 = 0x2A
        static let tab: UInt16 = 0x2B
        static let space: UInt16 = 0x2C
        static let comma: UInt16 = 0x36
        static let period: UInt16 = 0x37
        static let slash: UInt16 = 0x38
        static let leftArrow: UInt16 = 0x50
        static let leftControl: UInt16 = 0xE0
        static let leftShift: UInt16 = 0xE1
        static let leftOption: UInt16 = 0xE2
        static let leftCommand: UInt16 = 0xE3
    }

    enum Modifier {
        static let leftShift: UInt16 = 1 << 0
        static let leftControl: UInt16 = 1 << 2
        static let leftOption: UInt16 = 1 << 4
        static let leftCommand: UInt16 = 1 << 6
    }

    /// Buttons at MiniBeach's layer (RFB bit positions).
    enum AppButton {
        static let none: UInt8 = 0
        static let primary: UInt8 = 1
        static let secondary: UInt8 = 4
    }

    /// Buttons at the library's layer (`Input.swift:195-197`).
    enum LibraryButton {
        static let none: UInt8 = 0
        static let primary: UInt8 = 1
        static let secondary: UInt8 = 2
    }

    /// The key of a US keyboard that types `character`, for the characters
    /// the tests type. Nil for anything else, which fails the test that
    /// asked.
    static func usage(for character: Character) -> UInt16? {
        guard let ascii = character.asciiValue else { return nil }
        switch ascii {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return 0x04 + UInt16(ascii - UInt8(ascii: "a"))
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): return 0x04 + UInt16(ascii - UInt8(ascii: "A"))
        case UInt8(ascii: "1")...UInt8(ascii: "9"): return 0x1E + UInt16(ascii - UInt8(ascii: "1"))
        case UInt8(ascii: "0"): return 0x27
        case UInt8(ascii: " "): return Usage.space
        case UInt8(ascii: ","): return Usage.comma
        case UInt8(ascii: "."): return Usage.period
        case UInt8(ascii: "?"), UInt8(ascii: "/"): return Usage.slash
        default: return nil
        }
    }

    /// What typing `text` plainly, with no modifier held, puts at
    /// MiniBeach's layer: a press and a release of each character's keysym
    /// (`InputController.type`, `Keysym.forCharacter`).
    static func appEvents(typing text: String) -> [AppExpectation] {
        text.unicodeScalars.flatMap { scalar -> [AppExpectation] in
            [.key(keysym: scalar.value, down: true), .key(keysym: scalar.value, down: false)]
        }
    }

    /// What the same typing hands to the library: each character as the US
    /// key that types it, carrying the character, down and then up, with no
    /// modifiers and no Shift press of its own (`MarionetteKeyMapper`: "A
    /// character a US keyboard can type is sent as the key that types it,
    /// with the character").
    static func libraryEvents(typing text: String) -> [LibraryExpectation]? {
        var events: [LibraryExpectation] = []
        for character in text {
            guard let usage = usage(for: character) else { return nil }
            let typed = String(character)
            events.append(.key(key: usage, characters: typed, charactersIgnoringModifiers: typed, modifiers: 0, down: true))
            events.append(.key(key: usage, characters: typed, charactersIgnoringModifiers: typed, modifiers: 0, down: false))
        }
        return events
    }

    /// A named key (Return, Tab, an arrow): the physical key, no character.
    static func libraryEvents(namedKey usage: UInt16, modifiers: UInt16 = 0) -> [LibraryExpectation] {
        [.key(key: usage, characters: nil, charactersIgnoringModifiers: nil, modifiers: modifiers, down: true),
         .key(key: usage, characters: nil, charactersIgnoringModifiers: nil, modifiers: modifiers, down: false)]
    }

    static func appEvents(pressing keysym: UInt32) -> [AppExpectation] {
        [.key(keysym: keysym, down: true), .key(keysym: keysym, down: false)]
    }
}

extension Array where Element == OfflineRecord.LibraryEvent {
    /// Keys and buttons the library was told are down and not yet up, after
    /// every event in order. Also reports a release with no press.
    func heldAtEnd() -> (keys: [UInt16], buttons: UInt8, unmatchedReleases: [UInt16], repeatedPresses: [UInt16]) {
        var keys: [UInt16] = []
        var buttons: UInt8 = 0
        var unmatched: [UInt16] = []
        var repeated: [UInt16] = []
        for event in self {
            switch event.kind {
            case "key":
                guard let key = event.key else { continue }
                if event.phase == "down" {
                    if keys.contains(key) { repeated.append(key) } else { keys.append(key) }
                } else if let index = keys.firstIndex(of: key) {
                    keys.remove(at: index)
                } else {
                    unmatched.append(key)
                }
            case "pointer":
                buttons = event.buttons ?? buttons
            default:
                break
            }
        }
        return (keys, buttons, unmatched, repeated)
    }
}

extension Array where Element == OfflineRecord.AppEvent {
    /// Keysyms and buttons MiniBeach queued as down and not yet up.
    func heldAtEnd() -> (keys: [UInt32], buttons: UInt8, unmatchedReleases: [UInt32]) {
        var keys: [UInt32] = []
        var buttons: UInt8 = 0
        var unmatched: [UInt32] = []
        for event in self {
            switch event.kind {
            case "key":
                guard let keysym = event.keysym else { continue }
                if event.down == true {
                    keys.append(keysym)
                } else if let index = keys.firstIndex(of: keysym) {
                    keys.remove(at: index)
                } else {
                    unmatched.append(keysym)
                }
            case "pointerMove", "buttonChange", "scroll":
                buttons = event.buttons ?? buttons
            default:
                break
            }
        }
        return (keys, buttons, unmatched)
    }
}
