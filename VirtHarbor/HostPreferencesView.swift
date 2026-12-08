import SwiftUI

struct HostPreferencesView: View {
    @ObservedObject var store: HarborStore
    var isSheet = false
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var draft = Connection()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect to a QEMU Host").font(.title2.bold())
            Form {
                if !store.profiles.entries.isEmpty {
                    Picker("Connection", selection: $selectedID) {
                        ForEach(store.profiles.entries) { profile in
                            Text(verbatim: label(for: profile.connection)).tag(Optional(profile.id))
                        }
                        Divider()
                        Text("New Connection…").tag(nil as UUID?)
                    }
                    .onChange(of: selectedID) { _, id in load(id) }
                }
                TextField("Host or SSH Alias", text: $draft.host)
                    .accessibilityIdentifier("sshHost")
                TextField("User", text: $draft.user, prompt: Text("From ~/.ssh/config"))
                TextField("Port", text: $draft.port, prompt: Text("From ~/.ssh/config"))
            }
            .formStyle(.grouped)

            HStack {
                if !isSheet, selectedID == store.profiles.activeID, draft == store.connection {
                    if store.isConnecting {
                        ProgressView().controlSize(.small)
                        Text("Connecting…").font(.caption)
                    } else if store.online {
                        Label("Connected", systemImage: "checkmark.circle").font(.caption)
                    }
                }
                Spacer()
                if isSheet {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("cancelConnection")
                        .keyboardShortcut(.cancelAction)
                }
                Button("Connect") {
                    do {
                        try store.saveAndConnect(draft, editing: selectedID)
                        selectedID = store.profiles.activeID
                        if isSheet { dismiss() }
                    } catch {
                        store.errorMessage = error.localizedDescription
                    }
                }
                .accessibilityIdentifier("submitForm")
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!draft.valid || store.busyMessage != nil)
            }
        }
        .padding(22)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            selectedID = store.profiles.activeID
            load(selectedID)
        }
    }

    private func load(_ id: UUID?) {
        draft = store.profiles.entries.first { $0.id == id }?.connection ?? Connection()
    }

    private func label(for connection: Connection) -> String {
        let user = connection.user.isEmpty ? "" : connection.user + "@"
        let port = connection.port.isEmpty ? "" : ":" + connection.port
        return user + connection.host + port
    }
}
