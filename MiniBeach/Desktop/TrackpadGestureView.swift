import UIKit

/// The touch surface over the desktop. It owns every touch that lands on the
/// desktop area and decides which gesture it belongs to; toolbar buttons are
/// separate views above it, so a toolbar tap never reaches the Mac.
///
/// Ownership rules:
///
/// - One finger: glide (pointer) in trackpad mode, pan (viewport) in
///   view-only mode. A tap clicks. Press and hold, then move, drags.
/// - Two fingers: the first clear motion decides. Spreading or pinching
///   makes it a zoom; moving together makes it a scroll. Once decided, the
///   other interpretation is locked out until all fingers lift, so a pinch
///   can never scroll or click the Mac and a scroll can never zoom.
/// - A two-finger tap is a right-click only if neither of the above began.
///
/// In view-only mode no method that produces Mac input is called at all.
final class TrackpadGestureView: UIView, UIGestureRecognizerDelegate {
    private let input: InputController

    private enum TwoFingerOwner { case undecided, zoom, scroll }
    private var twoFingerOwner = TwoFingerOwner.undecided

    private lazy var glide = UIPanGestureRecognizer(target: self, action: #selector(handleGlide))
    private lazy var twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan))
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
    private lazy var secondaryTap = UITapGestureRecognizer(target: self, action: #selector(handleSecondaryTap))
    private lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold))

    private var lastHoldLocation = CGPoint.zero
    private var lastPinchScale: CGFloat = 1
    private var lastTwoFingerTranslation = CGPoint.zero
    /// Timestamp of the most recent touch event, for latency measurement.
    private var lastTouchTime: UInt64?
    private let dragFeedback = UIImpactFeedbackGenerator(style: .medium)

    init(input: InputController) {
        self.input = input
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        glide.maximumNumberOfTouches = 1
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        secondaryTap.numberOfTouchesRequired = 2
        hold.minimumPressDuration = 0.35
        hold.allowableMovement = 8

        for recognizer in [glide, twoFingerPan, pinch, tap, secondaryTap, hold] as [UIGestureRecognizer] {
            recognizer.delegate = self
            // Deliver touches to recognizers only; this view has no other
            // touch handling that could act on the same touch.
            recognizer.cancelsTouchesInView = true
            addGestureRecognizer(recognizer)
        }
        // A single tap is NOT made to wait for a double tap: every tap
        // clicks immediately, and two quick taps are two clicks, which the
        // Mac itself recognises as a double-click. This keeps the first
        // click responsive.
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Touch timing

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        noteTouchTime(event)
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        noteTouchTime(event)
        super.touchesMoved(touches, with: event)
    }

    private func noteTouchTime(_ event: UIEvent?) {
        guard let event else { return }
        lastTouchTime = Diagnostics.nanoseconds(fromSystemUptime: event.timestamp)
    }

    /// Recognizers see touches before the view does, so the timestamp is
    /// also captured here, which runs for every touch in every phase.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        noteTouchTime(event)
        return true
    }

    // MARK: Simultaneous recognition

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Only the two two-finger recognizers run together; `twoFingerOwner`
        // then gives the gesture to exactly one of them.
        (gestureRecognizer === pinch && other === twoFingerPan) || (gestureRecognizer === twoFingerPan && other === pinch)
    }

    // MARK: One finger

    @objc private func handleGlide(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .changed:
            let translation = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            let delta = CGSize(width: translation.x, height: translation.y)
            if input.mode == .viewOnly {
                input.panViewport(by: delta)
            } else {
                let velocity = recognizer.velocity(in: self)
                input.glide(by: delta, speed: hypot(velocity.x, velocity.y), touchTime: lastTouchTime)
            }
        case .cancelled, .failed:
            input.cancelGestures()
        default:
            break
        }
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        input.click(.primary, touchTime: lastTouchTime)
    }

    @objc private func handleSecondaryTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, twoFingerOwner == .undecided else { return }
        input.click(.secondary, touchTime: lastTouchTime)
    }

    /// Press and hold presses the primary button; moving drags; lifting
    /// releases. A cancelled hold releases too.
    @objc private func handleHold(_ recognizer: UILongPressGestureRecognizer) {
        let location = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            lastHoldLocation = location
            guard input.mode == .trackpad else { return }
            dragFeedback.impactOccurred()
            input.beginDrag(touchTime: lastTouchTime)
        case .changed:
            let delta = CGSize(width: location.x - lastHoldLocation.x, height: location.y - lastHoldLocation.y)
            lastHoldLocation = location
            if input.mode == .viewOnly {
                input.panViewport(by: delta)
            } else {
                // Drags are precise work: no acceleration.
                input.glide(by: delta, speed: 0, touchTime: lastTouchTime)
            }
        case .ended:
            input.endDrag()
        case .cancelled, .failed:
            input.cancelGestures()
        default:
            break
        }
    }

    // MARK: Two fingers

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            lastPinchScale = 1
        case .changed:
            if twoFingerOwner == .undecided, abs(recognizer.scale - 1) > 0.06 {
                twoFingerOwner = .zoom
                input.endScroll()
            }
            guard twoFingerOwner == .zoom, recognizer.numberOfTouches >= 2 else { return }
            let factor = recognizer.scale / lastPinchScale
            lastPinchScale = recognizer.scale
            // Zoom around the midpoint between the fingers.
            input.zoom(by: factor, around: recognizer.location(in: self))
        case .ended, .cancelled, .failed:
            releaseTwoFingerOwnershipIfIdle()
        default:
            break
        }
    }

    @objc private func handleTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            lastTwoFingerTranslation = .zero
        case .changed:
            let total = recognizer.translation(in: self)
            let delta = CGSize(width: total.x - lastTwoFingerTranslation.x, height: total.y - lastTwoFingerTranslation.y)
            lastTwoFingerTranslation = total
            if twoFingerOwner == .undecided, hypot(total.x, total.y) > 10, abs(pinch.scale - 1) <= 0.06 {
                twoFingerOwner = .scroll
            }
            switch twoFingerOwner {
            case .zoom:
                // While zooming, the midpoint drags the view with it.
                input.panViewport(by: delta)
            case .scroll:
                if input.mode == .viewOnly {
                    input.panViewport(by: delta)
                } else {
                    input.scroll(by: delta, touchTime: lastTouchTime)
                }
            case .undecided:
                break
            }
        case .ended, .cancelled, .failed:
            input.endScroll()
            releaseTwoFingerOwnershipIfIdle()
        default:
            break
        }
    }

    /// Ownership lasts until both two-finger recognizers have finished, so a
    /// gesture cannot switch meaning half way through.
    private func releaseTwoFingerOwnershipIfIdle() {
        let active: Set<UIGestureRecognizer.State> = [.began, .changed]
        if !active.contains(pinch.state) || !active.contains(twoFingerPan.state) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !active.contains(self.pinch.state), !active.contains(self.twoFingerPan.state) {
                    self.twoFingerOwner = .undecided
                }
            }
        }
    }

    /// Cancels in-flight gestures, for example when the mode changes or the
    /// connection stops being live.
    func cancelActiveGestures() {
        for recognizer in gestureRecognizers ?? [] where recognizer.isEnabled {
            recognizer.isEnabled = false
            recognizer.isEnabled = true
        }
        twoFingerOwner = .undecided
    }
}
