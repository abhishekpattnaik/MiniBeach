#if DEBUG
import Foundation
import Observation
import os
import SwiftUI

// Offline UI test mode. Debug builds only: this whole file is compiled out
// of a Release build, and in a Debug build none of it runs unless the app
// was launched with `OfflineUITest.launchArgument`.
//
// What it is for: the UI tests in `MiniBeachUITests` drive the real screens,
// gesture recognisers, keyboard view, `InputController`, `RemoteSession` and
// `MarionetteEngine`, and need to see the input events that come out without
// a Mac on the other end. In this mode the engine is given a stand-in for
// the library's back end (`OfflineStandIn`, in `Engine/`) and nothing else
// is replaced.
//
// What it is not: a connection. No socket is opened, nothing is signed in
// to, and the picture on screen is a drawn test pattern. Every screen shows
// `OfflineUITestBanner` saying so.
//
// It keeps away from the owner's data: the saved Mac is a made-up one held
// in memory (`MacStore.init(offlineTestMac:password:)`), so the real saved
// Mac in UserDefaults and the Keychain are neither read nor written.

enum OfflineUITest {
    /// The app is in offline test mode only when launched with this.
    static let launchArgument = "-MiniBeachOfflineUITest"
    /// Environment variable naming a directory of the test's own. When it
    /// is set, the recorder writes `recordFileName` there and the test can
    /// leave a `commandFileName` file there. Without it nothing is written
    /// and no input event is kept.
    static let directoryKey = "MINIBEACH_OFFLINE_UITEST_DIR"
    static let recordFileName = "record.json"
    static let commandFileName = "command"

    static let labelText = "OFFLINE TEST. This is not a Mac."
    static let labelIdentifier = "offline-test.label"
    /// What the desktop's More menu says about protection in this mode, in
    /// place of what the engine reports. The stand-in session has to say
    /// "encrypted" and "verified" for the engine to open anything
    /// (`OfflineStandInSession.info`); neither is true, and the menu must
    /// not repeat it.
    static let protectionSummary = "Offline test: nothing is connected, encrypted or verified"

    /// A Mac that does not exist. `.invalid` never resolves (RFC 2606), and
    /// the stand-in back end never opens the transport in any case.
    static let mac = SavedMac(name: "Offline Test Mac", host: "offline.invalid", port: 59999,
                              username: "offline-test-user", remembersPassword: true)
    /// Made up, and never sent anywhere.
    static let password = "offline-test-not-a-real-password"

    static let isRequested = ProcessInfo.processInfo.arguments.contains(launchArgument)

    /// The mode's objects, or nil in a normal launch.
    @MainActor static let mode: OfflineUITestMode? = isRequested ? OfflineUITestMode() : nil
}

/// What the offline test mode recorded, as written to the test's file.
///
/// This is the one place in the app where input events are kept, typed keys
/// included. It exists only in offline test mode, only when the test named
/// a directory, and holds only what the test itself typed into the
/// stand-in. The normal app's diagnostics hold timings and counts only.
struct OfflineUITestSnapshot: Codable, Sendable {
    /// A named moment, placed among the events by its sequence number.
    struct Mark: Codable, Sendable {
        var seq = 0
        var name: String
    }

    /// One `RemoteInputEvent` as `RemoteSession` queued it for the engine,
    /// before the queue merges anything.
    struct AppEvent: Codable, Sendable {
        var seq = 0
        /// "pointerMove", "buttonChange", "scroll" or "key".
        var kind: String
        var x: Int?
        var y: Int?
        /// `PointerButtons.rawValue`: 1 primary, 2 middle, 4 secondary.
        var buttons: UInt8?
        var deltaX: Double?
        var deltaY: Double?
        var phase: String?
        var keysym: UInt32?
        var down: Bool?
    }

    /// One event the adapter handed to the library's session, as the
    /// stand-in received it. Filled in by `OfflineStandIn`.
    struct LibraryEvent: Codable, Sendable {
        var seq = 0
        /// "key", "text", "pointer", "scroll", "gesture", "touch" or
        /// "releaseAll".
        var kind: String
        /// The library's `KeyCode.rawValue` (USB HID usage).
        var key: UInt16?
        var characters: String?
        var charactersIgnoringModifiers: String?
        /// The library's `KeyModifiers.rawValue`.
        var modifiers: UInt16?
        var phase: String?
        var isRepeat: Bool?
        var text: String?
        var display: UInt32?
        var x: Double?
        var y: Double?
        /// The library's `PointerButtons.rawValue`: 1 primary, 2 secondary,
        /// 4 middle.
        var buttons: UInt8?
        var layoutGeneration: UInt64?
        var deltaX: Double?
        var deltaY: Double?
        var isPrecise: Bool?
    }

