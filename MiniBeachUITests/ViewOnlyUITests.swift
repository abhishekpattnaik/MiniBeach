import XCTest

/// "In view-only mode no method that produces Mac input is called at all"
/// (`TrackpadGestureView`). A Simulator run starts in view-only mode, and
/// the app in offline test mode keeps that start.
final class ViewOnlyUITests: OfflineUITestCase {
    func testViewOnlyModeSendsNothingForTapsDragsAndGlides() throws {
        try tapConnectAndWaitForTheDesktop()
        let live = try readRecord()
        XCTAssertEqual(live.inputMode, "viewOnly")
        XCTAssertEqual(modeButton.label, "View only. Switch to trackpad mode")
        XCTAssertTrue(viewOnlyBadge.waitForExistence(timeout: 5), "the view-only badge is shown")

        // Typing cannot be tried in this mode: the keyboard button is
        // disabled, so there is no keyboard and no accessory row to type
        // on. (That `InputController.type` sends nothing in view-only mode
        // is covered by the unit tests.)
        XCTAssertFalse(keyboardButton.isEnabled, "the keyboard button is disabled in view-only mode")
        keyboardButton.tap()
        XCTAssertFalse(softwareKeyboard.waitForExistence(timeout: 2), "no keyboard appears in view-only mode")
        XCTAssertFalse(accessoryKey("command").exists)

        // Every touch the trackpad tests make.
        surfacePoint(dx: -90, dy: -120).tap()
        surfacePoint(dx: 110, dy: 140).tap()
        surface.twoFingerTap()
        surfacePoint(dx: 40, dy: 25).press(forDuration: 0.05, thenDragTo: surfacePoint(dx: -40, dy: -25),
                                           withVelocity: XCUIGestureVelocity(100), thenHoldForDuration: 0.2)
        surfacePoint(dx: -60, dy: -30).press(forDuration: 0.8, thenDragTo: surfacePoint(dx: 40, dy: 30))
        surface.swipeLeft()

        let quiet = try recordAfterQuiet(2)
        XCTAssertEqual(quiet.appEvents.map(AppExpectation.init), [], "view-only mode queues nothing")
        XCTAssertEqual(quiet.libraryEvents.map(LibraryExpectation.init), [], "view-only mode hands the library nothing")
        XCTAssertEqual(quiet.currentState, "live")
        XCTAssertEqual(quiet.connectCalls, 1)

        // The same record does fill once trackpad mode is on, so the
        // silence above was the mode and not a recorder that sees nothing.
        try switchToTrackpadMode()
        surfacePoint().tap()
        let clicked = try waitForRecord("a click in trackpad mode") { $0.libraryEvents.count >= 3 }
        XCTAssertEqual(clicked.appEvents.count, 3)
        XCTAssertEqual(clicked.libraryEvents.last?.buttons, Expected.LibraryButton.none)

        // And back: with the keyboard up, switching to view only takes the
        // keyboard away, and touches send nothing again.
        try showKeyboard()
        try switchToViewOnlyMode()
        assertKeyboardIsHidden()
        XCTAssertFalse(keyboardButton.isEnabled)
        let before = try readRecord()
        surfacePoint(dx: 20, dy: 20).tap()
        surfacePoint(dx: -60, dy: -30).press(forDuration: 0.8, thenDragTo: surfacePoint(dx: 40, dy: 30))
        let after = try recordAfterQuiet(2)
        XCTAssertEqual(after.appEvents.count, before.appEvents.count, "\(after.appEvents(since: before))")
        XCTAssertEqual(after.libraryEvents.count, before.libraryEvents.count, "\(after.libraryEvents(since: before))")
        try assertNothingHeld(in: after)
    }
}
