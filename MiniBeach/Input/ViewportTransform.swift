import CoreGraphics

/// Maps between three coordinate spaces:
///
/// - **Framebuffer pixels**: the Mac's desktop as the server sends it. On a
///   Retina or 4K display this is the full backing resolution (for example
///   3840 x 2160), not the Mac's point size.
/// - **View points**: the iPhone view that shows the desktop.
/// - The visible window between them, described by `zoom` and `center`.
///
/// State is deliberately stored as "which framebuffer point is in the middle
/// of the view" plus a zoom factor relative to Fit. Neither depends on the
/// view size, so a rotation or a keyboard appearing keeps the same part of
/// the desktop in view, and a Mac resolution change only needs the centre
/// rescaled.
///
/// Letterboxing falls out of the same maths: when the desktop is narrower
/// than the view on one axis, the centre is pinned to the middle of the
/// desktop on that axis, which leaves equal bars on both sides.
struct ViewportTransform: Equatable, Sendable {
    /// Desktop size in framebuffer pixels.
    private(set) var framebufferSize: CGSize
    /// Size of the area available to the desktop, in points.
    private(set) var viewSize: CGSize
    /// 1 means Fit. Larger values magnify.
    private(set) var zoom: CGFloat = 1
    /// The framebuffer point shown at the centre of the view.
    private(set) var center: CGPoint

    /// Most magnified scale allowed, in view points per framebuffer pixel.
    /// 1.5 pt per pixel is 4.5 device pixels per Mac pixel on a 3x iPhone,
    /// enough to read the smallest text without becoming a blur.
    static let maximumPointsPerPixel: CGFloat = 1.5

    init(framebufferSize: CGSize, viewSize: CGSize) {
        self.framebufferSize = framebufferSize
        self.viewSize = viewSize
        self.center = CGPoint(x: framebufferSize.width / 2, y: framebufferSize.height / 2)
    }

    var isValid: Bool {
        framebufferSize.width > 0 && framebufferSize.height > 0 && viewSize.width > 0 && viewSize.height > 0
    }

    /// Points per framebuffer pixel when the whole desktop is fitted.
    var fitScale: CGFloat {
        guard isValid else { return 1 }
        return min(viewSize.width / framebufferSize.width, viewSize.height / framebufferSize.height)
    }

    /// Points per framebuffer pixel right now.
    var scale: CGFloat { fitScale * zoom }

    var maximumZoom: CGFloat { max(1, Self.maximumPointsPerPixel / fitScale) }

    var isFitted: Bool { zoom <= 1.0001 }

    /// Where the desktop is drawn inside the view, in points. May extend
    /// beyond the view when zoomed in.
    var desktopFrameInView: CGRect {
        let origin = viewPoint(forFramebufferPoint: .zero)
        return CGRect(x: origin.x, y: origin.y,
                      width: framebufferSize.width * scale, height: framebufferSize.height * scale)
    }

    /// The part of the desktop currently visible, in framebuffer pixels.
    var visibleFramebufferRect: CGRect {
        let width = min(framebufferSize.width, viewSize.width / scale)
        let height = min(framebufferSize.height, viewSize.height / scale)
        return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }

    // MARK: Mapping

    func viewPoint(forFramebufferPoint point: CGPoint) -> CGPoint {
        CGPoint(x: viewSize.width / 2 + (point.x - center.x) * scale,
                y: viewSize.height / 2 + (point.y - center.y) * scale)
    }

    /// Unclamped: a point in a letterbox bar maps outside the desktop.
    func framebufferPoint(forViewPoint point: CGPoint) -> CGPoint {
        CGPoint(x: center.x + (point.x - viewSize.width / 2) / scale,
                y: center.y + (point.y - viewSize.height / 2) / scale)
    }

