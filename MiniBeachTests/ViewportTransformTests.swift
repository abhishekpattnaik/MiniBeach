import CoreGraphics
import Testing
@testable import MiniBeach

/// Coordinate mapping between iPhone view points and Mac framebuffer pixels.
struct ViewportTransformTests {
    static let desktop = CGSize(width: 3840, height: 2160)     // 4K, 16:9
    static let portrait = CGSize(width: 440, height: 800)
    static let landscape = CGSize(width: 880, height: 400)

    private func expectClose(_ a: CGPoint, _ b: CGPoint, tolerance: CGFloat = 0.001,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(abs(a.x - b.x) < tolerance && abs(a.y - b.y) < tolerance,
                "\(a) is not close to \(b)", sourceLocation: sourceLocation)
    }

    @Test func fitInPortraitLetterboxesTopAndBottom() {
        let t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        #expect(abs(t.fitScale - 440.0 / 3840.0) < 1e-9)
        let frame = t.desktopFrameInView
        #expect(abs(frame.width - 440) < 0.001)
        #expect(abs(frame.height - 247.5) < 0.001)
        #expect(abs(frame.minX) < 0.001)
        #expect(abs(frame.minY - (800 - 247.5) / 2) < 0.001)
    }

    @Test func fitInLandscapeLetterboxesLeftAndRight() {
        let t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.landscape)
        let frame = t.desktopFrameInView
        #expect(abs(frame.height - 400) < 0.001)
        #expect(abs(frame.minY) < 0.001)
        #expect(abs(frame.minX - (880 - 400.0 * 16 / 9) / 2) < 0.001)
    }

    @Test func touchInLetterboxBarIsNotOnTheDesktop() {
        let t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        #expect(t.framebufferPixel(forViewPoint: CGPoint(x: 220, y: 50)) == nil)
        #expect(t.framebufferPixel(forViewPoint: CGPoint(x: 220, y: 780)) == nil)
        let middle = t.framebufferPixel(forViewPoint: CGPoint(x: 220, y: 400))
        #expect(middle?.x == 1920 && middle?.y == 1080)
    }

    @Test func cornersMapToFramebufferCorners() {
        let t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        let frame = t.desktopFrameInView
        expectClose(t.framebufferPoint(forViewPoint: frame.origin), .zero)
        expectClose(t.framebufferPoint(forViewPoint: CGPoint(x: frame.maxX, y: frame.maxY)),
                    CGPoint(x: 3840, y: 2160))
        // The last addressable pixel is size - 1, never size.
        let last = t.framebufferPixel(forViewPoint: CGPoint(x: frame.maxX - 0.01, y: frame.maxY - 0.01))
        #expect(last?.x == 3839 && last?.y == 2159)
        #expect(t.framebufferPixel(forViewPoint: CGPoint(x: frame.maxX, y: frame.maxY)) == nil)
    }

    @Test func pinchKeepsThePointUnderTheFingersFixed() {
        // Landscape, zoomed far enough that the desktop overflows the view on
        // both axes, so neither axis is pinned by letterboxing.
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.landscape)
        let anchor = CGPoint(x: 500, y: 180)
        let before = t.framebufferPoint(forViewPoint: anchor)
        t.zoom(by: 3, around: anchor)
        #expect(abs(t.zoom - 3) < 1e-9)
        expectClose(t.framebufferPoint(forViewPoint: anchor), before)
        // Round trip through the zoomed transform.
        expectClose(t.viewPoint(forFramebufferPoint: before), anchor)
    }

    @Test func pinchOnALetterboxedAxisKeepsTheDesktopCentredOnThatAxis() {
        // Portrait at 3x: the desktop is wider than the view but still
        // shorter than it. Horizontally the anchor stays fixed; vertically
        // the desktop stays centred instead of drifting into a bar.
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        let anchor = CGPoint(x: 300, y: 360)
        let before = t.framebufferPoint(forViewPoint: anchor)
        t.zoom(by: 3, around: anchor)
        #expect(abs(t.framebufferPoint(forViewPoint: anchor).x - before.x) < 0.001)
        #expect(abs(t.desktopFrameInView.midY - 400) < 0.001)
    }

    @Test func zoomIsLimitedToFitAndToMaximum() {
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        t.zoom(by: 0.1, around: CGPoint(x: 220, y: 400))
        #expect(t.zoom == 1)
        t.zoom(by: 1000, around: CGPoint(x: 220, y: 400))
        #expect(abs(t.scale - ViewportTransform.maximumPointsPerPixel) < 1e-9)
    }

    @Test func panStopsAtTheDesktopEdges() {
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        t.zoom(by: 4, around: CGPoint(x: 220, y: 400))
        t.pan(byViewTranslation: CGSize(width: 100_000, height: 100_000))   // drag content far right/down
        let visible = t.visibleFramebufferRect
        #expect(abs(visible.minX) < 0.001)
        #expect(visible.minY >= -0.001)
        t.pan(byViewTranslation: CGSize(width: -100_000, height: -100_000))
        #expect(abs(t.visibleFramebufferRect.maxX - 3840) < 0.001)
        #expect(t.visibleFramebufferRect.maxY <= 2160.001)
    }

    @Test func rotationKeepsTheSameDesktopPointCentred() {
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        t.zoom(by: 5, around: CGPoint(x: 100, y: 350))
        t.pan(byViewTranslation: CGSize(width: -40, height: 10))
        let centreBefore = t.framebufferPoint(forViewPoint: CGPoint(x: 220, y: 400))
        let zoomBefore = t.zoom

        t.setViewSize(Self.landscape)

        #expect(t.zoom == zoomBefore)
        let centreAfter = t.framebufferPoint(forViewPoint: CGPoint(x: 440, y: 200))
        // The landscape window is wider, so the centre may be nudged by edge
        // clamping, but a point well inside the desktop must stay centred.
        expectClose(centreAfter, centreBefore, tolerance: 0.01)
        // Mapping still round-trips after the rotation.
        let probe = CGPoint(x: 612, y: 133)
        expectClose(t.viewPoint(forFramebufferPoint: t.framebufferPoint(forViewPoint: probe)), probe)
    }

    @Test func rotationWhileFittedStaysFitted() {
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        t.setViewSize(Self.landscape)
        #expect(t.isFitted)
        let frame = t.desktopFrameInView
        #expect(abs(frame.midX - 440) < 0.001 && abs(frame.midY - 200) < 0.001)
        #expect(abs(frame.height - 400) < 0.001)
    }

    @Test func zoomThenRotateThenTapHitsTheIntendedPixel() {
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        t.zoom(by: 6, around: CGPoint(x: 220, y: 400))
        t.setViewSize(Self.landscape)
        let target = CGPoint(x: 1900.5, y: 1100.5)                    // a pixel centre
        let tap = t.viewPoint(forFramebufferPoint: target)
        let hit = t.framebufferPixel(forViewPoint: tap)
        #expect(hit?.x == 1900 && hit?.y == 1100)
    }

    @Test func resolutionChangeKeepsTheSameRegionInView() {
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.landscape)
        t.zoom(by: 3, around: CGPoint(x: 700, y: 300))
        let relative = CGPoint(x: t.center.x / 3840, y: t.center.y / 2160)
        t.setFramebufferSize(CGSize(width: 1920, height: 1080))
        expectClose(CGPoint(x: t.center.x / 1920, y: t.center.y / 1080), relative, tolerance: 1e-6)
        let visible = t.visibleFramebufferRect
        #expect(visible.minX >= -0.001 && visible.maxX <= 1920.001)
        #expect(visible.minY >= -0.001 && visible.maxY <= 1080.001)
    }

    @Test func revealScrollsJustEnoughToShowThePointer() {
        var t = ViewportTransform(framebufferSize: Self.desktop, viewSize: Self.portrait)
        t.zoom(by: 6, around: CGPoint(x: 220, y: 400))
        let target = CGPoint(x: 3800, y: 2100)
        #expect(!t.visibleFramebufferRect.contains(target))
        t.reveal(framebufferPoint: target)
        #expect(t.visibleFramebufferRect.contains(target))
        // Already visible: revealing again must not move the view.
        let settled = t
        t.reveal(framebufferPoint: target)
        #expect(t == settled)
    }

    @Test func relativePointerIsClampedToTheLastPixel() {
        var pointer = RelativePointer(framebufferSize: Self.desktop)
        pointer.move(byViewTranslation: CGSize(width: 1e6, height: 1e6), pointsPerPixel: 0.1, speed: 0)
        #expect(pointer.pixel.x == 3839 && pointer.pixel.y == 2159)
        pointer.move(byViewTranslation: CGSize(width: -1e7, height: -1e7), pointsPerPixel: 0.1, speed: 0)
        #expect(pointer.pixel.x == 0 && pointer.pixel.y == 0)
    }

    @Test func relativePointerTravelsTheSameOnScreenDistanceAsTheFinger() {
        var pointer = RelativePointer(framebufferSize: Self.desktop)
        let start = pointer.position
        // At 0.25 pt per pixel, a slow 10 pt glide is 40 framebuffer pixels.
        pointer.move(byViewTranslation: CGSize(width: 10, height: 0), pointsPerPixel: 0.25, speed: 50)
        #expect(abs(pointer.position.x - start.x - 40) < 0.001)
    }
}
