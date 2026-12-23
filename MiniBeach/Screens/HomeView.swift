import SwiftUI

/// "My Mac": the saved Mac with one obvious Connect action, or Add Mac on a
/// fresh install. No online/offline status is shown, because a saved Mac is
/// not known to be reachable until a connection is tried.
struct HomeView: View {
    let store: MacStore
    let session: RemoteSession

    @State private var showingEditor = false
    @State private var showingDesktop = false
    @State private var confirmingForget = false

    var body: some View {
        NavigationStack {
            List {
                if let mac = store.mac {
                    savedMacSection(mac)
                } else {
                    Section {
                        Button {
                            showingEditor = true
                        } label: {
                            Label("Add Mac", systemImage: "plus.circle.fill").font(.headline)
                        }
                    } footer: {
                        Text("Enter your Mac’s hostname or IP address to see and control its screen from this iPhone.")
                    }
                }
            }
            .navigationTitle("My Mac")
            .sheet(isPresented: $showingEditor) {
                NavigationStack {
                    AddMacView(existing: store.mac) { mac in
                        store.save(mac, password: mac.remembersPassword ? store.savedPassword() : nil)
                    }
                }
                #if DEBUG
                .modifier(OfflineUITestBanner())
                #endif
            }
            .fullScreenCover(isPresented: $showingDesktop) {
                if let mac = store.mac {
                    DesktopScreen(session: session, mac: mac, onClose: { editAddress in
                        if session.state != .disconnected(.userRequested) { session.disconnect() }
                        showingDesktop = false
                        if editAddress { showingEditor = true }
                    }, onCredentials: { credentials, remember in
                        var updated = mac
                        updated.username = credentials.username
                        updated.remembersPassword = remember
                        store.save(updated, password: remember ? credentials.password : nil)
                        session.submitCredentials(credentials)
                    })
                    #if DEBUG
                    // Below the view-only badge, which sits at the top.
                    .modifier(OfflineUITestBanner(topPadding: 44))
                    #endif
                }
            }
            .confirmationDialog("Forget this Mac?", isPresented: $confirmingForget, titleVisibility: .visible) {
                Button("Forget Mac", role: .destructive) { store.forget() }
            } message: {
                Text("Its address and any saved password are removed from this iPhone.")
            }
        }
    }

    @ViewBuilder private func savedMacSection(_ mac: SavedMac) -> some View {
        Section {
            HStack(spacing: 14) {
                Image(systemName: "macmini.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mac.name).font(.headline)
                    Text(mac.addressDescription).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("Edit", systemImage: "pencil") { showingEditor = true }
                    Button("Forget", systemImage: "trash", role: .destructive) { confirmingForget = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Options for \(mac.name)")
            }
            .padding(.vertical, 4)

            Button {
                connect(mac)
            } label: {
                Text("Connect").font(.headline).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("home.connect")
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
        }
    }

    private func connect(_ mac: SavedMac) {
        // One tap, one sign-in. The desktop screen is already on its way up
        // after the first tap; a second one that lands before it covers this
        // button must not end that sign-in and start another.
        guard !showingDesktop else { return }
        var credentials: MacCredentials?
        if let password = store.savedPassword(), !mac.username.isEmpty {
            credentials = MacCredentials(username: mac.username, password: password)
        }
        session.connect(to: EngineTarget(host: mac.host, port: mac.port), credentials: credentials)
        showingDesktop = true
    }
}
