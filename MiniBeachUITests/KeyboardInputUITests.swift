import XCTest

/// Typing through the app's keyboard view (`KeyboardInputView`) and its
/// accessory row, and the key events that come out at MiniBeach's own layer
/// and at the library boundary.
///
/// There are two ways to put text into that view, and each test that types
/// exists once for each, named for the one it uses (`TextEntry`):
///
/// - "OnTheSoftwareKeyboard": by tapping the keys of the iOS software
///   keyboard on screen, one tap per key, with Shift and the numbers plane
///   reached by tapping their keys too. iOS then calls `insertText` and
///   `deleteBackward` on the app's view, exactly as for a person. This is
///   the only way in on an iPhone.
/// - "WithTypeText": by XCUITest's `typeText`, which synthesises keyboard
///   input for the view with keyboard focus; iOS delivers it through the
///   same two methods. It does not go through the software keys, so it says
///   nothing about what those keys do to the text.
///
/// Whether the software keyboard is on screen is the Simulator's to decide:
/// iOS keeps it off screen while it believes a hardware keyboard is in use,
/// and shows only the app's accessory row. No Simulator setting is changed
/// here. When its keys are not on screen, a software keyboard test is
/// SKIPPED, never run another way: it shows as skipped in the result, and a
/// run that skipped them has not tapped a single software key. The
/// accessory row's keys are always tapped on screen.
final class KeyboardInputUITests: OfflineUITestCase {
    // MARK: A sentence

    func testTypingASentenceOnTheSoftwareKeyboard() throws { try typingASentence(.softwareKeys) }
    func testTypingASentenceWithTypeText() throws { try typingASentence(.typeText) }

    /// "Each character is sent as a key press and release"
    /// (`InputController.type`), and "a character a US keyboard can type is
    /// sent as the key that types it, with the character"
    /// (`MarionetteKeyMapper`). Plain typing presses no Shift of its own: a
    /// capital goes as its key with the capital as its character.
    private func typingASentence(_ entry: TextEntry) throws {
        try goLiveInTrackpadMode()
        try showKeyboard(for: entry)
        let start = try readRecord()

        // Capitals, a digit, punctuation and spaces.
        let sentence = "Hi Mac 7, ok?"
        try enterText(sentence, entry)

        let expectedApp = Expected.appEvents(typing: sentence)
        let expectedLibrary = try XCTUnwrap(Expected.libraryEvents(typing: sentence))
        let record = try waitForRecord("every key of the sentence at the library") {
            $0.libraryEvents(since: start).count >= expectedLibrary.count
        }
        XCTAssertEqual(record.appEvents(since: start).map(AppExpectation.init), expectedApp)
        XCTAssertEqual(record.libraryEvents(since: start).map(LibraryExpectation.init), expectedLibrary)
        try assertNothingHeld(in: record)
        try assertNothingFollows(record)
    }

    // MARK: Keys that are not characters

    func testReturnBackspaceTabEscapeAndArrowOnTheSoftwareKeyboard() throws { try returnBackspaceTabEscapeAndArrow(.softwareKeys) }
    func testReturnBackspaceTabEscapeAndArrowWithTypeText() throws { try returnBackspaceTabEscapeAndArrow(.typeText) }

    /// Return and Backspace from the keyboard, then Tab, Esc and an
    /// arrow from the accessory row. Each is "sent as that physical key"
    /// (`MarionetteKeyMapper`), down and then up, with no character.
    private func returnBackspaceTabEscapeAndArrow(_ entry: TextEntry) throws {
        try goLiveInTrackpadMode()
        try showKeyboard(for: entry)
        var last = try readRecord()

        let keys: [(name: String, press: () throws -> Void, keysym: UInt32, usage: UInt16)] = [
            ("Return", { try self.pressReturn(entry) }, Expected.Keysym.return, Expected.Usage.returnOrEnter),
            ("Backspace", { try self.pressBackspace(entry) }, Expected.Keysym.backspace, Expected.Usage.deleteBackward),
            ("Tab", { self.accessoryKey("tab").tap() }, Expected.Keysym.tab, Expected.Usage.tab),
            ("Esc", { self.accessoryKey("escape").tap() }, Expected.Keysym.escape, Expected.Usage.escape),
            ("Left arrow", { self.accessoryKey("left").tap() }, Expected.Keysym.left, Expected.Usage.leftArrow),
        ]
        for key in keys {
            try key.press()
            let record = try waitForRecord("\(key.name) at the library") { $0.libraryEvents(since: last).count >= 2 }
            XCTAssertEqual(record.appEvents(since: last).map(AppExpectation.init), Expected.appEvents(pressing: key.keysym), key.name)
            XCTAssertEqual(record.libraryEvents(since: last).map(LibraryExpectation.init),
                           Expected.libraryEvents(namedKey: key.usage), key.name)
            last = record
        }
        try assertNothingHeld(in: last)
        try assertNothingFollows(last)
    }

