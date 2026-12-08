import SwiftUI

@main
struct VirtHarborApp: App {
    @StateObject private var store = HarborStore()

    var body: some Scene {
        Window("VirtHarbor", id: "library") {
            ContentView(store: store)
        }
        .defaultSize(width: 1040, height: 660)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About VirtHarbor") {
                    var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
                    if let url = Bundle.main.url(forResource: "BuildInfo", withExtension: "plist"),
                       let data = try? Data(contentsOf: url),
                       let info = try? PropertyListDecoder().decode(BuildInfo.self, from: data) {
                        options[.applicationVersion] = "\(info.version) (\(info.configuration))"
                        options[.version] = ""
                        let details = String(localized: "Commit: \(info.commit)\nBuilt: \(info.built)")
                        options[.credits] = NSAttributedString(string: details)
                    }
                    NSApp.orderFrontStandardAboutPanel(options: options)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Virtual Machine…") {
                    store.showWizard = true
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!store.online)
            }

            CommandMenu("Virtual Machine") {
                if let vm = store.selectedMachine {
                    Button(vm.running ? "Open Display" : vm.paused ? "Resume" : "Start") {
                        store.openOrStart(vm)
                    }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!store.online)

                    if vm.running {
                        Button("Pause") { store.pause(vm) }
                            .keyboardShortcut("p", modifiers: .command)
                            .disabled(!store.online)

                        Button("Restart") { store.reboot(vm) }
                            .disabled(!store.online)

                        Button("Shut Down") { store.shutdown(vm) }
                            .disabled(!store.online)

                        Divider()

                        Button("Force Shut Down") { store.forceStop(vm) }
                            .disabled(!store.online)
                    }

                    Divider()

                    Button("Settings…") {
                        store.editingMachineID = vm.id
                    }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(!store.online)
                } else {
                    Text("No Virtual Machine Selected")
                }

                Divider()

                Button("Refresh List") {
                    store.perform("Refreshing…") { try await store.refresh() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!store.connection.valid)
            }
        }

        Settings {
            HostPreferencesView(store: store)
        }
    }
}

private struct BuildInfo: Decodable {
    let version: String
    let commit: String
    let built: String
    let configuration: String
}
