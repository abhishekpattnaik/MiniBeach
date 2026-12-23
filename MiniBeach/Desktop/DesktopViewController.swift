import Observation
import SwiftUI
import UIKit

/// Lets the SwiftUI toolbar talk to the UIKit desktop without owning it.
@MainActor
@Observable
final class DesktopHandle {
    private(set) var isKeyboardVisible = false
    @ObservationIgnored fileprivate weak var controller: DesktopViewController?

    func toggleKeyboard() { controller?.setKeyboardVisible(!isKeyboardVisible) }
    func hideKeyboard() { controller?.setKeyboardVisible(false) }
    func setRenderingSuspended(_ suspended: Bool) { controller?.setRenderingSuspended(suspended) }

    fileprivate func keyboardChanged(_ visible: Bool) { isKeyboardVisible = visible }
}

/// Hosts the live desktop: the Metal surface, the gesture layer on top of
/// it, and the invisible view that owns the software keyboard.
final class DesktopViewController: UIViewController {
    private let session: RemoteSession
    private let handle: DesktopHandle
    private var input: InputController { session.input }

    private lazy var metalView = MetalDesktopView(signal: session.frameSignal) { [input = session.input] in
        input.viewport
    }
    private lazy var gestureView = TrackpadGestureView(input: session.input)
    private lazy var keyboardView = KeyboardInputView(input: session.input)
    /// The area the desktop may use: inside the safe area and above the
    /// keyboard, so the desktop stays fully visible while typing.
    private let desktopArea = UIView()
    /// The Mac's pointer, drawn locally at the position the app is sending.
    /// It moves in the same frame as the finger instead of waiting for the
    /// Mac to send back a picture, and because the server sends the pointer
    /// shape separately from the desktop, it is the only pointer on screen.
    private let cursorLayer = CALayer()
    private var cursorImage: RemoteCursorImage?
    /// Shown until the Mac has sent its own pointer shape.
    private static let fallbackCursor: RemoteCursorImage? = {
        let configuration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        guard let symbol = UIImage(systemName: "cursorarrow", withConfiguration: configuration)?
            .withTintColor(.white, renderingMode: .alwaysOriginal) else { return nil }
        let renderer = UIGraphicsImageRenderer(size: symbol.size)
        let image = renderer.image { _ in symbol.draw(at: .zero) }
        guard let cgImage = image.cgImage else { return nil }
        // The arrow tip of the symbol sits near its top-left corner.
        return RemoteCursorImage(image: cgImage, hotspot: CGPoint(x: CGFloat(cgImage.width) * 0.2,
                                                                 y: CGFloat(cgImage.height) * 0.1))
    }()

    init(session: RemoteSession, handle: DesktopHandle) {
        self.session = session
        self.handle = handle
        super.init(nibName: nil, bundle: nil)
        handle.controller = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1)