    // MARK: A shortcut

    func testCommandShortcutHoldsCommandAroundTheKeyAndThenReleasesItOnTheSoftwareKeyboard() throws {
        try commandShortcutHoldsCommandAroundTheKeyAndThenReleasesIt(.softwareKeys)
    }

    func testCommandShortcutHoldsCommandAroundTheKeyAndThenReleasesItWithTypeText() throws {
        try commandShortcutHoldsCommandAroundTheKeyAndThenReleasesIt(.typeText)
    }

    /// The accessory row's modifier keys latch: "Held modifiers apply to the
    /// first character and are then released, so tapping Command and then
    /// "c" sends Command-C once" (`InputController.type`). At the library
    /// boundary the letter is a shortcut stroke carrying the Command flag,
    /// between Command going down and Command coming up
    /// (`MarionetteKeyMapper`).
    private func commandShortcutHoldsCommandAroundTheKeyAndThenReleasesIt(_ entry: TextEntry) throws {
        try goLiveInTrackpadMode()
        try showKeyboard(for: entry)
        let start = try readRecord()
        let command = accessoryKey("command")
        XCTAssertEqual(command.value as? String, "Not held")

        // Command goes down when its key is tapped, and stays down.
        command.tap()
        let held = try waitForRecord("Command down at the library") { $0.libraryEvents(since: start).count >= 1 }
        XCTAssertEqual(held.appEvents(since: start).map(AppExpectation.init), [.key(keysym: Expected.Keysym.superLeft, down: true)])
        XCTAssertEqual(held.libraryEvents(since: start).map(LibraryExpectation.init), [
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: true),
        ])
        XCTAssertEqual(command.value as? String, "Held", "the row shows the modifier as held")
        let stillHeld = try recordAfterQuiet(1)
        XCTAssertEqual(stillHeld.libraryEvents.count, held.libraryEvents.count, "nothing releases it until a key is typed")

