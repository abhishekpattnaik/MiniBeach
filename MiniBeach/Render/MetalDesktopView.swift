import UIKit

/// The native rendering surface for the live desktop: a `CAMetalLayer`
/// driven by a display link that runs only while there is something to draw.
final class MetalDesktopView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    private let renderer = DesktopRenderer()
    private let signal: FrameSignal
    private let viewport: () -> ViewportTransform
    private var displayLink: CADisplayLink?
    private var needsFrame = false
    private var idleTicks = 0

    /// Where pictures arrive from. A new attempt brings a new mailbox;
    /// until it has a picture the renderer keeps the previous one (dimmed).
    var mailbox: FrameMailbox? { didSet { setNeedsFrame() } }
    /// False whenever the session is not live. A stale frame is drawn
    /// darker so it cannot be mistaken for the current desktop.
    var isLive = false { didSet { if isLive != oldValue { setNeedsFrame() } } }
    /// Rendering stops completely while the app is in the background.
    var isSuspended = false {
        didSet {
            if isSuspended { displayLink?.isPaused = true } else { setNeedsFrame() }
        }
    }

    init(signal: FrameSignal, viewport: @escaping () -> ViewportTransform) {
        self.signal = signal
        self.viewport = viewport
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = UIColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1)
        metalLayer.device = renderer?.metalDevice
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        // Present as soon as the frame is ready instead of waiting to be
        // synchronised with a Core Animation transaction.
        metalLayer.presentsWithTransaction = false

        // The engine's decode thread raises this at most once per pending
        // frame; it lands on the main queue.
        signal.setHandler { [weak self] in
            MainActor.assumeIsolated { self?.setNeedsFrame() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        guard let window else { return }
        metalLayer.contentsScale = window.screen.scale
        let link = CADisplayLink(target: self, selector: #selector(tick))
        // Up to the display's maximum (120 Hz on ProMotion) while content is
        // changing; the system may grant less.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
        setNeedsFrame()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? metalLayer.contentsScale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        setNeedsFrame()
    }

    /// Requests one frame. Safe to call as often as needed: frames are
    /// paced by the display link, at most one per display refresh.
    func setNeedsFrame() {
        needsFrame = true
        idleTicks = 0
        if !isSuspended { displayLink?.isPaused = false }
    }

    @objc private func tick() {
        guard !isSuspended, bounds.width > 0, bounds.height > 0 else {
            displayLink?.isPaused = true
            return
        }
        guard needsFrame else {
            // Nothing changed: after a short grace period stop the display
            // link entirely, so a still desktop costs no CPU or GPU.
            idleTicks += 1
            if idleTicks > 2 { displayLink?.isPaused = true }
            return
        }
        guard let renderer else { return }
        if renderer.render(mailbox: mailbox, into: metalLayer, frame: currentFrame(), signal: signal) {
            needsFrame = false
        } else {
            // Previous frame still in flight. Keep the flag; the newest
            // state is drawn on a later tick and this presentation is
            // skipped rather than queued.
            Diagnostics.shared.add(.presentsSkipped)
        }
    }

    /// Converts the desktop's frame from view points to clip space.
    private func currentFrame() -> DesktopRenderer.Frame {
        let transform = viewport()
        let frame = transform.isValid ? transform.desktopFrameInView : .zero
        let width = max(bounds.width, 1), height = max(bounds.height, 1)
        let devicePixelsPerMacPixel = transform.scale * metalLayer.contentsScale
        return DesktopRenderer.Frame(
            left: Float(frame.minX / width * 2 - 1),
            top: Float(1 - frame.minY / height * 2),
            right: Float(frame.maxX / width * 2 - 1),
            bottom: Float(1 - frame.maxY / height * 2),
            magnified: devicePixelsPerMacPixel >= 2,
            brightness: isLive ? 1 : 0.4)
    }
}