        desktopArea.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(desktopArea)
        for child in [metalView, gestureView] as [UIView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            desktopArea.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: desktopArea.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: desktopArea.trailingAnchor),
                child.topAnchor.constraint(equalTo: desktopArea.topAnchor),
                child.bottomAnchor.constraint(equalTo: desktopArea.bottomAnchor),
            ])
        }
        view.addSubview(keyboardView)
        keyboardView.frame = CGRect(x: 0, y: 0, width: 1, height: 1)

        cursorLayer.contentsGravity = .resize
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 0.6
        cursorLayer.shadowRadius = 1.5
        cursorLayer.shadowOffset = .zero
        cursorLayer.isHidden = true
        desktopArea.clipsToBounds = true
        desktopArea.layer.insertSublayer(cursorLayer, above: metalView.layer)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            desktopArea.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            desktopArea.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            desktopArea.topAnchor.constraint(equalTo: safe.topAnchor),
            // With the keyboard hidden this guide sits at the bottom safe
            // area (clear of the Home indicator); with it shown, at the top
            // of the keyboard and its accessory row.
            desktopArea.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])

        gestureView.isAccessibilityElement = true
        gestureView.accessibilityLabel = "Mac desktop"
        gestureView.accessibilityIdentifier = "desktop.surface"
        gestureView.accessibilityHint = "Glide to move the pointer, tap to click, pinch to zoom."
        gestureView.accessibilityTraits = .allowsDirectInteraction

        input.onViewportChanged = { [weak self] in
            self?.metalView.setNeedsFrame()
            self?.layoutCursor()
        }
        input.onPointerMoved = { [weak self] in self?.layoutCursor() }
        keyboardView.onActiveChanged = { [weak self] visible in self?.handle.keyboardChanged(visible) }
        observeSession()
        observeMode()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Rotation, keyboard and safe-area changes all arrive here.
        input.setViewSize(desktopArea.bounds.size)
    }

    override var prefersHomeIndicatorAutoHidden: Bool { false }

    /// Edge swipes need a second swipe before the system acts on them, so a
    /// glide that starts near the bottom edge is not taken as "go home".
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .bottom }

    func setKeyboardVisible(_ visible: Bool) {
        if visible {
            guard session.isLive else { return }
            keyboardView.becomeFirstResponder()
        } else {
            keyboardView.resignFirstResponder()
        }
    }

    func setRenderingSuspended(_ suspended: Bool) {
        metalView.isSuspended = suspended
    }

    /// Mirrors session status into the UIKit views. Status only: pixels
    /// reach the Metal view through the framebuffer, not through here.
    private func observeSession() {
        let (state, size, frames, cursor) = withObservationTracking {
            (session.state, session.framebufferSize, session.frames, session.cursor)
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeSession() }
        }
        let live = state == .live
        if metalView.mailbox !== frames { metalView.mailbox = frames }
        metalView.isLive = live
        cursorImage = cursor
        cursorLayer.isHidden = !live
        if size.width > 0, size.height > 0 { input.setFramebufferSize(size) }
        if gestureView.isUserInteractionEnabled != live {
            gestureView.isUserInteractionEnabled = live
            if !live {
                // Touches in progress must not carry over into a state
                // where the picture is no longer the Mac's current desktop.
                gestureView.cancelActiveGestures()
                keyboardView.resignFirstResponder()
            }
        }
        layoutCursor()
    }

    /// Places the pointer image so its hotspot sits on the pointer position.
    ///
    /// The image is in Mac pixels, so it scales with the desktop, but never
    /// below a readable size: fitted to a phone, a 4K desktop would shrink
    /// the pointer to a few points.
    private func layoutCursor() {
        guard let cursor = cursorImage ?? Self.fallbackCursor, input.viewport.isValid else { return }
        let imageSize = CGSize(width: cursor.image.width, height: cursor.image.height)
        guard imageSize.height > 0 else { return }
        let scale = max(input.viewport.scale, 18 / imageSize.height)
        let position = input.viewport.viewPoint(forFramebufferPoint: input.pointerPosition)
        CATransaction.begin()
        CATransaction.setDisableActions(true)        // no implicit animation: it would add lag
        cursorLayer.contents = cursor.image
        cursorLayer.frame = CGRect(x: position.x - cursor.hotspot.x * scale,
                                   y: position.y - cursor.hotspot.y * scale,
                                   width: imageSize.width * scale, height: imageSize.height * scale)
        CATransaction.commit()
    }

    /// A mode change ends whatever gesture is in progress, so a touch that
    /// began as "pan the view" cannot finish as "click the Mac".
    private func observeMode() {
        _ = withObservationTracking { input.mode } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.gestureView.cancelActiveGestures()
                self?.observeMode()
            }
        }
    }
}

struct DesktopRepresentable: UIViewControllerRepresentable {
    let session: RemoteSession
    let handle: DesktopHandle

    func makeUIViewController(context: Context) -> DesktopViewController {
        DesktopViewController(session: session, handle: handle)
    }

    func updateUIViewController(_ controller: DesktopViewController, context: Context) {}
}
