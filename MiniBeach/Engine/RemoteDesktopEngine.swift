import CoreGraphics
import Foundation

/// The boundary between the app and the protocol library.
///
/// Everything above this file (session, renderer, input, UI) is written
/// against these types and knows nothing about the library. Everything the
/// library needs is translated in one adapter. A deterministic fake that
/// implements the same protocol is used only by unit tests.

/// How the desktop picture is compressed on the way to the phone.
enum StreamQuality: String, Sendable, Equatable, Codable {
    /// Every pixel exactly as on the Mac. The default.
    case lossless
    /// The Mac's lower-bandwidth adaptive encoding: still full colour, but
    /// detail is approximated while the picture is changing.
    case adaptive
}

struct EngineTarget: Sendable, Equatable {
    let host: String
    let port: Int
    var quality = StreamQuality.lossless
    /// False by default: if the Mac does not encrypt the session, the
    /// attempt ends with `.streamNotEncrypted` instead of continuing. The
    /// app does not set this anywhere, and `MarionetteEngine`, the engine
    /// the app uses, does not read it: it always requires encryption and
    /// closes a session that is not encrypted. An unencrypted stream is
    /// only ever allowed by an explicit decision of the owner, and would
    /// take a change to that engine as well.
    var allowsUnencryptedStream = false
}

struct MacCredentials: Sendable, Equatable {
    let username: String
    let password: String
}

/// Which secret the server's negotiated sign-in method asks for. The UI uses
/// this to label the fields correctly.
enum CredentialKind: Sendable, Equatable {
    /// The name and password of a macOS user account on the Mac.
    case macAccount
    /// The separate "VNC viewers may control screen with password" password
    /// from the Mac's Screen Sharing settings. It has no user name.
    case vncPassword
}

/// Progress of one connection attempt, as the engine sees it.
enum EnginePhase: Sendable, Equatable {
    case connecting
    case authenticating
    /// Signed in; the desktop size is known but no pixels have arrived yet.
    case waitingForFirstFrame
}

/// What protects the desktop stream and input on this connection, as
/// reported by the engine after negotiation. Signing in and encrypting the
/// stream are separate properties, so this is never inferred from the
/// address or from the fact that a password was used.
enum StreamProtection: Sendable, Equatable {
    /// Negotiation has not finished.
    case undetermined
    /// The protocol session itself is not encrypted. Anything protecting it
    /// (for example a VPN) is outside the app's knowledge.
    case notEncryptedByProtocol
    /// The protocol session is encrypted end to end between app and Mac.
    case encryptedByProtocol(detail: String)
}

/// Why a connection attempt ended. The cases are kept distinct because each
/// one sends the user somewhere different.
enum EngineEndReason: Sendable, Equatable {
    /// `stop()` was called. Never shown as an error.
    case stopped
    /// The Mac rejected the name or password.
    case authenticationFailed
    /// iOS blocked the connection because Local Network access is off.
    case localNetworkDenied
    /// Nothing answered: wrong address, Mac asleep or off, Screen Sharing
    /// off, or the VPN is not connected.
    case unreachable(detail: String)
    /// A working connection dropped.
    case connectionLost(detail: String)
    /// The sign-in did not prove the Mac's identity to the app (it was not
    /// the mutually authenticating method), so nothing was opened.
    case serverNotAuthenticated
    /// Signed in, but the Mac did not turn on session encryption and the
    /// target does not allow an unencrypted stream.
    case streamNotEncrypted
    /// The Mac answered but offered no sign-in method the app allows, or
    /// broke the protocol.
    case incompatible(detail: String)
}

/// The Mac's pointer image, drawn by the app at the pointer position. The
/// server sends the shape separately from the desktop picture, so the
/// pointer can follow the finger without waiting for a screen update, and
/// there is only ever one pointer on screen.
struct RemoteCursorImage: @unchecked Sendable {
    let image: CGImage
    /// The pixel within `image` that sits on the pointer position.
    let hotspot: CGPoint
}

/// Callbacks from one engine instance. They may arrive on any thread.
protocol EngineEventSink: AnyObject, Sendable {
    func engineDidChangePhase(_ phase: EnginePhase)
    func engineDidDetermineProtection(_ protection: StreamProtection)
    /// The engine needs a secret. Call `reply` exactly once; pass nil to
    /// abandon the attempt.
    func engineNeedsCredentials(_ kind: CredentialKind,
                                reply: @escaping @Sendable (MacCredentials?) -> Void)
    /// The pointer shape changed. Nil hides the pointer.
    func engineDidUpdateCursor(_ cursor: RemoteCursorImage?)
    /// The pointer was moved on the Mac itself (framebuffer pixels).
    func engineDidMovePointer(x: Int, y: Int)
    /// Terminal. No further callbacks follow.
    func engineDidEnd(_ reason: EngineEndReason)
}

/// One connection attempt. An engine instance is used for a single attempt
/// and then discarded; reconnecting creates a new instance, which is what
/// makes it possible to ignore late callbacks from an old one.
protocol RemoteDesktopEngine: AnyObject, Sendable {
    /// The keysym this engine's protocol path expects for each Mac modifier.
    var modifierKeysyms: [MacModifier: UInt32] { get }
    /// Begins connecting. Decoded pictures go straight into `frames` on the
    /// engine's own thread; they never pass through the main thread.
    ///
    /// `input` is this attempt's outbound queue. The engine owns the only
    /// consumer: one sender that drains the queue, writes the batch, and
    /// drains again. While a write is in progress new events collect in the
    /// queue, where pointer moves coalesce, so a slow network shortens the
    /// backlog instead of replaying it late.
    func start(target: EngineTarget, events: EngineEventSink, frames: FrameMailbox, input: InputQueue)
    /// Tells the sender that `input` has something to send. Cheap, and safe
    /// to call for every event.
    func inputAvailable()
    /// Asks the Mac for a complete, non-incremental update. Used after
    /// returning to the foreground to rebuild a valid desktop.
    func requestFullRefresh()
    /// Ends the attempt. Anything still in `input` (the releases of held
    /// buttons and keys) is written first, in order, then the connection is
    /// closed. Returns immediately. Safe to call more than once.
    func stop()
}
