import XCTest

/// Touches on the desktop surface, in trackpad mode, and the pointer events
/// that come out at MiniBeach's own layer and at the library boundary.
///
/// The surface is a relative trackpad (`TrackpadGestureView`,
/// `RelativePointer`): where a finger lands does not matter, only how far it
/// moves. The pointer starts in the middle of the desktop.
final class PointerInputUITests: OfflineUITestCase {
    // MARK: Tap

    /// "A tap clicks" (`TrackpadGestureView`): one press and one release of
    /// the primary button at the pointer's position, in that order. Before
    /// the first one the Mac is told where the pointer is
    /// (`InputController.syncPointerPosition`).
    func testTapIsOnePressAndOneReleaseAtThePointerPosition() throws {
        try goLiveInTrackpadMode()
        let desktop = try desktop()
        let centre = desktop.centre
        let start = try readRecord()

        surfacePoint(dx: -90, dy: -120).tap()
        let first = try waitForRecord("the first click") { $0.libraryEvents(since: start).count >= 3 }
        XCTAssertEqual(first.appEvents(since: start).map(AppExpectation.init), [
            .pointerMove(x: centre.x, y: centre.y, buttons: Expected.AppButton.none),
            .buttonChange(x: centre.x, y: centre.y, buttons: Expected.AppButton.primary),
            .buttonChange(x: centre.x, y: centre.y, buttons: Expected.AppButton.none),
        ])
        XCTAssertEqual(first.libraryEvents(since: start).map(LibraryExpectation.init), [
            .pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.none),
            .pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.primary),
            .pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.none),
        ])

        // A second tap somewhere else on the surface clicks at the same
        // place on the desktop: the pointer has not moved. Nothing but the
        // press and the release is sent for it.
        surfacePoint(dx: 110, dy: 140).tap()
        let second = try waitForRecord("the second click") { $0.libraryEvents(since: first).count >= 2 }
        XCTAssertEqual(second.appEvents(since: first).map(AppExpectation.init), [
            .buttonChange(x: centre.x, y: centre.y, buttons: Expected.AppButton.primary),
            .buttonChange(x: centre.x, y: centre.y, buttons: Expected.AppButton.none),
        ])
        XCTAssertEqual(second.libraryEvents(since: first).map(LibraryExpectation.init), [
            .pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.primary),
            .pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.none),
        ])

        // Nothing more follows a tap.
        let settled = try recordAfterQuiet(1)
        XCTAssertEqual(settled.appEvents.count, second.appEvents.count)
        XCTAssertEqual(settled.libraryEvents.count, second.libraryEvents.count)
        XCTAssertEqual(settled.libraryEvents.heldAtEnd().buttons, 0)
        XCTAssertTrue(settled.libraryEvents.allSatisfy { $0.display == 1 && $0.layoutGeneration == 1 },
                      "every pointer event is aimed at the stand-in's one display and its current layout")
    }

    /// "A two-finger tap is a right-click" (`TrackpadGestureView`): one
    /// press and one release of the secondary button. The secondary button
    /// is bit 2 in MiniBeach's numbering and bit 1 in the library's
    /// (`MarionetteInputMapper.buttons`).
    func testTwoFingerTapIsOneSecondaryClick() throws {
        try goLiveInTrackpadMode()
        let centre = try desktop().centre
        var last = try readRecord()

        // Three in a row: the first also tells the Mac where the pointer is.
        for attempt in 1...3 {
            surface.twoFingerTap()
            let expected = attempt == 1 ? 3 : 2
            let record = try waitForRecord("two-finger tap \(attempt)") { $0.libraryEvents(since: last).count >= expected }
            var app: [AppExpectation] = [
                .buttonChange(x: centre.x, y: centre.y, buttons: Expected.AppButton.secondary),
                .buttonChange(x: centre.x, y: centre.y, buttons: Expected.AppButton.none),
            ]
            var library: [LibraryExpectation] = [
                .pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.secondary),
                .pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.none),
            ]
            if attempt == 1 {
                app.insert(.pointerMove(x: centre.x, y: centre.y, buttons: Expected.AppButton.none), at: 0)
                library.insert(.pointer(x: Double(centre.x), y: Double(centre.y), buttons: Expected.LibraryButton.none), at: 0)
            }
            XCTAssertEqual(record.appEvents(since: last).map(AppExpectation.init), app, "two-finger tap \(attempt)")
            XCTAssertEqual(record.libraryEvents(since: last).map(LibraryExpectation.init), library, "two-finger tap \(attempt)")
            last = record
        }

        let settled = try recordAfterQuiet(1)
        XCTAssertEqual(settled.appEvents.count, last.appEvents.count, "no scroll, zoom or primary click came with them")
        XCTAssertEqual(settled.libraryEvents.count, last.libraryEvents.count)
    }

    // MARK: Glide

    /// "One finger: glide (pointer) in trackpad mode": moving a finger
    /// without first holding it still moves the pointer and presses nothing.
    func testGlideMovesThePointerWithNoButton() throws {
        try goLiveInTrackpadMode()
        let desktop = try desktop()
        let centre = desktop.centre
        let start = try readRecord()

        // Up and to the left, slower than the 150 points per second above
        // which `RelativePointer.gain` starts to amplify.
        let dx = -80.0, dy = -50.0
        surfacePoint(dx: 40, dy: 25).press(forDuration: 0.05, thenDragTo: surfacePoint(dx: 40 + dx, dy: 25 + dy),
                                           withVelocity: XCUIGestureVelocity(100), thenHoldForDuration: 0.2)

        let record = try waitForRecord("the glide to reach the library") { record in
            guard let app = record.appEvents(since: start).last, let library = record.libraryEvents(since: start).last
            else { return false }
            return library.x == app.x.map(Double.init) && library.y == app.y.map(Double.init)
        }
        let app = record.appEvents(since: start)
        let library = record.libraryEvents(since: start)

        // MiniBeach's layer: moves only, no button, each no further right
        // or down than the one before.
        XCTAssertGreaterThanOrEqual(app.count, 2)
        XCTAssertTrue(app.allSatisfy { $0.kind == "pointerMove" && $0.buttons == Expected.AppButton.none },
                      "a glide is pointer moves with no button: \(app)")
        assertHeadsUpAndLeft(app.map { (Double($0.x ?? -1), Double($0.y ?? -1)) }, from: centre, in: desktop)

        // The library boundary: the same, after the queue merged moves the
        // sender had not yet taken.
        XCTAssertGreaterThanOrEqual(library.count, 1)
        XCTAssertLessThanOrEqual(library.count, app.count)
        XCTAssertTrue(library.allSatisfy { $0.kind == "pointer" && $0.buttons == Expected.LibraryButton.none },
                      "a glide is pointer events with no button: \(library)")
        assertHeadsUpAndLeft(library.map { ($0.x ?? -1, $0.y ?? -1) }, from: centre, in: desktop)

        // Where it ends. A pan is recognised only after the finger has
        // moved a few points, and that first stretch may not be reported;
        // the gain is 1 at this speed and never above 3
        // (`RelativePointer.gain`). So the pointer has travelled at least
        // the finger's distance less 15 points, and at most three times it.
        let last = try XCTUnwrap(app.last)
        let travelledX = Double(centre.x - (last.x ?? centre.x)), travelledY = Double(centre.y - (last.y ?? centre.y))
        XCTAssertGreaterThanOrEqual(travelledX, (abs(dx) - 15) / desktop.pointsPerPixel - 1)
        XCTAssertLessThanOrEqual(travelledX, 3 * abs(dx) / desktop.pointsPerPixel + 1)
        XCTAssertGreaterThanOrEqual(travelledY, (abs(dy) - 15) / desktop.pointsPerPixel - 1)
        XCTAssertLessThanOrEqual(travelledY, 3 * abs(dy) / desktop.pointsPerPixel + 1)

        let settled = try recordAfterQuiet(1)
        XCTAssertEqual(settled.appEvents.count, record.appEvents.count, "lifting the finger sends nothing")
        XCTAssertEqual(settled.libraryEvents.count, record.libraryEvents.count)
    }

    private func assertHeadsUpAndLeft(_ positions: [(Double, Double)], from centre: (x: Int, y: Int), in desktop: Desktop,
                                      file: StaticString = #filePath, line: UInt = #line) {
        var previous = (Double(centre.x), Double(centre.y))
        for position in positions {
            XCTAssertTrue(desktop.contains(x: position.0, y: position.1), "\(position) is outside the desktop", file: file, line: line)
            XCTAssertLessThanOrEqual(position.0, previous.0, "moved right in \(positions)", file: file, line: line)
            XCTAssertLessThanOrEqual(position.1, previous.1, "moved down in \(positions)", file: file, line: line)
            previous = position
        }
        XCTAssertLessThan(previous.0, Double(centre.x), file: file, line: line)
        XCTAssertLessThan(previous.1, Double(centre.y), file: file, line: line)
    }

    // MARK: Drag

    /// "Press and hold presses the primary button; moving drags; lifting
    /// releases" (`TrackpadGestureView.handleHold`). "Drags are precise
    /// work: no acceleration", so the pointer travels the finger's distance
    /// divided by the view's points per pixel.
    func testPressHoldAndMoveDragsWithThePrimaryButtonDown() throws {
        try goLiveInTrackpadMode()
        let desktop = try desktop()
        let start = try readRecord()

        // Down and to the right.
        let dx = 100.0, dy = 60.0
        surfacePoint(dx: -60, dy: -30).press(forDuration: 0.8, thenDragTo: surfacePoint(dx: -60 + dx, dy: -30 + dy))

        let record = try waitForRecord("the drag to be released at the library") { record in
            let library = record.libraryEvents(since: start)
            return library.count >= 3 && library.last?.buttons == Expected.LibraryButton.none
                && record.appEvents(since: start).last?.kind == "buttonChange"
                && library.last?.x == record.appEvents(since: start).last?.x.map(Double.init)
        }
        let app = record.appEvents(since: start)
        let library = record.libraryEvents(since: start)

        let expectedEnd = (x: Double(desktop.centre.x) + dx / desktop.pointsPerPixel,
                           y: Double(desktop.centre.y) + dy / desktop.pointsPerPixel)
        // One point of finger position either way, and one pixel for the
        // rounding down to a whole pixel (`RelativePointer.pixel`).
        let tolerance = (1 / desktop.pointsPerPixel).rounded(.up) + 1

        // MiniBeach's layer.
        XCTAssertTrue(app.allSatisfy { $0.kind == "pointerMove" || $0.kind == "buttonChange" }, "\(app)")
        let appEnd = try assertDrag(
            app.map { DragStep(x: Double($0.x ?? -1), y: Double($0.y ?? -1), primaryDown: $0.buttons == Expected.AppButton.primary,
                               noButtons: $0.buttons == Expected.AppButton.none, isButtonChange: $0.kind == "buttonChange") },
            layer: "MiniBeach's events", desktop: desktop, expectedEnd: expectedEnd, tolerance: tolerance)
        XCTAssertEqual(app.heldAtEnd().buttons, 0)

        // The library boundary. Moves may have been merged on the way, so
        // the count is not compared; the order and the positions are.
        XCTAssertTrue(library.allSatisfy { $0.kind == "pointer" }, "\(library)")
        let libraryEnd = try assertDrag(
            library.map { DragStep(x: $0.x ?? -1, y: $0.y ?? -1, primaryDown: $0.buttons == Expected.LibraryButton.primary,
                                   noButtons: $0.buttons == Expected.LibraryButton.none, isButtonChange: nil) },
            layer: "the library's events", desktop: desktop, expectedEnd: expectedEnd, tolerance: tolerance)
        XCTAssertEqual(library.heldAtEnd().buttons, 0, "no button is left down")
        XCTAssertLessThanOrEqual(library.count, app.count)
        XCTAssertEqual(libraryEnd.x, appEnd.x, "both layers release at the same pixel")
        XCTAssertEqual(libraryEnd.y, appEnd.y)

        let settled = try recordAfterQuiet(1)
        XCTAssertEqual(settled.appEvents.count, record.appEvents.count, "nothing follows the release")
        XCTAssertEqual(settled.libraryEvents.count, record.libraryEvents.count)
    }
}

