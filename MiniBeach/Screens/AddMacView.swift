import SwiftUI

/// Adds the Mac, or edits the saved one. Only the address is asked for
/// here. Which credentials are needed is decided by the Mac when connecting,
/// so they are requested at that point with the right labels.
struct AddMacView: View {
    let existing: SavedMac?
    let onSave: (SavedMac) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var showAdvanced: Bool

    init(existing: SavedMac?, onSave: @escaping (SavedMac) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _host = State(initialValue: existing?.host ?? "")
        let port = existing?.port ?? SavedMac.defaultPort
        _portText = State(initialValue: String(port))
        _showAdvanced = State(initialValue: port != SavedMac.defaultPort)
    }

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var port: Int? {
        guard let value = Int(portText), (1...65535).contains(value) else { return nil }
        return value
    }
    private var canSave: Bool { !trimmedHost.isEmpty && !trimmedHost.contains(" ") && port != nil }

    var body: some View {
        Form {
            Section {
                TextField("Hostname or IP address", text: $host)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Name (optional)", text: $name)
            } header: {
                Text("Address")
            } footer: {
                Text("For example mac-mini.local or 192.168.1.20 at home. To connect away from home, enter the name or address your VPN gives the Mac.")
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    LabeledContent("Port") {
                        TextField("5900", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                }
            } footer: {
                if showAdvanced, port == nil {
                    Text("Enter a port from 1 to 65535. Screen Sharing uses 5900.").foregroundStyle(.red)
                }
            }

            Section("On your Mac") {
                Label("Open System Settings, then General, then Sharing.", systemImage: "1.circle")
                Label("Turn on Screen Sharing.", systemImage: "2.circle")
                Label("Select the info button next to it and check that your account is allowed.", systemImage: "3.circle")
            }
        }
        .navigationTitle(existing == nil ? "Add Mac" : "Edit Mac")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(!canSave) }
        }
    }

    private func save() {
        guard canSave, let port else { return }
        var mac = existing ?? SavedMac(name: "", host: trimmedHost)
        // A different address is a different trust decision: do not carry a
        // remembered password over to it.
        if let existing, existing.host != trimmedHost || existing.port != port {
            mac.remembersPassword = false
        }
        mac.host = trimmedHost
        mac.port = port
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        mac.name = trimmedName.isEmpty ? trimmedHost : trimmedName
        onSave(mac)
        dismiss()
    }
}