        // "a": the key, with Command held, and then Command comes up.
        try enterText("a", entry)
        let shortcut = try waitForRecord("Command-A at the library") { $0.libraryEvents(since: held).count >= 3 }
        XCTAssertEqual(shortcut.appEvents(since: held).map(AppExpectation.init), [
            .key(keysym: 0x61, down: true),
            .key(keysym: 0x61, down: false),
            .key(keysym: Expected.Keysym.superLeft, down: false),
        ])
        XCTAssertEqual(shortcut.libraryEvents(since: held).map(LibraryExpectation.init), [
            .key(key: 0x04, characters: "a", charactersIgnoringModifiers: "a", modifiers: Expected.Modifier.leftCommand, down: true),
            .key(key: 0x04, characters: "a", charactersIgnoringModifiers: "a", modifiers: Expected.Modifier.leftCommand, down: false),
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: false),
        ])
        XCTAssertEqual(command.value as? String, "Not held")
        try assertNothingHeld(in: shortcut)

        // The next letter is plain again: the modifier really was let go.
        try enterText("a", entry)
        let plain = try waitForRecord("a plain a at the library") { $0.libraryEvents(since: shortcut).count >= 2 }
        XCTAssertEqual(plain.appEvents(since: shortcut).map(AppExpectation.init), Expected.appEvents(typing: "a"))
        XCTAssertEqual(plain.libraryEvents(since: shortcut).map(LibraryExpectation.init), Expected.libraryEvents(typing: "a"))

        // "With Command, Option or Control held, send the unshifted letter:
        // the iOS keyboard may be in caps" (`InputController.type`). Command
        // and then a capital A from the keyboard is still Command-A,
        // with no Shift.
        command.tap()
        try enterText("A", entry)
        let capital = try waitForRecord("Command and a capital A at the library") { $0.libraryEvents(since: plain).count >= 4 }
        XCTAssertEqual(capital.appEvents(since: plain).map(AppExpectation.init), [
            .key(keysym: Expected.Keysym.superLeft, down: true),
            .key(keysym: 0x61, down: true),
            .key(keysym: 0x61, down: false),
            .key(keysym: Expected.Keysym.superLeft, down: false),
        ])
        XCTAssertEqual(capital.libraryEvents(since: plain).map(LibraryExpectation.init), [
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: true),
            .key(key: 0x04, characters: "a", charactersIgnoringModifiers: "a", modifiers: Expected.Modifier.leftCommand, down: true),
            .key(key: 0x04, characters: "a", charactersIgnoringModifiers: "a", modifiers: Expected.Modifier.leftCommand, down: false),
            .key(key: Expected.Usage.leftCommand, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: false),
        ])
        try assertNothingHeld(in: capital)
        try assertNothingFollows(capital)
    }

    // MARK: Shift from the accessory row

    func testShiftLatchedOnTheAccessoryRowTypesACapitalOnTheSoftwareKeyboard() throws {
        try shiftLatchedOnTheAccessoryRowTypesACapital(.softwareKeys)
    }

    func testShiftLatchedOnTheAccessoryRowTypesACapitalWithTypeText() throws {
        try shiftLatchedOnTheAccessoryRowTypesACapital(.typeText)
    }

    /// Shift tapped on the accessory row, then a small "a" from the
    /// keyboard. MiniBeach's own layer holds Shift around the letter as it
    /// was typed. At the library boundary the key carries what it types with
    /// Shift, the capital, because the library writes a Mac the keysym of
    /// that character and a Mac takes Shift from the keysym
    /// (`MarionetteKeyMapper`). Then Shift comes up and the next letter is
    /// small again.
    private func shiftLatchedOnTheAccessoryRowTypesACapital(_ entry: TextEntry) throws {
        try goLiveInTrackpadMode()
        try showKeyboard(for: entry)
        let start = try readRecord()
        let shift = accessoryKey("shift")
        XCTAssertEqual(shift.value as? String, "Not held")

        shift.tap()
        let held = try waitForRecord("Shift down at the library") { $0.libraryEvents(since: start).count >= 1 }
        XCTAssertEqual(held.appEvents(since: start).map(AppExpectation.init), [.key(keysym: Expected.Keysym.shiftLeft, down: true)])
        XCTAssertEqual(held.libraryEvents(since: start).map(LibraryExpectation.init), [
            .key(key: Expected.Usage.leftShift, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: true),
        ])
        XCTAssertEqual(shift.value as? String, "Held")

        try enterText("a", entry)
        let typed = try waitForRecord("the shifted letter at the library") { $0.libraryEvents(since: held).count >= 3 }
        XCTAssertEqual(typed.appEvents(since: held).map(AppExpectation.init), [
            .key(keysym: 0x61, down: true),
            .key(keysym: 0x61, down: false),
            .key(keysym: Expected.Keysym.shiftLeft, down: false),
        ])
        XCTAssertEqual(typed.libraryEvents(since: held).map(LibraryExpectation.init), [
            .key(key: 0x04, characters: "A", charactersIgnoringModifiers: "A", modifiers: Expected.Modifier.leftShift, down: true),
            .key(key: 0x04, characters: "A", charactersIgnoringModifiers: "A", modifiers: Expected.Modifier.leftShift, down: false),
            .key(key: Expected.Usage.leftShift, characters: nil, charactersIgnoringModifiers: nil, modifiers: 0, down: false),
        ])
        XCTAssertEqual(shift.value as? String, "Not held")
        try assertNothingHeld(in: typed)

        // Shift was let go: the next "a" is small at both layers.
        try enterText("a", entry)
        let plain = try waitForRecord("a plain a at the library") { $0.libraryEvents(since: typed).count >= 2 }
        XCTAssertEqual(plain.appEvents(since: typed).map(AppExpectation.init), Expected.appEvents(typing: "a"))
        XCTAssertEqual(plain.libraryEvents(since: typed).map(LibraryExpectation.init), Expected.libraryEvents(typing: "a"))
        try assertNothingHeld(in: plain)
        try assertNothingFollows(plain)
    }

    // MARK: Other text with typeText

    /// A second text through XCUITest's `typeText`, with a full stop, which
    /// the sentence above does not have.
    func testTypeTextReachesTheSameKeyPath() throws {
        try goLiveInTrackpadMode()
        try showKeyboard(for: .typeText)
        let start = try readRecord()

        let text = "Ok 2."
        try enterText(text, .typeText)

        let expectedLibrary = try XCTUnwrap(Expected.libraryEvents(typing: text))
        let record = try waitForRecord("the typed text at the library") {
            $0.libraryEvents(since: start).count >= expectedLibrary.count
        }
        XCTAssertEqual(record.appEvents(since: start).map(AppExpectation.init), Expected.appEvents(typing: text))
        XCTAssertEqual(record.libraryEvents(since: start).map(LibraryExpectation.init), expectedLibrary)
        try assertNothingHeld(in: record)
        try assertNothingFollows(record)
    }
}

