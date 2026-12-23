import XCTest

/// Base of every MiniBeach UI test.
///
/// These tests drive the real app in the Simulator: its screens, gesture
/// recognisers, keyboard view, `InputController`, `RemoteSession` and
/// `MarionetteEngine`. The one thing replaced is the library's back end, by
/// the app's offline stand-in, which connects to nothing and records the
/// events it is handed.
///
/// What they show is which key and pointer events MiniBeach emits and hands
/// to the library. They do not show that a Mac, or any app on one, received
/// anything, and they say nothing about what the real library writes to the
/// network.
///
/// Safety: the app is only ever launched with the offline argument, and
/// `launchOffline()` fails the test before anything is tapped unless the
/// app's offline label is on screen. A UI test must never be able to tap
/// Connect in the normal app, where it would sign in to the saved Mac.
@MainActor
class OfflineUITestCase: XCTestCase {
    static let launchArgument = "-MiniBeachOfflineUITest"
    static let directoryKey = "MINIBEACH_OFFLINE_UITEST_DIR"
    static let labelIdentifier = "offline-test.label"
    static let labelText = "OFFLINE TEST. This is not a Mac."

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Set only once the offline label has been seen.
    private(set) var app: XCUIApplication!
    private var directory: URL?

    // The synchronous set-up and tear-down, which XCTest calls on the main
    // thread. The asynchronous ones are not used: a failed assertion in an
    // asynchronous `setUp` left the run hanging in tear-down here, where a
    // failure in these stops the test at once like one in a test method.
    nonisolated override func setUpWithError() throws {
        // Already on the main thread, which is what makes this safe.
        nonisolated(unsafe) let test = self
        try MainActor.assumeIsolated {
            test.continueAfterFailure = false
            try test.launchOffline()
        }
    }

    nonisolated override func tearDownWithError() throws {
        nonisolated(unsafe) let test = self
        MainActor.assumeIsolated {
            test.keepRecordAsEvidence()
            // Never left running in the Simulator.
            XCUIApplication().terminate()
            if let directory = test.directory { try? FileManager.default.removeItem(at: directory) }
            test.directory = nil
            test.app = nil
        }
    }

    /// The record as text: what the test typed and touched, and nothing
    /// else. It is attached to the test's result, where Xcode keeps it only
    /// if the test failed, and printed when the run was started with
    /// `TEST_RUNNER_MINIBEACH_UITEST_PRINT_RECORD=1` in the environment.
    private func keepRecordAsEvidence() {
        guard let record = try? readRecord() else { return }
        let text = """
            states: \(record.stateNames)
            mode: \(record.inputMode) connects: \(record.connectCalls) credentialAnswers: \(record.credentialAnswers) \
            sessions: \(record.sessionsOpened) drops: \(record.dropsPerformed) commands: \(record.commands)
            marks: \(record.marks.map { "\($0.seq):\($0.name)" })
            app events (\(record.appEvents.count)): \(record.appEvents.map { "\($0.seq):\($0)" })
            library events (\(record.libraryEvents.count)): \(record.libraryEvents.map { "\($0.seq):\($0)" })
            """
        let attachment = XCTAttachment(string: text)
        attachment.name = "offline record"
        attachment.lifetime = .deleteOnSuccess
        add(attachment)
        if ProcessInfo.processInfo.environment["MINIBEACH_UITEST_PRINT_RECORD"] == "1" {
            print("OFFLINE RECORD \(name)\n\(text)")
        }
    }

    // MARK: Launch

    private func launchOffline() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiniBeachOfflineUITest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory

        let launched = XCUIApplication()
        launched.launchArguments = [Self.launchArgument]
        launched.launchEnvironment = [Self.directoryKey: directory.path]
        launched.launch()