    /// What the engine asked the back end for on the latest `connect`.
    struct Request: Codable, Sendable {
        var requiresServerAuthentication: Bool
        var requiresEncryption: Bool
        var transportIsTunnelled: Bool
        var transportSupportsDatagrams: Bool
        var standardModeRequired: Bool
        var wantsClipboard: Bool
        var wantsAudio: Bool
    }

    var schema = 1
    var nextSequence = 1
    /// Calls of the stand-in back end's `connect`: one per sign-in attempt.
    var connectCalls = 0
    /// How many of those calls were handed credentials. A count only.
    var credentialAnswers = 0
    /// Sessions the stand-in handed to the engine.
    var sessionsOpened = 0
    /// Times the test made the stand-in session drop.
    var dropsPerformed = 0
    var lastRequest: Request?
    /// The test's commands, in the order they were carried out.
    var commands: [String] = []
    /// "stand-in.connect", "stand-in.session-opened", "stand-in.drop",
    /// "library.suspend", "library.resume", "library.disconnect", and
    /// "command.<word>.done" when a command of the test's has returned.
    var marks: [Mark] = []
    /// Each state `RemoteSession` was seen in, in order, without repeats.
    var sessionStates: [Mark] = []
    /// "trackpad" or "viewOnly".
    var inputMode = ""
    var desktopWidth = 0
    var desktopHeight = 0
    var appEvents: [AppEvent] = []
    var libraryEvents: [LibraryEvent] = []
}

/// Collects what happens in offline test mode and writes it to the test's
/// file after every change. Thread-safe: the app's events arrive on the
/// main thread and the library's on the engine's sender task, and one lock
/// gives both a single order.
final class OfflineUITestRecorder: Sendable {
    private struct State {
        var snapshot = OfflineUITestSnapshot()
        var writeScheduled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let fileURL: URL?
    private let writer = DispatchQueue(label: "MiniBeach.offline-test.recorder", qos: .userInitiated)

    /// - Parameter directory: the test's directory, or nil to write nothing
    ///   and keep no input events.
    init(directory: URL?) {
        fileURL = directory?.appendingPathComponent(OfflineUITest.recordFileName)
    }

    /// Input events are kept only when there is a file of the test's to
    /// put them in.
    private var keepsEvents: Bool { fileURL != nil }

    var snapshot: OfflineUITestSnapshot { state.withLock { $0.snapshot } }

    func update(_ body: @Sendable (inout OfflineUITestSnapshot) -> Void) {
        change { body(&$0) }
    }

    func mark(_ name: String) {
        change { snapshot in
            snapshot.marks.append(.init(seq: snapshot.nextSequence, name: name))
            snapshot.nextSequence += 1
        }
    }

    func noteState(_ name: String) {
        change { snapshot in
            guard snapshot.sessionStates.last?.name != name else { return }
            snapshot.sessionStates.append(.init(seq: snapshot.nextSequence, name: name))
            snapshot.nextSequence += 1
        }
    }

    func record(app event: RemoteInputEvent) {
        guard keepsEvents else { return }
        var entry: OfflineUITestSnapshot.AppEvent
        switch event {
        case .pointerMove(let x, let y, let buttons):
            entry = .init(kind: "pointerMove", x: x, y: y, buttons: buttons.rawValue)
        case .buttonChange(let x, let y, let buttons):
            entry = .init(kind: "buttonChange", x: x, y: y, buttons: buttons.rawValue)
        case .scroll(let x, let y, let deltaX, let deltaY, let phase, let buttons):
            entry = .init(kind: "scroll", x: x, y: y, buttons: buttons.rawValue, deltaX: deltaX, deltaY: deltaY,
                          phase: "\(phase)")
        case .key(let keysym, let down):
            entry = .init(kind: "key", keysym: keysym, down: down)
        }
        change { snapshot in
            entry.seq = snapshot.nextSequence
            snapshot.nextSequence += 1
            snapshot.appEvents.append(entry)
        }
    }

    func record(library event: OfflineUITestSnapshot.LibraryEvent) {
        guard keepsEvents else { return }
        change { snapshot in
            var entry = event
            entry.seq = snapshot.nextSequence
            snapshot.nextSequence += 1
            snapshot.libraryEvents.append(entry)
        }
    }

    private func change(_ body: (inout OfflineUITestSnapshot) -> Void) {
        // Unchecked only because `body` is not sendable; it runs here, once,
        // under the lock.
        let schedule = state.withLockUnchecked { state -> Bool in
            body(&state.snapshot)
            guard !state.writeScheduled else { return false }
            state.writeScheduled = true
            return true
        }
        guard schedule, fileURL != nil else { return }
        writer.async { [self] in write() }
    }