/// How a test puts text into the app's keyboard view. A test uses the one
/// it is given and no other.
enum TextEntry: String {
    case softwareKeys = "taps on the keys of the iOS software keyboard on screen"
    case typeText = "XCUITest typeText"
}

extension OfflineUITestCase {
    var softwareKeyboard: XCUIElement { app.keyboards.firstMatch }

    /// Brings up the keyboard with the toolbar's own button and waits for
    /// the app's accessory row.
    ///
    /// - Parameter entry: how the test is going to enter text, or nil for a
    ///   test that taps only the accessory row. For `.softwareKeys` the
    ///   software keyboard's keys must be on screen: if they are not, the
    ///   test is skipped here, before it has typed anything, and nothing is
    ///   entered another way in its place.
    func showKeyboard(for entry: TextEntry? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(keyboardButton.label, "Show keyboard", file: file, line: line)
        XCTAssertTrue(keyboardButton.isEnabled, "the keyboard button is enabled in trackpad mode", file: file, line: line)
        keyboardButton.tap()
        let command = accessoryKey("command")
        guard command.waitForExistence(timeout: 10), command.isHittable else {
            XCTFail("The keyboard's accessory row did not appear.", file: file, line: line)
            throw Failure(description: "no accessory row")
        }
        XCTAssertEqual(keyboardButton.label, "Hide keyboard", file: file, line: line)
        assertOfflineLabelIsShown(on: .desktop, file: file, line: line)

        guard let entry else { return }
        if entry == .softwareKeys {
            // The software keyboard slides up after the accessory row.
            let deadline = Date().addingTimeInterval(5)
            while !softwareKeysAreOnScreen, Date() < deadline { Thread.sleep(forTimeInterval: 0.25) }
            guard softwareKeysAreOnScreen || anySoftwareKeyIsOnScreen else {
                let words = "TEXT ENTRY \(name): SKIPPED, the iOS software keyboard is not on screen"
                XCTContext.runActivity(named: words) { _ in }
                print(words)
                throw XCTSkip("""
                    The iOS software keyboard is not on screen in this Simulator, which keeps it away while it \
                    believes a hardware keyboard is in use. No software key was tapped and nothing was typed \
                    another way in its place. No Simulator setting is changed by these tests.
                    """, file: file, line: line)
            }
            // The keyboard comes up on its letters, in lower case. The key
            // taps below would work round a keyboard that came up on
            // another plane, so that is checked here, where a person would
            // notice it. (Tried: setting the view's autocapitalisation to
            // all characters did not change the plane this Simulator
            // brought up, so this check is not evidence about that trait.)
            XCTAssertTrue(softwareKeyboard.keys["q"].exists && !softwareKeyboard.keys["Q"].exists,
                          "the software keyboard comes up on its lower-case letters", file: file, line: line)
        }
        let words = "TEXT ENTRY \(name): \(entry.rawValue)"
        XCTContext.runActivity(named: words) { _ in }
        print(words)
    }

    /// The software keyboard's keys are in the accessibility tree even when
    /// iOS keeps the keyboard off screen, so "on screen" is asked of a key
    /// (the space bar, which the keyboard these tests expect has on every
    /// plane) and not of the keyboard.
    private var softwareKeysAreOnScreen: Bool {
        let key = softwareKeyboard.keys["space"]
        return key.exists && key.isHittable
    }

    /// The slower question, asked once before a test is skipped: can any
    /// key at all be tapped? A keyboard that is on screen but is not the
    /// one these tests expect (one with no space bar, say) must count as on
    /// screen, so that the test fails on it instead of being skipped. Keys
    /// with no size are the layout's padding and are passed over.
    private var anySoftwareKeyIsOnScreen: Bool {
        softwareKeyboard.keys.allElementsBoundByIndex.contains { !$0.frame.isEmpty && $0.isHittable }
    }

    /// A software keyboard test taps software keys or fails. It never goes
    /// on by another way in.
    private func requireSoftwareKeys(file: StaticString, line: UInt) throws {
        guard softwareKeysAreOnScreen else {
            XCTFail("The software keyboard's keys left the screen during a test that taps them.", file: file, line: line)
            throw Failure(description: "the software keys are no longer on screen")
        }
    }