        // Before anything is tapped: this must be the offline test mode.
        let label = launched.staticTexts[Self.labelIdentifier].firstMatch
        guard label.waitForExistence(timeout: 20) else {
            launched.terminate()
            XCTFail("The offline test label is not on screen. Nothing was tapped.")
            throw Failure(description: "not in offline test mode")
        }
        guard label.label == Self.labelText,
              launched.staticTexts["Offline Test Mac"].exists,
              launched.staticTexts["offline.invalid:59999"].exists else {
            launched.terminate()
            XCTFail("The app is not showing the offline test Mac. Nothing was tapped.")
            throw Failure(description: "not showing the offline test Mac")
        }
        app = launched

        let record = try waitForRecord("the app's first record") { _ in true }
        XCTAssertEqual(record.connectCalls, 0, "nothing signs in before a tap")
        XCTAssertEqual(record.stateNames, ["idle"])
        XCTAssertEqual(record.inputMode, "viewOnly", "a Simulator run starts in view-only mode")
        XCTAssertTrue(record.appEvents.isEmpty && record.libraryEvents.isEmpty)
    }

    /// Which of the app's screens are up, one over the other. Each carries
    /// its own offline label, and a screen that is covered stays in the
    /// accessibility tree, so the number of labels is the number of screens.
    enum Screens: Int {
        /// The Home screen alone.
        case home = 1
        /// The desktop screen over Home.
        case desktop = 2
    }

    /// Asserts that every screen now up carries the offline label, the one
    /// on top included.
    func assertOfflineLabelIsShown(on screens: Screens, file: StaticString = #filePath, line: UInt = #line) {
        let labels = app.staticTexts.matching(identifier: Self.labelIdentifier)
        XCTAssertEqual(labels.count, screens.rawValue, "one offline test label for each screen that is up", file: file, line: line)
        for index in 0..<labels.count {
            XCTAssertEqual(labels.element(boundBy: index).label, Self.labelText, file: file, line: line)
        }
    }

    // MARK: The record

    private var recordURL: URL? { directory?.appendingPathComponent("record.json") }

    func readRecord() throws -> OfflineRecord {
        guard let recordURL else { throw Failure(description: "no record directory") }
        return try JSONDecoder().decode(OfflineRecord.self, from: Data(contentsOf: recordURL))
    }

    /// Reads the record until `condition` holds.
    @discardableResult
    func waitForRecord(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                       _ condition: (OfflineRecord) -> Bool) throws -> OfflineRecord {
        let deadline = Date().addingTimeInterval(timeout)
        var last: OfflineRecord?
        while true {
            if let record = try? readRecord() {
                last = record
                if condition(record) { return record }
            }
            guard Date() < deadline else { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let seen = last.map {
            "states=\($0.stateNames) mode=\($0.inputMode) connects=\($0.connectCalls) "
                + "app=\($0.appEvents.suffix(12)) library=\($0.libraryEvents.suffix(12))"
        } ?? "no record could be read"
        XCTFail("Timed out waiting for \(what). \(seen)", file: file, line: line)
        throw Failure(description: "timed out waiting for \(what)")
    }

    /// A deliberate wait during which nothing is expected to happen, then
    /// the record as it stands.
    func recordAfterQuiet(_ seconds: TimeInterval) throws -> OfflineRecord {
        Thread.sleep(forTimeInterval: seconds)
        return try readRecord()
    }

    /// Leaves one word for the app (see `OfflineUITestMode.startCommands`)
    /// and waits until the app has carried it out.
    func sendCommand(_ word: String, file: StaticString = #filePath, line: UInt = #line) throws {
        guard let directory else { throw Failure(description: "no record directory") }
        let before = try readRecord().commands.count
        try Self.leaveCommand(word, in: directory)
        try waitForRecord("the app to carry out \"\(word)\"", file: file, line: line) {
            $0.commands.count == before + 1 && $0.commands.last == word
        }
    }

    nonisolated static func leaveCommand(_ word: String, in directory: URL) throws {
        try Data(word.utf8).write(to: directory.appendingPathComponent("command"), options: .atomic)
    }

    /// The directory, for a helper thread that leaves a command while a
    /// touch is held down.
    var commandDirectory: URL? { directory }

    // MARK: Screens

    var surface: XCUIElement { app.otherElements["desktop.surface"] }
    var modeButton: XCUIElement { app.buttons["desktop.toolbar.mode"] }
    var keyboardButton: XCUIElement { app.buttons["desktop.toolbar.keyboard"] }
    var viewOnlyBadge: XCUIElement { app.descendants(matching: .any)["desktop.viewOnlyBadge"] }

    func accessoryKey(_ name: String) -> XCUIElement { app.buttons["keyboard.accessory.\(name)"] }

    /// One tap on Connect, then the offline pattern live.
    func tapConnectAndWaitForTheDesktop(file: StaticString = #filePath, line: UInt = #line) throws {
        assertOfflineLabelIsShown(on: .home, file: file, line: line)
        let connect = app.buttons["home.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10), file: file, line: line)
        connect.tap()
        try waitForRecord("the offline pattern to go live", file: file, line: line) { $0.currentState == "live" }
        XCTAssertTrue(modeButton.waitForExistence(timeout: 10), "the toolbar appears once live", file: file, line: line)
        XCTAssertTrue(surface.waitForExistence(timeout: 10), file: file, line: line)
        assertOfflineLabelIsShown(on: .desktop, file: file, line: line)
    }

    /// Switches from the Simulator's view-only start to trackpad mode with
    /// the real toolbar button.
    func switchToTrackpadMode(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(modeButton.label, "View only. Switch to trackpad mode", file: file, line: line)
        modeButton.tap()
        try waitForRecord("trackpad mode", file: file, line: line) { $0.inputMode == "trackpad" }
        XCTAssertEqual(modeButton.label, "Trackpad mode. Switch to view only", file: file, line: line)
    }

    func switchToViewOnlyMode(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(modeButton.label, "Trackpad mode. Switch to view only", file: file, line: line)
        modeButton.tap()
        try waitForRecord("view-only mode", file: file, line: line) { $0.inputMode == "viewOnly" }
        XCTAssertEqual(modeButton.label, "View only. Switch to trackpad mode", file: file, line: line)
    }

    /// Connects and switches to trackpad mode: the start of every test that
    /// sends input.
    func goLiveInTrackpadMode() throws {
        try tapConnectAndWaitForTheDesktop()
        try switchToTrackpadMode()
        let record = try readRecord()
        XCTAssertTrue(record.appEvents.isEmpty && record.libraryEvents.isEmpty, "nothing is sent by connecting")
    }

    // MARK: Geometry

    /// The desktop as the stand-in publishes it, in framebuffer pixels.
    struct Desktop {
        let width: Double
        let height: Double
        /// View points per framebuffer pixel with the desktop fitted, which
        /// is how a new connection starts (`ViewportTransform.fitScale`).
        let pointsPerPixel: Double
        /// Where the pointer starts: the middle (`RelativePointer`).
        var centre: (x: Int, y: Int) { (Int(width / 2), Int(height / 2)) }

        func contains(x: Double, y: Double) -> Bool { x >= 0 && y >= 0 && x <= width - 1 && y <= height - 1 }
    }

    func desktop() throws -> Desktop {
        let record = try readRecord()
        let frame = surface.frame
        XCTAssertGreaterThan(record.desktopWidth, 0)
        XCTAssertGreaterThan(frame.width, 0)
        let width = Double(record.desktopWidth), height = Double(record.desktopHeight)
        return Desktop(width: width, height: height,
                       pointsPerPixel: min(Double(frame.width) / width, Double(frame.height) / height))
    }

    /// A point on the desktop surface, as an offset in points from its
    /// centre.
    func surfacePoint(dx: CGFloat = 0, dy: CGFloat = 0) -> XCUICoordinate {
        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: dx, dy: dy))
    }
}

extension OfflineRecord {
    /// The events recorded after `earlier` was read.
    func appEvents(since earlier: OfflineRecord) -> [AppEvent] { Array(appEvents.dropFirst(earlier.appEvents.count)) }
    func libraryEvents(since earlier: OfflineRecord) -> [LibraryEvent] {
        Array(libraryEvents.dropFirst(earlier.libraryEvents.count))
    }
}