    /// Writes the newest state. Several changes made while a write was
    /// waiting are covered by that one write.
    private func write() {
        guard let fileURL else { return }
        let snapshot = state.withLock { state -> OfflineUITestSnapshot in
            state.writeScheduled = false
            return state.snapshot
        }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        // Atomic, so the test never reads half a file.
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// The objects the app runs with in offline test mode.
@MainActor
final class OfflineUITestMode {
    let recorder: OfflineUITestRecorder
    /// The made-up Mac, in memory only.
    let store: MacStore
    /// Built by the same code as `MiniBeachApp.makeSession()` builds the
    /// app's (`MiniBeachApp.makeOfflineTestSession`): whatever retry delays
    /// the app has, which is none, so a sign-in happens only on a tap, and
    /// `MarionetteEngine`. The one difference is the back end the engine is
    /// given.
    let session: RemoteSession

    private let standIn: OfflineStandIn
    private let directory: URL?
    private var commandTimer: Timer?

    init() {
        let path = ProcessInfo.processInfo.environment[OfflineUITest.directoryKey] ?? ""
        directory = path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
        recorder = OfflineUITestRecorder(directory: directory)
        store = MacStore(offlineTestMac: OfflineUITest.mac, password: OfflineUITest.password)

        let standIn = OfflineStandIn(recorder: recorder)
        self.standIn = standIn
        session = MiniBeachApp.makeOfflineTestSession(makeEngine: { standIn.makeEngine() })

        session.debugInputTap = { [recorder] event in recorder.record(app: event) }
        observeState()
        observeMode()
        if directory != nil { startCommands() }
    }

    // MARK: What the test can read

    private func observeState() {
        let state = withObservationTracking { session.state } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.observeState() } }
        }
        recorder.noteState(Self.name(of: state))
    }

    private func observeMode() {
        let mode = withObservationTracking { session.input.mode } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.observeMode() } }
        }
        let name = mode == .trackpad ? "trackpad" : "viewOnly"
        recorder.update { $0.inputMode = name }
    }

    /// The state as a word. Details that are sentences are left out.
    private static func name(of state: SessionState) -> String {
        switch state {
        case .idle: "idle"
        case .connecting: "connecting"
        case .authenticating: "authenticating"
        case .needsCredentials: "needsCredentials"
        case .waitingForFirstFrame: "waitingForFirstFrame"
        case .live: "live"
        case .reconnecting: "reconnecting"
        case .disconnected(let reason):
            switch reason {
            case .userRequested: "disconnected.userRequested"
            case .unreachable: "disconnected.unreachable"
            case .localNetworkDenied: "disconnected.localNetworkDenied"
            case .connectionLost: "disconnected.connectionLost"
            case .serverNotAuthenticated: "disconnected.serverNotAuthenticated"
            case .streamNotEncrypted: "disconnected.streamNotEncrypted"
            case .incompatible: "disconnected.incompatible"
            }
        }
    }

    // MARK: What the test can ask for

    /// The test cannot touch the screen twice at once, and a dropped
    /// connection is not something a touch can cause. So a few things are
    /// done on request: the test leaves a file holding one word in its
    /// directory, and it is carried out here and removed.
    ///
    /// - `drop`: the stand-in session ends as a lost connection.
    /// - `disconnect`: `RemoteSession.disconnect()`, the call the toolbar's
    ///   Disconnect item makes. Used while a finger is still dragging.
    /// - `viewOnly`: `InputController.setMode(.viewOnly)`, the call the
    ///   toolbar's mode button makes. Used while a finger is still dragging.
    private func startCommands() {
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.runPendingCommand() }
        }
        // Common modes, so it also fires while a touch is being tracked.
        RunLoop.main.add(timer, forMode: .common)
        commandTimer = timer
    }

    private func runPendingCommand() {
        guard let file = directory?.appendingPathComponent(OfflineUITest.commandFileName),
              let data = try? Data(contentsOf: file) else { return }
        try? FileManager.default.removeItem(at: file)
        let command = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch command {
        case "drop":
            standIn.dropConnection()
        case "disconnect":
            session.disconnect()
        case "viewOnly":
            session.input.setMode(.viewOnly)
        default:
            recorder.update { $0.commands.append("unknown") }
            return
        }
        // Placed among the events by its sequence number: whatever the call
        // above queued itself, before it returned, comes before this mark.
        recorder.mark("command.\(command).done")
        recorder.update { $0.commands.append(command) }
    }
}

/// The permanent label of offline test mode. Shown on every screen, never
/// takes a touch, and draws nothing in a normal launch.
struct OfflineUITestBanner: ViewModifier {
    /// Distance below the top safe area, to stay clear of what a screen
    /// already shows there.
    var topPadding: CGFloat = 0

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if OfflineUITest.isRequested {
                Text(OfflineUITest.labelText)
                    .font(.caption.weight(.heavy))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.yellow, in: Capsule())
                    .overlay(Capsule().strokeBorder(.black.opacity(0.6)))
                    .padding(.top, topPadding)
                    .accessibilityIdentifier(OfflineUITest.labelIdentifier)
                    .allowsHitTesting(false)
            }
        }
    }
}
#endif
