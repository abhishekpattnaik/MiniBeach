import os
import XCTest

/// What is held on the Mac is let go when input stops reaching it:
/// "Nothing may stay held on the Mac once touches stop reaching it"
/// (`InputController.setMode`), and on disconnect the session "queues the
/// release of anything held on the Mac, and stops the engine, which writes
/// those releases before it closes" (`RemoteSession.endCurrentAttempt`).
///
/// A held modifier is interrupted with the real toolbar controls. A drag in
/// progress cannot be: XCUITest holds one touch at a time, so while the
/// finger is down the interruption is asked of the app by the test's
/// command file, which makes the same call as the control would
/// (`OfflineUITestMode.startCommands`). The tests say which is which.
final class InterruptionUITests: OfflineUITestCase {
    // MARK: A held modifier, interrupted with the real controls

    func testHeldModifierIsReleasedWhenTheModeButtonSwitchesToViewOnly() throws {
        try goLiveInTrackpadMode()
        try showKeyboard()
        let start = try readRecord()

        accessoryKey("command").tap()
        let held = try waitForRecord("Command down at the library") { $0.libraryEvents(since: start).count >= 1 }
        XCTAssertEqual(held.libraryEvents.heldAtEnd().keys, [Expected.Usage.leftCommand])
        XCTAssertEqual(accessoryKey("command").value as? String, "Held")

        // The toolbar's own mode button, which sits above the keyboard.
        try switchToViewOnlyMode()

        let released = try waitForRecord("Command released at the library") { $0.libraryEvents(since: start).count >= 2 }
        XCTAssertEqual(released.appEvents(since: start).map(AppExpectation.init), [
            .key(keysym: Expected.Keysym.superLeft, down: true),
            .key(keysym: Expected.Keysym.superLeft, down: false),
        ])
        XCTAssertEqual(released.libraryEvents(since: start).map(LibraryExpectation.init), [
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: true),
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: false),
        ])
        try assertNothingHeld(in: released)

        // The session is still open, the keyboard has gone, and nothing
        // more is sent.
        assertKeyboardIsHidden()
        XCTAssertTrue(viewOnlyBadge.waitForExistence(timeout: 5))
        let settled = try recordAfterQuiet(1)
        XCTAssertEqual(settled.currentState, "live")
        XCTAssertTrue(settled.marks(named: "library.disconnect").isEmpty, "the session was not closed")
        XCTAssertEqual(settled.libraryEvents.count, released.libraryEvents.count)
        XCTAssertEqual(settled.appEvents.count, released.appEvents.count)
    }

    func testHeldModifiersAreReleasedBeforeTheSessionClosesOnDisconnect() throws {
        try goLiveInTrackpadMode()
        try showKeyboard()
        let start = try readRecord()

        // Two, to see the order they come up in: newest first
        // (`InputState.releaseAll`).
        accessoryKey("option").tap()
        accessoryKey("shift").tap()
        let held = try waitForRecord("Option and Shift down at the library") { $0.libraryEvents(since: start).count >= 2 }
        XCTAssertEqual(held.libraryEvents.heldAtEnd().keys, [Expected.Usage.leftOption, Expected.Usage.leftShift])

        // The toolbar's own menu: More, then Disconnect, which is found by
        // its title (a menu item in a section carries no identifier).
        app.buttons["desktop.toolbar.more"].tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5))
        // While the menu is open: it says what this is, and makes no claim
        // about encryption or about the Mac having been verified.
        assertTheMenuClaimsNoProtection()
        disconnect.tap()

        let closed = try waitForRecord("the stand-in session to be closed") { !$0.marks(named: "library.disconnect").isEmpty }
        XCTAssertEqual(closed.appEvents(since: start).map(AppExpectation.init), [
            .key(keysym: Expected.Keysym.metaLeft, down: true),
            .key(keysym: Expected.Keysym.shiftLeft, down: true),
            .key(keysym: Expected.Keysym.shiftLeft, down: false),
            .key(keysym: Expected.Keysym.metaLeft, down: false),
        ])
        XCTAssertEqual(closed.libraryEvents(since: start).map(LibraryExpectation.init), [
            .key(key: Expected.Usage.leftOption, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: true),
            .key(key: Expected.Usage.leftShift, characters: nil, charactersIgnoringModifiers: nil,
                 modifiers: Expected.Modifier.leftOption, down: true),
            .key(key: Expected.Usage.leftShift, characters: nil, charactersIgnoringModifiers: nil,
                 modifiers: Expected.Modifier.leftOption, down: false),
            .key(key: Expected.Usage.leftOption, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: false),
        ])
        try assertNothingHeld(in: closed)
        try assertReleasesCameBeforeTheSessionClosed(closed)

        // Back on Home, disconnected at the user's request, one sign-in.
        XCTAssertTrue(app.buttons["home.connect"].waitForExistence(timeout: 10))
        let settled = try waitForRecord("the disconnected state") { $0.currentState == "disconnected.userRequested" }
        XCTAssertEqual(settled.connectCalls, 1)
        try assertNothingFollows(settled)
    }

    /// Leaving the app with Command latched, by the Home button. The
    /// session is closed on the way out (`RemoteSession.enterBackground`),
    /// and what is held is let go first. Which of the app's two release
    /// paths does it is not told apart here: the scene goes inactive before
    /// it goes to the background, and the inactive step releases what is
    /// held too (`DesktopScreen.handleScenePhase`). The unit tests pin
    /// `enterBackground` on its own.
    func testHeldModifierIsReleasedBeforeTheSessionClosesOnLeavingTheForeground() throws {
        try goLiveInTrackpadMode()
        try showKeyboard()
        let start = try readRecord()

        accessoryKey("command").tap()
        let held = try waitForRecord("Command down at the library") { $0.libraryEvents(since: start).count >= 1 }
        XCTAssertEqual(held.libraryEvents.heldAtEnd().keys, [Expected.Usage.leftCommand])
        XCTAssertEqual(held.appEvents.heldAtEnd().keys, [Expected.Keysym.superLeft])

        XCUIDevice.shared.press(.home)

        let closed = try waitForRecord("the stand-in session to be closed") { !$0.marks(named: "library.disconnect").isEmpty }
        XCTAssertEqual(closed.appEvents(since: start).map(AppExpectation.init), [
            .key(keysym: Expected.Keysym.superLeft, down: true),
            .key(keysym: Expected.Keysym.superLeft, down: false),
        ])
        XCTAssertEqual(closed.libraryEvents(since: start).map(LibraryExpectation.init), [
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: true),
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: false),
        ])
        try assertNothingHeld(in: closed)
        try assertReleasesCameBeforeTheSessionClosed(closed)

        // The session ended and says so; nothing signed in again, and
        // nothing more was sent, before or after coming back.
        let ended = try waitForRecord("the session to end on leaving the foreground") {
            $0.currentState == "disconnected.connectionLost"
        }
        XCTAssertEqual(ended.connectCalls, 1)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        // Before anything else is looked at: still the offline test mode.
        assertOfflineLabelIsShown(on: .desktop)
        let settled = try recordAfterQuiet(2)
        XCTAssertEqual(settled.connectCalls, 1)
        XCTAssertEqual(settled.currentState, "disconnected.connectionLost")
        XCTAssertFalse(settled.stateNames.contains("reconnecting"))
        XCTAssertEqual(settled.appEvents.count, closed.appEvents.count)
        XCTAssertEqual(settled.libraryEvents.count, closed.libraryEvents.count)
    }

    // MARK: A drag in progress, interrupted by the test's command

    /// The finger is real and is still moving when the session is asked to
    /// disconnect. The disconnect itself is `RemoteSession.disconnect()`
    /// called through the test's command file, not a tap on the toolbar.
    func testDragInProgressIsReleasedBeforeTheSessionClosesOnDisconnect() throws {
        try goLiveInTrackpadMode()
        let desktop = try desktop()
        let start = try readRecord()

        try drag(whileLeaving: "disconnect", after: start)

        let closed = try waitForRecord("the stand-in session to be closed") { !$0.marks(named: "library.disconnect").isEmpty }
        XCTAssertEqual(closed.commands, ["disconnect"])
        try assertInterruptedDrag(closed, since: start, desktop: desktop)
        try assertTheCommandItselfQueuedTheRelease(closed, command: "disconnect")
        try assertReleasesCameBeforeTheSessionClosed(closed)

        XCTAssertTrue(app.buttons["home.connect"].waitForExistence(timeout: 10))
        let settled = try waitForRecord("the disconnected state") { $0.currentState == "disconnected.userRequested" }
        XCTAssertEqual(settled.connectCalls, 1)
        try assertNothingFollows(settled)
    }

    /// The finger is real and is still moving when view-only mode is
    /// entered. The mode change itself is `InputController.setMode(.viewOnly)`
    /// called through the test's command file, not a tap on the toolbar.
    ///
    /// The button has to come up when the mode is entered, not when the
    /// finger lifts some seconds later, and the record is only read once
    /// the finger has lifted. So the two are told apart inside the record:
    ///
    /// - MiniBeach's release has a place in the record before the mark the
    ///   app leaves when `setMode` has returned. A release made any later,
    ///   by the gesture being cancelled a turn of the main queue afterwards
    ///   or by the finger lifting, comes after that mark.
    /// - The library was handed its release while the finger still had most
    ///   of its way to go: a helper thread saw it in the record within
    ///   `DuringDrag.promptly` of leaving the command, and the release is in
    ///   the first half of the finger's travel, which leaves the second
    ///   half and the hold at the end, more than that long, still to come.
    func testDragInProgressIsReleasedWhenViewOnlyModeIsEntered() throws {
        try goLiveInTrackpadMode()
        let desktop = try desktop()
        let start = try readRecord()

        let during = try drag(whileLeaving: "viewOnly", after: start)

        let released = try waitForRecord("view-only mode") { $0.inputMode == "viewOnly" }
        XCTAssertEqual(released.commands, ["viewOnly"])
        let end = try assertInterruptedDrag(released, since: start, desktop: desktop)
        try assertTheCommandItselfQueuedTheRelease(released, command: "viewOnly")

        // At the library, while the finger was still down.
        let halfWay = Double(desktop.centre.x) + (DuringDrag.travel.dx / 2) / desktop.pointsPerPixel
        XCTAssertLessThan(end.x, halfWay, "the release came in the first half of the finger's travel")
        let seenAfter = try XCTUnwrap(during.libraryReleaseSeenAfter,
                                      "the library was not handed the release within \(DuringDrag.promptly) s of the command being left")
        XCTAssertLessThan(seenAfter, DuringDrag.promptly)
        XCTAssertGreaterThan(DuringDrag.secondHalfAndHold, DuringDrag.promptly, "the finger is down for longer than that after the release")

        // The rest of the finger's movement, and its lifting, sent nothing,
        // and the session is still open.
        let settled = try recordAfterQuiet(1)
        XCTAssertEqual(settled.appEvents.count, released.appEvents.count)
        XCTAssertEqual(settled.libraryEvents.count, released.libraryEvents.count)
        XCTAssertEqual(settled.currentState, "live")
        XCTAssertTrue(settled.marks(named: "library.disconnect").isEmpty)
        XCTAssertTrue(viewOnlyBadge.waitForExistence(timeout: 5))
    }

    // MARK: Helpers

    /// What the helper thread saw while the finger was down.
    struct DuringDrag {
        /// The finger's travel in points, and how it is made.
        static let travel = CGVector(dx: 160, dy: 80)
        static let velocity: Double = 60                // points per second
        static let hold: TimeInterval = 1.5
        /// The time the second half of the travel takes at that velocity,
        /// plus the hold at the end: the finger is down for at least this
        /// long after any moment in the first half.
        static var secondHalfAndHold: TimeInterval {
            Double((travel.dx * travel.dx + travel.dy * travel.dy).squareRoot()) / 2 / velocity + hold
        }
        /// How soon after leaving the command the library must have been
        /// handed the release.
        static let promptly: TimeInterval = 1.5

        var commandWasLeft = false
        /// Seconds from leaving the command to the record showing the
        /// library's pointer event with no button down. Nil if that was not
        /// seen within `promptly`.
        var libraryReleaseSeenAfter: TimeInterval?
    }

    /// Presses, holds, and drags down and to the right, slowly, then keeps
    /// the finger down. Once the record shows the drag under way (the
    /// button down and three moves with it), a helper thread leaves
    /// `command` for the app, which carries it out while the finger is
    /// still on the glass. The helper then keeps reading the record and
    /// notes how soon the library's release appears in it.
    @discardableResult
    private func drag(whileLeaving command: String, after start: OfflineRecord) throws -> DuringDrag {
        let directory = try XCTUnwrap(commandDirectory)
        let earlier = start.appEvents.count
        let earlierLibrary = start.libraryEvents.count
        let seen = OSAllocatedUnfairLock(initialState: DuringDrag())
        DispatchQueue.global(qos: .userInitiated).async {
            let recordURL = directory.appendingPathComponent("record.json")
            func read() -> OfflineRecord? {
                guard let data = try? Data(contentsOf: recordURL) else { return nil }
                return try? JSONDecoder().decode(OfflineRecord.self, from: data)
            }
            let deadline = Date().addingTimeInterval(30)
            var leftAt: Date?
            while Date() < deadline, leftAt == nil {
                if let record = read(),
                   record.appEvents.dropFirst(earlier).filter({ $0.kind == "pointerMove" && $0.buttons == 1 }).count >= 3 {
                    try? OfflineUITestCase.leaveCommand(command, in: directory)
                    leftAt = Date()
                    seen.withLock { $0.commandWasLeft = true }
                } else {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
            guard let leftAt else { return }
            while Date().timeIntervalSince(leftAt) < DuringDrag.promptly {
                if let last = read()?.libraryEvents.dropFirst(earlierLibrary).last, last.kind == "pointer", last.buttons == 0 {
                    let after = Date().timeIntervalSince(leftAt)
                    seen.withLock { $0.libraryReleaseSeenAfter = after }
                    return
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }

        surfacePoint(dx: -DuringDrag.travel.dx / 2, dy: -DuringDrag.travel.dy / 2)
            .press(forDuration: 0.8, thenDragTo: surfacePoint(dx: DuringDrag.travel.dx / 2, dy: DuringDrag.travel.dy / 2),
                   withVelocity: XCUIGestureVelocity(DuringDrag.velocity), thenHoldForDuration: DuringDrag.hold)

        let during = seen.withLock { $0 }
        XCTAssertTrue(during.commandWasLeft, "the command was left while the finger was down")
        try waitForRecord("the app to carry out \"\(command)\"") { $0.commands == [command] }
        return during
    }

    /// MiniBeach's release of the button is in the record before the mark
    /// the app leaves when the command's own call has returned: the call
    /// queued it. Nothing made afterwards, by a cancelled gesture or by the
    /// finger lifting, can have a place before that mark.
    private func assertTheCommandItselfQueuedTheRelease(_ record: OfflineRecord, command: String,
                                                        file: StaticString = #filePath, line: UInt = #line) throws {
        let done = record.marks(named: "command.\(command).done")
        XCTAssertEqual(done.count, 1, "the command was carried out once", file: file, line: line)
        let mark = try XCTUnwrap(done.first, file: file, line: line)
        let release = try XCTUnwrap(record.appEvents.last, file: file, line: line)
        XCTAssertEqual(release.kind, "buttonChange", file: file, line: line)
        XCTAssertEqual(release.buttons, Expected.AppButton.none, file: file, line: line)
        XCTAssertLessThan(release.seq, mark.seq,
                          "MiniBeach queued the release before \"\(command)\" returned, not when the finger lifted",
                          file: file, line: line)
        // One release, and it is the last thing at either layer.
        XCTAssertEqual(record.appEvents.filter { $0.kind == "buttonChange" && $0.buttons == Expected.AppButton.none }.count, 1,
                       file: file, line: line)
        var buttons: UInt8 = 0, libraryReleases = 0
        for event in record.libraryEvents where event.kind == "pointer" {
            let now = event.buttons ?? buttons
            if buttons != 0, now == 0 { libraryReleases += 1 }
            buttons = now
        }
        XCTAssertEqual(libraryReleases, 1, "the library was handed one release", file: file, line: line)
        XCTAssertEqual(record.libraryEvents.last?.buttons, Expected.LibraryButton.none, file: file, line: line)
    }

    /// The More menu's line about protection, in offline test mode: it says
    /// nothing is connected, encrypted or verified, and nothing on screen
    /// says the stream is encrypted or the Mac verified.
    private func assertTheMenuClaimsNoProtection(file: StaticString = #filePath, line: UInt = #line) {
        let everything = app.descendants(matching: .any)
        let honest = app.staticTexts["Offline test: nothing is connected, encrypted or verified"]
        XCTAssertTrue(honest.waitForExistence(timeout: 5), "the menu says it is an offline test", file: file, line: line)
        XCTAssertTrue(honest.isHittable, "and the line is on screen", file: file, line: line)
        for claim in ["Encrypted by", "AES", "SRP", "verified by"] {
            let claims = everything.matching(NSPredicate(format: "label CONTAINS[c] %@", claim))
            XCTAssertEqual(claims.count, 0, "something on screen says \"\(claim)\"", file: file, line: line)
        }
    }

    /// The drag at both layers: the press at the pointer's start, moves
    /// with the button down, and then the release as the very last event,
    /// where the last move ended. Where that is depends on how far the
    /// finger had got, so only its direction is checked.
    @discardableResult
    private func assertInterruptedDrag(_ record: OfflineRecord, since start: OfflineRecord,
                                       desktop: Desktop) throws -> (x: Double, y: Double) {
        let app = record.appEvents(since: start)
        let library = record.libraryEvents(since: start)
        XCTAssertTrue(app.allSatisfy { $0.kind == "pointerMove" || $0.kind == "buttonChange" }, "\(app)")
        XCTAssertTrue(library.allSatisfy { $0.kind == "pointer" }, "\(library)")

        let appEnd = try assertDrag(
            app.map { DragStep(x: Double($0.x ?? -1), y: Double($0.y ?? -1), primaryDown: $0.buttons == Expected.AppButton.primary,
                               noButtons: $0.buttons == Expected.AppButton.none, isButtonChange: $0.kind == "buttonChange") },
            layer: "MiniBeach's events", desktop: desktop, expectedEnd: (0, 0), tolerance: 0, checksWhereItEnds: false)
        let libraryEnd = try assertDrag(
            library.map { DragStep(x: $0.x ?? -1, y: $0.y ?? -1, primaryDown: $0.buttons == Expected.LibraryButton.primary,
                                   noButtons: $0.buttons == Expected.LibraryButton.none, isButtonChange: nil) },
            layer: "the library's events", desktop: desktop, expectedEnd: (0, 0), tolerance: 0, checksWhereItEnds: false)
        XCTAssertEqual(libraryEnd.x, appEnd.x, "both layers release at the same pixel")
        XCTAssertEqual(libraryEnd.y, appEnd.y)

        // Cut short: the finger was to travel 160 by 80 points, and the
        // release came before it got there.
        XCTAssertLessThan(appEnd.x, Double(desktop.centre.x) + DuringDrag.travel.dx / desktop.pointsPerPixel - 1 / desktop.pointsPerPixel,
                          "the release came while the finger was still on its way")
        try assertNothingHeld(in: record)
        return appEnd
    }

    /// Every input event the library was handed has a place in the record
    /// before the call that closed the stand-in session, and that call was
    /// made once.
    private func assertReleasesCameBeforeTheSessionClosed(_ record: OfflineRecord,
                                                          file: StaticString = #filePath, line: UInt = #line) throws {
        let closes = record.marks(named: "library.disconnect")
        XCTAssertEqual(closes.count, 1, "the session is closed once", file: file, line: line)
        let close = try XCTUnwrap(closes.first, file: file, line: line)
        let lastInput = try XCTUnwrap(record.libraryEvents.last, file: file, line: line)
        XCTAssertLessThan(lastInput.seq, close.seq, "the last input reached the library before the session was closed",
                          file: file, line: line)
        let lastQueued = try XCTUnwrap(record.appEvents.last, file: file, line: line)
        XCTAssertLessThan(lastQueued.seq, close.seq, file: file, line: line)
    }
}