    /// Waits for the keyboard and its accessory row to have gone.
    func assertKeyboardIsHidden(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(accessoryKey("command").waitForNonExistence(timeout: 5), "the accessory row has gone", file: file, line: line)
        XCTAssertTrue(softwareKeyboard.waitForNonExistence(timeout: 5), "the keyboard has gone", file: file, line: line)
    }

    /// Enters `text` the way `entry` says, and only that way.
    func enterText(_ text: String, _ entry: TextEntry, file: StaticString = #filePath, line: UInt = #line) throws {
        switch entry {
        case .softwareKeys:
            try requireSoftwareKeys(file: file, line: line)
            try XCTContext.runActivity(named: "Tap the software keyboard keys for \"\(text)\"") { _ in
                for character in text {
                    try tapSoftwareKey(character, file: file, line: line)
                }
            }
        case .typeText:
            XCTContext.runActivity(named: "typeText \"\(text)\"") { _ in app.typeText(text) }
        }
    }

    func pressReturn(_ entry: TextEntry, file: StaticString = #filePath, line: UInt = #line) throws {
        switch entry {
        case .softwareKeys:
            try requireSoftwareKeys(file: file, line: line)
            softwareKeyboard.buttons["Return"].tap()
        case .typeText:
            app.typeText("\n")
        }
    }

    func pressBackspace(_ entry: TextEntry, file: StaticString = #filePath, line: UInt = #line) throws {
        switch entry {
        case .softwareKeys:
            try requireSoftwareKeys(file: file, line: line)
            softwareKeyboard.keys["delete"].tap()
        case .typeText:
            app.typeText(XCUIKeyboardKey.delete.rawValue)
        }
    }

    /// One key of the software keyboard. Shift is tapped for a capital and
    /// the "more" key to change between the letters and the numbers planes.
    private func tapSoftwareKey(_ character: Character, file: StaticString, line: UInt) throws {
        let keyboard = softwareKeyboard
        if character == " " {
            keyboard.keys["space"].tap()
            return
        }
        let name = String(character)
        if keyboard.keys[name].exists {
            keyboard.keys[name].tap()
            return
        }
        if character.isLetter {
            // Not showing: either the numbers plane is up, or the letter is
            // in the other case.
            if !keyboard.keys["q"].exists && !keyboard.keys["Q"].exists { keyboard.keys["more"].tap() }
            if !keyboard.keys[name].waitForExistence(timeout: 1) { keyboard.buttons["shift"].tap() }
        } else {
            keyboard.keys["more"].tap()
        }
        guard keyboard.keys[name].waitForExistence(timeout: 3) else {
            XCTFail("The software keyboard has no key for \"\(name)\".", file: file, line: line)
            throw Failure(description: "no key for \(name)")
        }
        keyboard.keys[name].tap()
    }

    /// Every key and button that went down came up again, at both layers,
    /// and nothing came up that had not gone down.
    func assertNothingHeld(in record: OfflineRecord, file: StaticString = #filePath, line: UInt = #line) throws {
        let library = record.libraryEvents.heldAtEnd()
        XCTAssertEqual(library.keys, [], "keys left down at the library", file: file, line: line)
        XCTAssertEqual(library.buttons, 0, "buttons left down at the library", file: file, line: line)
        XCTAssertEqual(library.unmatchedReleases, [], "key-ups with no key-down at the library", file: file, line: line)
        XCTAssertEqual(library.repeatedPresses, [], "key-downs of a key already down at the library", file: file, line: line)
        let app = record.appEvents.heldAtEnd()
        XCTAssertEqual(app.keys, [], "keys left down in MiniBeach's events", file: file, line: line)
        XCTAssertEqual(app.buttons, 0, "buttons left down in MiniBeach's events", file: file, line: line)
        XCTAssertEqual(app.unmatchedReleases, [], "key-ups with no key-down in MiniBeach's events", file: file, line: line)
    }

    /// After a deliberate wait, no event has been added at either layer.
    func assertNothingFollows(_ record: OfflineRecord, quiet: TimeInterval = 1,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let later = try recordAfterQuiet(quiet)
        XCTAssertEqual(later.appEvents.count, record.appEvents.count, "more of MiniBeach's events followed: \(later.appEvents(since: record))",
                       file: file, line: line)
        XCTAssertEqual(later.libraryEvents.count, record.libraryEvents.count,
                       "more library events followed: \(later.libraryEvents(since: record))", file: file, line: line)
    }
}