/// One pointer event of either layer, reduced to what a drag is made of.
struct DragStep {
    let x: Double
    let y: Double
    let primaryDown: Bool
    let noButtons: Bool
    /// MiniBeach's layer tells a move from a press or release; nil for the
    /// library's, which has one kind of pointer event.
    let isButtonChange: Bool?
}

extension OfflineUITestCase {
    /// Checks that `steps` are one drag down and to the right:
    ///
    /// 1. first, at most one event with no button, at the pointer's start;
    /// 2. the primary button going down at the start;
    /// 3. one or more moves with it still down, none going back up or left,
    ///    all inside the desktop;
    /// 4. the button released, where the last move ended, within
    ///    `tolerance` pixels of `expectedEnd` (not checked for a drag that
    ///    was cut short, which ends wherever the finger had got to);
    /// 5. nothing after that.
    ///
    /// Returns where the drag ended.
    @discardableResult
    func assertDrag(_ steps: [DragStep], layer: String, desktop: Desktop, expectedEnd: (x: Double, y: Double),
                    tolerance: Double, checksWhereItEnds: Bool = true,
                    file: StaticString = #filePath, line: UInt = #line) throws -> (x: Double, y: Double) {
        let centre = (x: Double(desktop.centre.x), y: Double(desktop.centre.y))
        let description = steps.map { "(\($0.x),\($0.y) \($0.primaryDown ? "down" : $0.noButtons ? "up" : "other"))" }.joined(separator: " ")
        let press = try XCTUnwrap(steps.firstIndex { $0.primaryDown }, "\(layer): the primary button never went down: \(description)",
                                  file: file, line: line)

        // 1.
        XCTAssertLessThanOrEqual(press, 1, "\(layer): more than one event before the press: \(description)", file: file, line: line)
        for step in steps[..<press] {
            XCTAssertTrue(step.noButtons && step.x == centre.x && step.y == centre.y && step.isButtonChange != true,
                          "\(layer): before the press the pointer is only placed at its start: \(description)", file: file, line: line)
        }
        // 2.
        XCTAssertTrue(steps[press].x == centre.x && steps[press].y == centre.y && steps[press].isButtonChange != false,
                      "\(layer): the press is at the pointer's start: \(description)", file: file, line: line)

        // 3.
        let release = try XCTUnwrap(steps.lastIndex { !$0.primaryDown }, "\(layer): never released: \(description)", file: file, line: line)
        guard release > press else {
            XCTFail("\(layer): the release comes after the press: \(description)", file: file, line: line)
            throw Failure(description: "no release after the press")
        }
        let moves = Array(steps[(press + 1)..<release])
        XCTAssertGreaterThanOrEqual(moves.count, 1, "\(layer): no move with the button down: \(description)", file: file, line: line)
        var previous = (centre.x, centre.y)
        for move in moves {
            XCTAssertTrue(move.primaryDown && move.isButtonChange != true,
                          "\(layer): a move in a drag keeps the button down: \(description)", file: file, line: line)
            XCTAssertTrue(desktop.contains(x: move.x, y: move.y), "\(layer): outside the desktop: \(description)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(move.x, previous.0, "\(layer): moved left: \(description)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(move.y, previous.1, "\(layer): moved up: \(description)", file: file, line: line)
            previous = (move.x, move.y)
        }
        XCTAssertGreaterThan(previous.0, centre.x, "\(layer): the drag went right: \(description)", file: file, line: line)
        XCTAssertGreaterThan(previous.1, centre.y, "\(layer): the drag went down: \(description)", file: file, line: line)

        // 4. and 5.
        let last = steps[release]
        XCTAssertEqual(release, steps.count - 1, "\(layer): something follows the release: \(description)", file: file, line: line)
        XCTAssertTrue(last.noButtons && last.isButtonChange != false, "\(layer): ends with every button up: \(description)", file: file, line: line)
        XCTAssertTrue(last.x == previous.0 && last.y == previous.1,
                      "\(layer): the release is where the last move ended: \(description)", file: file, line: line)
        XCTAssertTrue(desktop.contains(x: last.x, y: last.y), file: file, line: line)
        if checksWhereItEnds {
            XCTAssertEqual(last.x, expectedEnd.x, accuracy: tolerance, "\(layer): end x: \(description)", file: file, line: line)
            XCTAssertEqual(last.y, expectedEnd.y, accuracy: tolerance, "\(layer): end y: \(description)", file: file, line: line)
        }
        return (last.x, last.y)
    }
}