    /// The framebuffer pixel under a view point, or nil when the point is in
    /// a letterbox bar. Used so a touch beside the desktop is never turned
    /// into a click on its edge.
    func framebufferPixel(forViewPoint point: CGPoint) -> (x: Int, y: Int)? {
        let mapped = framebufferPoint(forViewPoint: point)
        guard mapped.x >= 0, mapped.y >= 0,
              mapped.x < framebufferSize.width, mapped.y < framebufferSize.height else { return nil }
        return (Int(mapped.x), Int(mapped.y))
    }

    // MARK: Changes

    mutating func fit() {
        zoom = 1
        clampCenter()
    }

    /// Multiplies the zoom by `factor`, keeping the desktop point under
    /// `anchor` (the midpoint between the fingers) exactly where it is.
    mutating func zoom(by factor: CGFloat, around anchor: CGPoint) {
        guard isValid, factor.isFinite, factor > 0 else { return }
        let pinned = framebufferPoint(forViewPoint: anchor)
        zoom = min(max(zoom * factor, 1), maximumZoom)
        // Solve viewPoint(forFramebufferPoint: pinned) == anchor for the new centre.
        center = CGPoint(x: pinned.x - (anchor.x - viewSize.width / 2) / scale,
                         y: pinned.y - (anchor.y - viewSize.height / 2) / scale)
        clampCenter()
    }

    /// Moves the desktop with the finger: a translation in view points.
    mutating func pan(byViewTranslation translation: CGSize) {
        guard isValid else { return }
        center.x -= translation.width / scale
        center.y -= translation.height / scale
        clampCenter()
    }

    /// Scrolls the viewport the minimum distance needed to bring a
    /// framebuffer point inside the visible area with some breathing room.
    /// This is what lets the relative trackpad reach the whole desktop while
    /// zoomed in: the view follows the remote pointer.
    mutating func reveal(framebufferPoint point: CGPoint, marginInPoints: CGFloat = 32) {
        guard isValid else { return }
        let visible = visibleFramebufferRect
        let margin = min(marginInPoints / scale, visible.width / 4, visible.height / 4)
        let safe = visible.insetBy(dx: margin, dy: margin)
        if point.x < safe.minX { center.x -= safe.minX - point.x }
        if point.x > safe.maxX { center.x += point.x - safe.maxX }
        if point.y < safe.minY { center.y -= safe.minY - point.y }
        if point.y > safe.maxY { center.y += point.y - safe.maxY }
        clampCenter()
    }

    /// Rotation, keyboard show or hide, or a toolbar change. The zoom factor
    /// is relative to Fit, so a fitted desktop stays fitted and a magnified
    /// one keeps the same centre.
    mutating func setViewSize(_ size: CGSize) {
        guard size != viewSize else { return }
        viewSize = size
        zoom = min(zoom, maximumZoom)
        clampCenter()
    }

    /// The Mac changed resolution. The centre is carried over proportionally
    /// so the same region of the desktop stays in view.
    mutating func setFramebufferSize(_ size: CGSize) {
        guard size != framebufferSize else { return }
        if framebufferSize.width > 0, framebufferSize.height > 0 {
            center = CGPoint(x: center.x / framebufferSize.width * size.width,
                             y: center.y / framebufferSize.height * size.height)
        } else {
            center = CGPoint(x: size.width / 2, y: size.height / 2)
        }
        framebufferSize = size
        zoom = min(zoom, maximumZoom)
        clampCenter()
    }

    /// Keeps the visible window inside the desktop. On an axis where the
    /// whole desktop fits, the centre is pinned to the middle (letterbox).
    private mutating func clampCenter() {
        guard isValid else { return }
        let halfWidth = viewSize.width / scale / 2
        let halfHeight = viewSize.height / scale / 2
        if halfWidth * 2 >= framebufferSize.width {
            center.x = framebufferSize.width / 2
        } else {
            center.x = min(max(center.x, halfWidth), framebufferSize.width - halfWidth)
        }
        if halfHeight * 2 >= framebufferSize.height {
            center.y = framebufferSize.height / 2
        } else {
            center.y = min(max(center.y, halfHeight), framebufferSize.height - halfHeight)
        }
    }
}
