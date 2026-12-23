import SwiftUI

/// Asks for the secret that the Mac's negotiated sign-in method needs, and
/// says which one it is.
struct CredentialSheet: View {
    let mac: SavedMac
    let kind: CredentialKind
    let previousAttemptFailed: Bool
    let onSubmit: (_ credentials: MacCredentials, _ remember: Bool) -> Void
    let onCancel: () -> Void

    @State private var username: String
    @State private var password = ""
    @State private var remember: Bool
    @FocusState private var focus: Field?

    private enum Field { case username, password }

    init(mac: SavedMac, kind: CredentialKind, previousAttemptFailed: Bool,
         onSubmit: @escaping (MacCredentials, Bool) -> Void, onCancel: @escaping () -> Void) {
        self.mac = mac
        self.kind = kind
        self.previousAttemptFailed = previousAttemptFailed
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _username = State(initialValue: mac.username)
        _remember = State(initialValue: mac.remembersPassword)
    }

    private var canSubmit: Bool {
        !password.isEmpty && (kind == .vncPassword || !username.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                if previousAttemptFailed {
                    Section {
                        Label(kind == .macAccount
                              ? "The Mac did not accept that name or password."
                              : "The Mac did not accept that password.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    if kind == .macAccount {
                        TextField("Mac account name", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { focus = .password }
                    }
                    SecureField(kind == .macAccount ? "Mac account password" : "Screen Sharing VNC password",
                                text: $password)
                        .textContentType(.password)
                        .focused($focus, equals: .password)
                        .submitLabel(.go)
                        .onSubmit(submit)
                } header: {
                    Text(mac.name)
                } footer: {
                    Text(kind == .macAccount
                         ? "Use the name and password you log in to this Mac with. This is the Mac’s own user account, not an Apple Account."
                         : "This Mac asks for the separate password set under Screen Sharing › “VNC viewers may control screen with password”. It is not your Mac login password.")
                }
                Section {
                    Toggle("Remember password on this iPhone", isOn: $remember)
                } footer: {
                    Text("Off by default. When on, the password is kept in the iPhone’s Keychain and removed if you forget this Mac.")
                }
            }
            .navigationTitle("Sign In to Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In", action: submit).disabled(!canSubmit)
                }
            }
            .onAppear { focus = (kind == .macAccount && username.isEmpty) ? .username : .password }
        }
        .interactiveDismissDisabled(false)
    }

    private func submit() {
        guard canSubmit else { return }
        onSubmit(MacCredentials(username: username.trimmingCharacters(in: .whitespaces), password: password), remember)
    }
}
