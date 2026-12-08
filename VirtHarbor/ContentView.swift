import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var store: HarborStore
    @Environment(\.openSettings) private var openSettings

    @State private var searchText = ""
    @State private var clipboardSharing = true
    @State private var fullscreenRequest = 0
    @State private var captureRequest = 0
    @State private var displayReady = false
    @State private var spiceMonitors: [SpiceMonitor] = []
    @State private var selectedMonitorID: String?
    @State private var selectMonitorAction: ((Int, Int) -> Void)?

    // Dialog states
    @State private var deletingVM: Machine?
    @State private var deleteStorageToo = true
    @State private var cloningVM: Machine?
    @State private var cloneName = ""
    @State private var renamingVM: Machine?
    @State private var renameText = ""

    private var filteredMachines: [Machine] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.machines }
        return store.machines.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.description.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailPane
        }
        .frame(minWidth: 820, minHeight: 520)
        .toolbar {
            mainToolbar
        }
        .disabled(store.busyMessage != nil)
        .overlay(alignment: .bottom) {
            busyHUD
        }
        .sheet(isPresented: $store.showWizard) {
            VMWizardView(store: store)
        }
        .sheet(isPresented: $store.showFirstRunConnect) {
            HostPreferencesView(store: store, isSheet: true)
        }
        .sheet(isPresented: Binding(
            get: { store.editingMachineID != nil },
            set: { if !$0 { store.editingMachineID = nil } }
        )) {
            if let id = store.editingMachineID {
                VMSettingsView(store: store, machineID: id)
            }
        }
        .sheet(item: $cloningVM) { vm in
            namePromptSheet(
                title: "Clone “\(vm.name)”",
                label: "New VM Name",
                actionTitle: "Clone",
                text: $cloneName
            ) {
                let target = cloneName.trimmingCharacters(in: .whitespacesAndNewlines)
                cloningVM = nil
                if !target.isEmpty { store.clone(vm, newName: target) }
            }
        }
        .sheet(item: $renamingVM) { vm in
            namePromptSheet(
                title: "Rename “\(vm.name)”",
                label: "New Name",
                actionTitle: "Rename",
                text: $renameText
            ) {
                let target = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                renamingVM = nil
                if !target.isEmpty && target != vm.name { store.rename(vm, newName: target) }
            }
        }
        .confirmationDialog(
            "Delete “\(deletingVM?.name ?? "")”?",
            isPresented: Binding(get: { deletingVM != nil }, set: { if !$0 { deletingVM = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete VM and All Disks", role: .destructive) {
                if let vm = deletingVM { store.delete(vm, deleteStorage: true) }
                deletingVM = nil
            }
            Button("Delete VM Configuration Only", role: .destructive) {
                if let vm = deletingVM { store.delete(vm, deleteStorage: false) }
                deletingVM = nil
            }
            Button("Cancel", role: .cancel) { deletingVM = nil }
        } message: {
            Text("This action cannot be undone.")
        }
        .alert("VirtHarbor", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("OK") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .onChange(of: store.selection) { _, selectedID in
            if store.console?.machineID != selectedID {
                store.console = nil
                spiceMonitors = []
                selectedMonitorID = nil
            }
        }
        .task {
            store.startLifecycle()
        }
    }

    // MARK: - UTM-Style Sidebar

    private var sidebar: some View {
        List(filteredMachines, selection: $store.selection) { vm in
            sidebarRow(vm)
                .tag(vm.id)
                .contextMenu { vmContextMenu(vm) }
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded {
                        if store.online { store.openOrStart(vm) }
                    }
                )
        }
        .listStyle(.sidebar)
        .navigationTitle("VirtHarbor")
        .searchable(text: $searchText, placement: .sidebar, prompt: "Search")
        .safeAreaInset(edge: .bottom) {
            connectionFooter
        }
        .navigationSplitViewColumnWidth(min: 220, ideal: 255, max: 320)
    }

    private func sidebarRow(_ vm: Machine) -> some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                OSBadgeView(hint: vm.osHint, size: 32)
                if vm.running || vm.paused {
                    Circle()
                        .fill(vm.running ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(store.online ? vm.formattedSpecsSubtitle : String(localized: "Unavailable"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    private var connectionFooter: some View {
        Button {
            store.showFirstRunConnect = true
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(store.online ? Color.green : store.connection.valid ? .orange : .secondary)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    if store.connection.valid {
                        Text(verbatim: store.connection.host).lineLimit(1)
                    }
                    Text(connectionStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "pencil").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Edit Connection")
        .background(.bar)
    }

    private var connectionStatus: LocalizedStringKey {
        if store.isConnecting { return "Connecting…" }
        if store.online { return "Connected" }
        return store.connection.valid ? "Disconnected" : "No Host Configured"
    }

    // MARK: - Detail Pane (Inline Console / UTM Details / Welcome)

    @ViewBuilder
    private var detailPane: some View {
        if let console = store.console, let vm = store.selectedMachine, console.machineID == vm.id {
            GuestConsole(
                configuration: console,
                clipboardEnabled: clipboardSharing,
                audioEnabled: true,
                fullscreenRequest: fullscreenRequest,
                captureRequest: captureRequest,
                onDisplayFailure: { await store.backgroundPoll() }
            ) { monitors, selected, selector in
                spiceMonitors = monitors
                selectedMonitorID = selected
                selectMonitorAction = selector
            }
            .navigationTitle(vm.name)
            .onPreferenceChange(ConsoleDisplayReady.self) { displayReady = $0 }
        } else if let vm = store.selectedMachine {
            VMDetailsView(store: store, vm: vm)
                .navigationTitle(vm.name)
        } else {
            welcomePlaceholder
                .navigationTitle("VirtHarbor")
        }
    }

    private var welcomePlaceholder: some View {
        VStack(spacing: 24) {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)
                Text("Welcome to VirtHarbor")
                    .font(.largeTitle.bold())
                Text(
                    !store.connection.valid
                        ? "Connect to a host to manage its virtual machines from this Mac."
                        : (store.machines.isEmpty
                            ? "Create your first virtual machine to get started."
                            : "Select a virtual machine in the sidebar or create a new one.")
                )
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            }

            if !store.connection.valid {
                Button {
                    store.showFirstRunConnect = true
                } label: {
                    Label("Connect", systemImage: "server.rack")
                        .font(.headline)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                }
                .accessibilityIdentifier("connectHost")
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else if !store.online {
                HStack(spacing: 12) {
                    Button("Retry Connection") {
                        store.reconnect()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isConnecting)
                    Button("Settings…") { openSettings() }
                }
            } else {
                Button {
                    store.showWizard = true
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Create a New Virtual Machine")
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text("Windows, Linux, or any ISO image")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.tertiary)
                    }
                    .padding(16)
                    .frame(width: 360)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - UTM Toolbar (Library mode & Inline Console mode)

    @ToolbarContentBuilder
    private var mainToolbar: some ToolbarContent {
        if store.isViewingConsole, let vm = store.selectedMachine {
            ToolbarItem(placement: .navigation) {
                Button {
                    store.closeDisplay()
                } label: {
                    Label("Back to VM Details", systemImage: "chevron.backward")
                }
                .accessibilityIdentifier("showVMDetails")
                .help("Return to the virtual machine details")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                // UTM Display Window Power Controls
                Menu {
                    Button {
                        store.shutdown(vm)
                    } label: {
                        Label("Shut Down", systemImage: "power")
                    }
                    Button {
                        store.reboot(vm)
                    } label: {
                        Label("Restart", systemImage: "restart")
                    }
                    Button {
                        store.reset(vm)
                    } label: {
                        Label("Reset", systemImage: "arrow.counterclockwise")
                    }
                    Divider()
                    Button(role: .destructive) {
                        store.forceStop(vm)
                    } label: {
                        Label("Force Shut Down", systemImage: "stop.circle")
                    }
                } label: {
                    Label("Power", systemImage: "power")
                }
                .help("Manage virtual machine power")

                Button {
                    if vm.paused { store.resume(vm) } else { store.pause(vm) }
                } label: {
                    Label(vm.paused ? "Resume" : "Pause", systemImage: vm.paused ? "play.fill" : "pause.fill")
                }
                .help(vm.paused ? "Resume the virtual machine" : "Pause the virtual machine")

                Button { fullscreenRequest += 1 } label: {
                    Label("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .disabled(!displayReady)
                .help("Full Screen")

                // UTM Keyboard Shortcuts Menu
                Menu {
                    Button("Ctrl + Alt + Delete") {
                        store.sendKeys(machineID: vm.id, keys: ["KEY_LEFTCTRL", "KEY_LEFTALT", "KEY_DELETE"])
                    }
                    Button("Alt + Tab") {
                        store.sendKeys(machineID: vm.id, keys: ["KEY_LEFTALT", "KEY_TAB"])
                    }
                    Button("Alt + F4") {
                        store.sendKeys(machineID: vm.id, keys: ["KEY_LEFTALT", "KEY_F4"])
                    }
                    Button("Win / Super") {
                        store.sendKeys(machineID: vm.id, keys: ["KEY_LEFTMETA"])
                    }
                    Button("Print Screen") {
                        store.sendKeys(machineID: vm.id, keys: ["KEY_SYSRQ"])
                    }
                    Divider()
                    Menu("Linux TTY Consoles") {
                        ForEach(1...4, id: \.self) { n in
                            Button("Ctrl + Alt + F\(n)") {
                                store.sendKeys(machineID: vm.id, keys: ["KEY_LEFTCTRL", "KEY_LEFTALT", "KEY_F\(n)"])
                            }
                        }
                    }
                    Divider()
                    Toggle(isOn: $clipboardSharing) {
                        Label("Clipboard", systemImage: "clipboard")
                    }
                } label: {
                    Label("Keyboard", systemImage: "keyboard")
                }
                .help("Send a keyboard shortcut to the virtual machine")

                // UTM Live CD/DVD Menu
                if !vm.cdromDrives.isEmpty {
                    Menu {
                        ForEach(vm.cdromDrives) { cd in
                            Section("CD/DVD (\(cd.target)): \(cd.mediaLabel)") {
                                Button {
                                    store.installGuestTools(for: vm, target: cd.target)
                                } label: {
                                    Label("Install Guest Tools…", systemImage: "opticaldisc")
                                }
                                Button {
                                    store.pickAndMountLocalISO(for: vm, target: cd.target)
                                } label: {
                                    Label("Choose ISO from This Mac…", systemImage: "folder")
                                }
                                if !store.hostISOs.isEmpty {
                                    Menu("Images in Library") {
                                        ForEach(store.hostISOs) { iso in
                                            Button(iso.name) {
                                                store.insertHostISO(vm, target: cd.target, isoName: iso.name)
                                            }
                                        }
                                    }
                                }
                                if cd.hasMedia {
                                    Button {
                                        store.ejectCDROM(vm, target: cd.target)
                                    } label: {
                                        Label("Eject Disk", systemImage: "eject")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("Drives", systemImage: "opticaldiscdrive")
                    }
                    .help("Manage disk images")
                }

                Button { captureRequest += 1 } label: {
                    Label("Capture Mouse", systemImage: "cursorarrow")
                }
                .disabled(!displayReady)
                .help("Capture Mouse")

                // Multi-monitor picker (SPICE)
                if spiceMonitors.count > 1 {
                    Menu {
                        ForEach(spiceMonitors) { mon in
                            Button {
                                selectMonitorAction?(mon.channelId, mon.monitorId)
                            } label: {
                                if mon.id == selectedMonitorID {
                                    Label("Display \(mon.monitorId + 1): \(mon.label)", systemImage: "checkmark")
                                } else {
                                    Text("Display \(mon.monitorId + 1): \(mon.label)")
                                }
                            }
                        }
                    } label: {
                        Label("Displays", systemImage: "rectangle.on.rectangle")
                    }
                    .help("Choose a display")
                }
            }
        } else {
            // Library / VM Details Toolbar (UTM parity)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    store.showWizard = true
                } label: {
                    Label("New VM", systemImage: "plus")
                }
                .help("Create a New Virtual Machine")
                .disabled(!store.online)
            }

            if let vm = store.selectedMachine {
                ToolbarItemGroup(placement: .primaryAction) {
                    if vm.running {
                        Button {
                            store.openOrStart(vm)
                        } label: {
                            Label("Open Display", systemImage: "play.fill")
                        }
                        .help("Open the virtual machine display")
                        .disabled(!store.online)

                        Button {
                            store.pause(vm)
                        } label: {
                            Label("Pause", systemImage: "pause.fill")
                        }
                        .help("Pause the virtual machine")
                        .disabled(!store.online)

                        Menu {
                            Button("Shut Down") { store.shutdown(vm) }
                            Button("Restart") { store.reboot(vm) }
                            Divider()
                            Button("Force Shut Down", role: .destructive) { store.forceStop(vm) }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                        }
                        .help("Stop the selected virtual machine")
                        .disabled(!store.online)
                    } else {
                        Button {
                            store.openOrStart(vm)
                        } label: {
                            Label(vm.paused ? "Resume" : "Start", systemImage: "play.fill")
                        }
                        .help("Start the selected virtual machine")
                        .disabled(!store.online)
                    }

                    Button {
                        store.editingMachineID = vm.id
                    } label: {
                        Label("Edit", systemImage: "slider.horizontal.3")
                    }
                    .help("Open virtual machine settings")
                    .disabled(!store.online)
                }
            }
        }
    }

    // MARK: - Context Menu (UTM parity)

    @ViewBuilder
    private func vmContextMenu(_ vm: Machine) -> some View {
        if vm.running {
            Button {
                store.openOrStart(vm)
            } label: {
                Label("Open Display", systemImage: "macwindow")
            }
            Button {
                store.pause(vm)
            } label: {
                Label("Pause", systemImage: "pause")
            }
            Button {
                store.reboot(vm)
            } label: {
                Label("Restart", systemImage: "restart")
            }
            Button {
                store.shutdown(vm)
            } label: {
                Label("Shut Down", systemImage: "power")
            }
            Button(role: .destructive) {
                store.forceStop(vm)
            } label: {
                Label("Force Shut Down", systemImage: "stop.circle")
            }
        } else {
            Button {
                store.openOrStart(vm)
            } label: {
                Label(vm.paused ? "Resume" : "Start", systemImage: "play")
            }
            if vm.paused {
                Button(role: .destructive) {
                    store.forceStop(vm)
                } label: {
                    Label("Stop", systemImage: "stop")
                }
            }
        }

        Divider()

        Button {
            store.editingMachineID = vm.id
        } label: {
            Label("Edit…", systemImage: "slider.horizontal.3")
        }

        Button {
            cloneName = "\(vm.name)-copy"
            cloningVM = vm
        } label: {
            Label("Clone…", systemImage: "doc.on.doc")
        }
        .disabled(!vm.stopped)

        Button {
            renameText = vm.name
            renamingVM = vm
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        .disabled(!vm.stopped)

        Divider()

        Button(role: .destructive) {
            deletingVM = vm
        } label: {
            Label("Delete…", systemImage: "trash")
        }
    }

    // MARK: - Busy HUD & Reusable Prompt Sheet

    @ViewBuilder
    private var busyHUD: some View {
        if store.isConnecting {
            Button {
                store.showFirstRunConnect = true
            } label: {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                    Image(systemName: "pencil")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Edit Connection")
            .padding(.bottom, 18)
        } else if let busy = store.busyMessage {
            HStack(spacing: 10) {
                if let progress = store.uploadProgress, progress < 1 {
                    ProgressView(value: progress)
                        .frame(width: 110)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(busy)
                    .font(.callout.weight(.medium))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
            .padding(.bottom, 18)
        }
    }

    private func namePromptSheet(
        title: LocalizedStringKey,
        label: LocalizedStringKey,
        actionTitle: LocalizedStringKey,
        text: Binding<String>,
        onSubmit: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.bold())
            TextField(label, text: text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(onSubmit)
            HStack {
                Spacer()
                Button("Cancel") {
                    cloningVM = nil
                    renamingVM = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: onSubmit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 380)
    }
}
