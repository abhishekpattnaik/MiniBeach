import CoreGraphics

/// The remote pointer position driven like a laptop trackpad: finger movement
/// is a delta, not a destination, so the finger never has to cover the target.
///
/// The pointer is clamped to the desktop, and each new glide continues from
/// where the pointer already is. Any point on the Mac is therefore reachable
/// with repeated short glides, however small the phone surface is.
struct RelativePointer: Equatable, Sendable {
    /// Position in framebuffer pixels (fractional, so slow movement adds up).
    private(set) var position: CGPoint
    private(set) var framebufferSize: CGSize

    init(framebufferSize: CGSize) {
        self.framebufferSize = framebufferSize
        self.position = CGPoint(x: framebufferSize.width / 2, y: framebufferSize.height / 2)
    }

    var pixel: (x: Int, y: Int) {
        (Int(position.x.rounded(.down)), Int(position.y.rounded(.down)))
    }

    /// Applies a finger movement.
    ///
    /// - Parameters:
    ///   - translation: finger movement in view points since the last call.
    ///   - pointsPerPixel: the current viewport scale. Dividing by it makes
    ///     the pointer travel the same on-screen distance as the finger, so
    ///     zooming in automatically gives finer control.
    ///   - speed: finger speed in points per second, used for acceleration.
    mutating func move(byViewTranslation translation: CGSize, pointsPerPixel: CGFloat, speed: CGFloat) {
        guard pointsPerPixel > 0 else { return }
        let gain = Self.gain(forSpeed: speed) / pointsPerPixel
        position.x += translation.width * gain
        position.y += translation.height * gain
        clamp()
    }

    mutating func set(_ point: CGPoint) {
        position = point
        clamp()
    }

    /// Keeps the pointer at the same relative place when the Mac changes
    /// resolution.
    mutating func setFramebufferSize(_ size: CGSize) {
        guard size != framebufferSize else { return }
        if framebufferSize.width > 0, framebufferSize.height > 0 {
            position = CGPoint(x: position.x / framebufferSize.width * size.width,
                               y: position.y / framebufferSize.height * size.height)
        } else {
            // The first size the Mac reports: start in the middle of the
            // desktop, where the pointer is easy to find.
            position = CGPoint(x: size.width / 2, y: size.height / 2)
        }
        framebufferSize = size
        clamp()
    }

    /// Slow movement is 1:1 with the finger for precision. Fast movement is
    /// amplified up to 3x so a flick crosses the desktop.
    static func gain(forSpeed speed: CGFloat) -> CGFloat {
        let slow: CGFloat = 150    // points per second
        let fast: CGFloat = 1500
        guard speed.isFinite, speed > slow else { return 1 }
        let t = min((speed - slow) / (fast - slow), 1)
        return 1 + 2 * t
    }

    private mutating func clamp() {
        // The last valid pixel is size - 1; a position equal to the size
        // would be outside the framebuffer.
        position.x = min(max(position.x, 0), max(framebufferSize.width - 1, 0))
        position.y = min(max(position.y, 0), max(framebufferSize.height - 1, 0))
    }
}
