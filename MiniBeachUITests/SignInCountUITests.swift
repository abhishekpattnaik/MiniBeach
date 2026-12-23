import XCTest

/// One tap, one sign-in attempt, and another attempt only on another tap.
///
/// A sign-in attempt is counted where the app would start one: each call of
/// the back end's `connect`, which `MarionetteEngine` makes once per engine
/// and `RemoteSession` makes an engine for once per attempt. The stand-in
/// back end counts those calls. It signs in to nothing.
final class SignInCountUITests: OfflineUITestCase {
    func testOneTapIsOneSignInAndAnotherNeedsAnotherTap() throws {
        // Nothing signs in by launching.
        var record = try recordAfterQuiet(2)
        XCTAssertEqual(record.connectCalls, 0)
        XCTAssertEqual(record.stateNames, ["idle"])

        // One tap on Connect: exactly one attempt, and the pattern is live.
        try tapConnectAndWaitForTheDesktop()
        record = try readRecord()
        XCTAssertEqual(record.connectCalls, 1)
        XCTAssertEqual(record.credentialAnswers, 1, "the credentials were handed over once")
        XCTAssertEqual(record.sessionsOpened, 1)

        // What the engine asked the back end for on that attempt.
        let request = try XCTUnwrap(record.lastRequest)
        XCTAssertTrue(request.requiresServerAuthentication)
        XCTAssertTrue(request.requiresEncryption)
        XCTAssertFalse(request.transportIsTunnelled)
        XCTAssertFalse(request.transportSupportsDatagrams)
        XCTAssertTrue(request.standardModeRequired)
        XCTAssertFalse(request.wantsClipboard)
        XCTAssertFalse(request.wantsAudio)

        record = try recordAfterQuiet(2)
        XCTAssertEqual(record.connectCalls, 1, "a live desktop does not sign in again")

        // The connection drops.
        try sendCommand("drop")
        try waitForRecord("the session to report the lost connection and stay there") {
            $0.currentState == "disconnected.connectionLost"
        }
        XCTAssertEqual(try readRecord().connectCalls, 1, "a dropped connection is not followed by a sign-in")
        let title = app.staticTexts["desktop.status.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), "the card for a lost connection appears")
        XCTAssertEqual(title.label, "Connection lost")
        XCTAssertTrue(app.staticTexts["The connection to Offline Test Mac ended. Tap Reconnect to sign in again."].exists)
        let reconnect = app.buttons["desktop.status.reconnect"]
        XCTAssertTrue(reconnect.exists)
        assertOfflineLabelIsShown(on: .desktop)

        // Six seconds with nobody touching anything: still one attempt, and
        // "Reconnecting" is never on screen.
        let quietUntil = Date().addingTimeInterval(6)
        var looks = 0
        while Date() < quietUntil {
            XCTAssertFalse(app.staticTexts["Reconnecting"].exists, "no reconnection is shown")
            XCTAssertEqual(title.label, "Connection lost")
            XCTAssertEqual(try readRecord().connectCalls, 1, "nothing signs in again by itself")
            looks += 1
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertGreaterThanOrEqual(looks, 5)
        record = try readRecord()
        XCTAssertEqual(record.connectCalls, 1)
        XCTAssertEqual(record.currentState, "disconnected.connectionLost")
        XCTAssertFalse(record.stateNames.contains("reconnecting"), "the session was never reconnecting: \(record.stateNames)")

        // Leaving the app and coming back does not sign in either.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.wait(for: .runningBackgroundSuspended, timeout: 10))
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        // Before anything else is tapped: still the offline test mode.
        assertOfflineLabelIsShown(on: .desktop)
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Connection lost")
        record = try recordAfterQuiet(3)
        XCTAssertEqual(record.connectCalls, 1, "coming back to the foreground does not sign in")
        XCTAssertEqual(record.currentState, "disconnected.connectionLost")
        XCTAssertFalse(record.stateNames.contains("reconnecting"))
        XCTAssertFalse(app.staticTexts["Reconnecting"].exists)

        // One tap on Reconnect: exactly one more.
        reconnect.tap()
        try waitForRecord("the pattern to be live again") { $0.currentState == "live" && $0.connectCalls >= 2 }
        XCTAssertTrue(modeButton.waitForExistence(timeout: 10))
        record = try recordAfterQuiet(3)
        XCTAssertEqual(record.connectCalls, 2)
        XCTAssertEqual(record.credentialAnswers, 2)
        XCTAssertEqual(record.sessionsOpened, 2)
        XCTAssertFalse(record.stateNames.contains("reconnecting"), "a tap on Reconnect is a new attempt, not a reconnection")

        // Leaving while the desktop is live closes it, and coming back
        // waits for a tap as well.
        XCUIDevice.shared.press(.home)
        try waitForRecord("the session to end on leaving the foreground") { $0.currentState == "disconnected.connectionLost" }
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        assertOfflineLabelIsShown(on: .desktop)
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Connection lost")
        record = try recordAfterQuiet(3)
        XCTAssertEqual(record.connectCalls, 2, "returning to a desktop that was closed on leaving does not sign in")
        XCTAssertEqual(record.currentState, "disconnected.connectionLost")
        XCTAssertFalse(record.stateNames.contains("reconnecting"))
        XCTAssertEqual(record.dropsPerformed, 1)

        // No input was sent at any point in this test.
        XCTAssertTrue(record.appEvents.isEmpty && record.libraryEvents.isEmpty)
    }
}
