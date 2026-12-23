import SwiftUI

/// The live desktop with its toolbar and connection status.
struct DesktopScreen: View {
    let session: RemoteSession
    let mac: SavedMac
    /// Close the screen. `editAddress` is true when the user chose to fix
    /// the address after the Mac could not be reached.
    let onClose: (_ editAddress: Bool) -> Void
    let onCredentials: (_ credentials: MacCredentials, _ remember: Bool) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var handle = DesktopHandle()
    @State private var toolbarExpanded = true

    private var input: InputController { session.input }

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.035, blue: 0.04).ignoresSafeArea()

            // The UIKit controller does its own safe-area and keyboard
            // layout, so SwiftUI must not also move it for the keyboard.
            DesktopRepresentable(session: session, handle: handle)
                .ignoresSafeArea()

            statusOverlay
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if session.isLive { toolbar.padding(.bottom, 6) }
        }
        .overlay(alignment: .top) {
            if session.isLive, input.mode == .viewOnly { viewOnlyBadge.padding(.top, 6) }
        }
        .overlay {
            // Covers the desktop in the app switcher and during interruptions.
            if scenePhase != .active { privacyCover }
        }
        .sheet(isPresented: credentialSheetBinding) { credentialSheet }
        .preferredColorScheme(.dark)
        .statusBarHidden(session.isLive)
        .persistentSystemOverlays(.hidden)
        .onChange(of: scenePhase) { _, phase in handleScenePhase(phase) }
        .onChange(of: session.state) { _, state in
            if state == .disconnected(.userRequested) { onClose(false) }
        }
    }

    // MARK: Toolbar

    /// Small and collapsible. It lives in the bottom safe-area inset, above
    /// the Home indicator, and is separate from the gesture surface, so its
    /// taps are handled here and never become clicks on the Mac. When
    /// collapsed, a single always-visible handle brings it back.
    @ViewBuilder private var toolbar: some View {
        HStack(spacing: 4) {
            if toolbarExpanded {
                toolbarButton(handle.isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard",
                              label: handle.isKeyboardVisible ? "Hide keyboard" : "Show keyboard",
                              identifier: "desktop.toolbar.keyboard") {
                    handle.toggleKeyboard()
                }
                .disabled(input.mode == .viewOnly)

                toolbarButton("arrow.up.left.and.arrow.down.right", label: "Fit desktop to screen",
                              identifier: "desktop.toolbar.fit") {
                    withAnimation(.snappy) { input.fit() }
                }

                toolbarButton(input.mode == .trackpad ? "cursorarrow.motionlines" : "eye",
                              label: input.mode == .trackpad ? "Trackpad mode. Switch to view only" : "View only. Switch to trackpad mode",
                              identifier: "desktop.toolbar.mode",
                              highlighted: input.mode == .viewOnly) {
                    if input.mode == .trackpad {
                        handle.hideKeyboard()
                        input.setMode(.viewOnly)
                    } else {
                        input.setMode(.trackpad)
                    }
                }

                Menu {
                    // The line about protection is this section's header. A
                    // section with nothing in it is left out of the menu
                    // altogether, header included, so Disconnect sits in it.
                    // (An accessibility identifier on a button inside a
                    // menu section does not reach the menu item, so the UI
                    // tests find this one by its title.)
                    Section(protectionSummary) {
                        Button("Disconnect", systemImage: "xmark.circle", role: .destructive) {
                            session.disconnect()
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More")
                .accessibilityIdentifier("desktop.toolbar.more")
            }

            toolbarButton(toolbarExpanded ? "chevron.right" : "chevron.left",
                          label: toolbarExpanded ? "Hide controls" : "Show controls",
                          identifier: "desktop.toolbar.collapse") {
                withAnimation(.snappy) { toolbarExpanded.toggle() }
            }
        }
        .padding(.horizontal, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 12)
    }

    private func toolbarButton(_ symbol: String, label: String, identifier: String, highlighted: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)        // comfortable tap target
                .foregroundStyle(highlighted ? Color.accentColor : Color.primary)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private var viewOnlyBadge: some View {
        Label("View only", systemImage: "eye")
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .accessibilityLabel("View only mode. Touches are not sent to the Mac.")
            .accessibilityIdentifier("desktop.viewOnlyBadge")
    }

    /// States what protects the stream, from what the engine negotiated.
    /// It is never derived from the address being private.
    private var protectionSummary: String {
        #if DEBUG
        // Offline UI test mode: there is no connection, so nothing the
        // stand-in reports about protection is repeated here.
        if OfflineUITest.isRequested { return OfflineUITest.protectionSummary }
        #endif
        return switch session.protection {
        case .undetermined: "Stream protection: not determined"
        case .notEncryptedByProtocol: "Screen Sharing is not encrypting this stream"
        case .encryptedByProtocol(let detail): "Encrypted by Screen Sharing (\(detail))"
        }
    }

    // MARK: Status

    @ViewBuilder private var statusOverlay: some View {
        switch session.state {
        case .live, .idle, .needsCredentials:
            EmptyView()
        case .connecting:
            progressCard("Connecting to \(mac.name)", detail: mac.addressDescription)
        case .authenticating:
            progressCard("Signing in", detail: nil)
        case .waitingForFirstFrame:
            progressCard("Waiting for the desktop", detail: "Signed in. The Mac has not sent its screen yet.")
        case .reconnecting(let attempt):
            progressCard("Reconnecting", detail: attempt > 1 ? "Attempt \(attempt)" : "The picture behind this is not live.")
        case .disconnected(let reason):
            disconnectedCard(reason)
        }
    }

    private func progressCard(_ title: String, detail: String?) -> some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(title).font(.headline).accessibilityIdentifier("desktop.status.progressTitle")
            if let detail {
                Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button("Cancel", role: .cancel) { session.disconnect() }
                .buttonStyle(.bordered)
        }
        .padding(24)
        .frame(maxWidth: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding()
    }

    @ViewBuilder private func disconnectedCard(_ reason: DisconnectReason) -> some View {
        VStack(spacing: 14) {
            switch reason {
            case .userRequested:
                EmptyView()
            case .unreachable(let detail):
                cardText("Can’t reach \(mac.name)",
                         "Check that the Mac is awake, Screen Sharing is on, and this iPhone is on the same network or your VPN is connected.",
                         detail)
                Button("Retry") { session.retry() }.buttonStyle(.borderedProminent)
                Button("Edit Address") { onClose(true) }.buttonStyle(.bordered)
            case .localNetworkDenied:
                cardText("Local Network access is off",
                         "MiniBeach needs it to reach a Mac on this Wi-Fi network. Turn on Local Network for MiniBeach in Settings, then retry.", nil)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.buttonStyle(.borderedProminent)
                Button("Retry") { session.retry() }.buttonStyle(.bordered)
            case .connectionLost(let detail):
                cardText("Connection lost", Self.connectionEndedMessage(macName: mac.name), detail)
                Button("Reconnect") { session.retry() }.buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("desktop.status.reconnect")
            case .streamNotEncrypted:
                cardText("Session not encrypted",
                         "The Mac did not turn on encryption for the screen and keyboard stream, so MiniBeach closed the connection without opening the desktop.", nil)
            case .serverNotAuthenticated:
                cardText("Couldn’t verify the Mac",
                         "The sign-in did not prove that this is your Mac, so MiniBeach closed the connection without opening the desktop.", nil)
            case .incompatible(let detail):
                cardText("Can’t start a session", detail, nil)
                Button("Retry") { session.retry() }.buttonStyle(.bordered)
            }
            Button("Close") { onClose(false) }.accessibilityIdentifier("desktop.status.close")
        }
        .padding(24)
        .frame(maxWidth: 340)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding()
    }

    /// What the card says when a connection that was open, or being opened,
    /// has ended. It says only what is always true: whether MiniBeach tried
    /// to reconnect by itself depends on the session's retry delays, and
    /// with none it did not try, so nothing here claims that it did. The
    /// next sign-in is the one the Reconnect button starts.
    nonisolated static func connectionEndedMessage(macName: String) -> String {
        "The connection to \(macName) ended. Tap Reconnect to sign in again."
    }

    @ViewBuilder private func cardText(_ title: String, _ message: String, _ detail: String?) -> some View {
        Text(title).font(.headline).multilineTextAlignment(.center)
            .accessibilityIdentifier("desktop.status.title")
        Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        if let detail, !detail.isEmpty {
            Text(detail).font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
        }
    }

    private var privacyCover: some View {
        ZStack {
            Color(red: 0.035, green: 0.035, blue: 0.04).ignoresSafeArea()
            VStack(spacing: 10) {
                Image(systemName: "desktopcomputer").font(.system(size: 44))
                Text("MiniBeach").font(.headline)
            }
            .foregroundStyle(.secondary)
        }
        .accessibilityHidden(true)
    }

    // MARK: Credentials

    private var credentialSheetBinding: Binding<Bool> {
        Binding {
            if case .needsCredentials = session.state { true } else { false }
        } set: { presented in
            // Swiping the sheet away abandons the attempt.
            if !presented, case .needsCredentials = session.state { session.disconnect() }
        }
    }

    @ViewBuilder private var credentialSheet: some View {
        if case .needsCredentials(let kind, let failed) = session.state {
            CredentialSheet(mac: mac, kind: kind, previousAttemptFailed: failed,
                            onSubmit: onCredentials,
                            onCancel: { session.disconnect() })
            #if DEBUG
                .modifier(OfflineUITestBanner())
            #endif
        }
    }

    // MARK: Lifecycle

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            handle.setRenderingSuspended(false)
            session.enterForeground()
        case .inactive:
            // An interruption (call, Control Centre, app switcher): let go of
            // anything held so the Mac is not left mid-drag.
            input.cancelGestures()
        case .background:
            handle.hideKeyboard()
            handle.setRenderingSuspended(true)
            session.enterBackground()
        @unknown default:
            break
        }
    }
}
