import Foundation

/// X11 keysym values, the key codes the RFB protocol uses for KeyEvent.
/// Values are from the X11 keysym definitions referenced by RFC 6143.
enum Keysym {
    static let backspace: UInt32 = 0xFF08
    static let tab: UInt32 = 0xFF09
    static let `return`: UInt32 = 0xFF0D
    static let escape: UInt32 = 0xFF1B
    static let home: UInt32 = 0xFF50
    static let left: UInt32 = 0xFF51
    static let up: UInt32 = 0xFF52
    static let right: UInt32 = 0xFF53
    static let down: UInt32 = 0xFF54
    static let pageUp: UInt32 = 0xFF55
    static let pageDown: UInt32 = 0xFF56
    static let end: UInt32 = 0xFF57
    static let forwardDelete: UInt32 = 0xFFFF

    static let shiftLeft: UInt32 = 0xFFE1
    static let controlLeft: UInt32 = 0xFFE3
    static let metaLeft: UInt32 = 0xFFE7
    static let altLeft: UInt32 = 0xFFE9
    static let superLeft: UInt32 = 0xFFEB

    /// The keysym for one typed character.
    ///
    /// - Printable Latin-1 (U+0020 to U+007E and U+00A0 to U+00FF) has keysym
    ///   equal to the code point.
    /// - Every other Unicode scalar uses the X11 convention
    ///   `0x01000000 + code point`. Whether the Mac types such a character
    ///   depends on the server; see the README limitations.
    /// - Return and Tab arrive from the iOS keyboard as "\n" and "\t".
    static func forCharacter(_ scalar: Unicode.Scalar) -> UInt32? {
        switch scalar.value {
        case 0x0A, 0x0D: return `return`
        case 0x09: return tab
        case 0x20...0x7E, 0xA0...0xFF: return scalar.value
        case 0x100...0x10FFFF: return 0x0100_0000 + scalar.value
        default: return nil    // other control characters are not typeable
        }
    }
}
