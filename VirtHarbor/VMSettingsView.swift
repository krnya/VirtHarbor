import AppKit
import SwiftUI

private enum SettingsSection: String, CaseIterable, Identifiable {
    case info, system, display, drives, network, snapshots
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .info: "Information"
        case .system: "System"
        case .display: "Display"
        case .drives: "Drives"
        case .network: "Network"
        case .snapshots: "Snapshots"
        }
    }

    var icon: String {
        switch self {
        case .info: "info.circle.fill"
        case .system: "cpu"
        case .display: "display"
        case .drives: "internaldrive.fill"
        case .network: "network"
        case .snapshots: "clock.arrow.circlepath"
        }
    }

    var tint: Color {
        switch self {
        case .info: .blue
        case .system: .gray
        case .display: .indigo
        case .drives: .teal
        case .network: .green
        case .snapshots: .purple
        }
    }
}

struct VMSettingsView: View {
    @ObservedObject var store: HarborStore
    let machineID: String
    @Environment(\.dismiss) private var dismiss

    @State private var section: SettingsSection = .info
    @State private var iconOverride: GuestOSHint?
    @State private var vmName = ""
    @State private var descriptionText = ""
    @State private var cores = 2
    @State private var memoryMiB = 4096
    @State private var autostart = false
    @State private var displayKind = "spice"
    @State private var videoModel = "virtio"
    @State private var accel3d = false
    @State private var networkModel = "virtio"

    @State private var snapshots: [VMSnapshot] = []
    @State private var loadingSnapshots = false
    @State private var newSnapshotName = ""
    @State private var newSnapshotDesc = ""
    @State private var showAddDisk = false
    @State private var newDiskSizeGiB = 32
    @State private var newDiskBus = "virtio"

    @State private var saving = false
    @State private var localError: String?

    private var vm: Machine? {
        store.machines.first { $0.id == machineID }
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                List(SettingsSection.allCases, selection: $section) { item in
                    Label {
                        Text(item.title)
                    } icon: {
                        Image(systemName: item.icon)
                            .foregroundStyle(item.tint)
                    }
                    .tag(item)
                }
                .listStyle(.sidebar)
                .navigationSplitViewColumnWidth(min: 170, ideal: 185, max: 210)
            } detail: {
                if let vm {
                    VStack(spacing: 0) {
                        if !vm.stopped && (section == .system || section == .display || section == .network) {
                            HStack(spacing: 8) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(.orange)
                                Text("Shut down the virtual machine before changing hardware settings.")
                                    .font(.caption)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.orange.opacity(0.1))
                            Divider()
                        }
                        detailContent(for: vm)
                    }
                } else {
                    ContentUnavailableView("Virtual Machine Not Found", systemImage: "desktopcomputer")
                }
            }

            Divider()

            HStack {
                if let localError {
                    Label(localError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { saveChanges() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || vm == nil || vmName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 740, height: 510)
        .onAppear { loadFromVM() }
        .sheet(isPresented: $showAddDisk) { addDiskSheet }
    }

    @ViewBuilder
    private func detailContent(for vm: Machine) -> some View {
        switch section {
        case .info:
            Form {
                Section("General") {
                    TextField("Name", text: $vmName)
                        .disabled(!vm.stopped)
                    HStack {
                        OSBadgeView(hint: iconOverride ?? .infer(from: vmName, description: descriptionText), size: 32)
                        Picker("OS Icon", selection: $iconOverride) {
                            Text("Automatic").tag(nil as GuestOSHint?)
                            Divider()
                            ForEach(GuestOSHint.allCases) { hint in
                                Text(hint.title).tag(Optional(hint))
                            }
                        }
                    }
                    TextField("Notes", text: $descriptionText, axis: .vertical)
                        .lineLimit(3...6)
                }
                Section("Overview") {
                    LabeledContent("Architecture", value: vm.arch)
                    LabeledContent("Firmware", value: vm.firmware.uppercased())
                    LabeledContent("Status", value: vm.status)
                }
            }
            .formStyle(.grouped)

        case .system:
            Form {
                Section("Processor and Memory") {
                    Stepper("CPU Cores: \(cores)", value: $cores, in: 1...64)
                        .disabled(!vm.stopped)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Memory (MiB)")
                            Spacer()
                            TextField("", value: $memoryMiB, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 96)
                                .multilineTextAlignment(.trailing)
                                .disabled(!vm.stopped)
                        }
                        HStack(spacing: 6) {
                            ForEach([2048, 4096, 8192, 16384, 32768], id: \.self) { preset in
                                Button("\(preset / 1024) GiB") { memoryMiB = preset }
                                    .controlSize(.small)
                                    .buttonStyle(.bordered)
                                    .tint(memoryMiB == preset ? .accentColor : .secondary)
                                    .disabled(!vm.stopped)
                            }
                        }
                    }
                }
                Section("Startup") {
                    Toggle("Start automatically when the host boots", isOn: $autostart)
                }
            }
            .formStyle(.grouped)

        case .display:
            Form {
                Section("Display Settings") {
                    Picker("Display Protocol", selection: $displayKind) {
                        Text("SPICE (Recommended)").tag("spice")
                        Text("VNC").tag("vnc")
                    }
                    .disabled(!vm.stopped)

                    Picker("Emulated Graphics Card", selection: $videoModel) {
                        Text("VirtIO GPU").tag("virtio")
                        Text("QXL").tag("qxl")
                        Text("VGA").tag("vga")
                        Text("Bochs").tag("bochs")
                    }
                    .disabled(!vm.stopped || accel3d)

                    Toggle("OpenGL Acceleration (VirGL)", isOn: $accel3d)
                        .disabled(!vm.stopped)
                        .onChange(of: accel3d) { _, enabled in
                            if enabled { videoModel = "virtio" }
                        }

                    if accel3d {
                        Text("Requires a VirtIO GPU and the VirGL driver in the guest OS.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

        case .drives:
            Form {
                Section("CD/DVD Drives") {
                    if vm.cdromDrives.isEmpty {
                        Text("This virtual machine has no CD/DVD drive.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(vm.cdromDrives) { cd in
                            HStack {
                                Image(systemName: "opticaldiscdrive.fill")
                                    .foregroundStyle(cd.hasMedia ? Color.accentColor : .secondary)
                                VStack(alignment: .leading) {
                                    Text("CD/DVD (\(cd.target))")
                                    Text(cd.mediaLabel)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if cd.hasMedia {
                                    Button("Eject") {
                                        store.ejectCDROM(vm, target: cd.target)
                                    }
                                    .controlSize(.small)
                                }
                                Menu("Browse…") {
                                    Button("Choose ISO from This Mac…") {
                                        store.pickAndMountLocalISO(for: vm, target: cd.target)
                                    }
                                    if !store.hostISOs.isEmpty {
                                        Divider()
                                        ForEach(store.hostISOs) { iso in
                                            Button(iso.name) {
                                                store.insertHostISO(vm, target: cd.target, isoName: iso.name)
                                            }
                                        }
                                    }
                                }
                                .controlSize(.small)
                                .fixedSize()
                            }
                        }
                    }
                }

                Section {
                    if vm.hardDrives.isEmpty {
                        Text("No hard disks")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(vm.hardDrives) { disk in
                            HStack {
                                Image(systemName: "internaldrive.fill")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(disk.sourceLabel.isEmpty ? disk.target : disk.sourceLabel)
                                    Text("\(disk.target) • \(disk.bus.uppercased()) • \(disk.format.uppercased())")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !disk.formattedSize.isEmpty {
                                    Text(disk.formattedSize)
                                        .foregroundStyle(.secondary)
                                }
                                Button(role: .destructive) {
                                    removeDisk(vm: vm, disk: disk)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .disabled(!vm.stopped || saving)
                                .help("Remove Disk")
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Hard Disks")
                        Spacer()
                        Button {
                            showAddDisk = true
                        } label: {
                            Label("New Disk…", systemImage: "plus")
                        }
                        .controlSize(.small)
                        .disabled(!vm.stopped)
                    }
                }
            }
            .formStyle(.grouped)

        case .network:
            Form {
                if let net = vm.networks.first {
                    Section("Network Adapter") {
                        LabeledContent("Type", value: net.typeLabel)
                        if !net.source.isEmpty {
                            LabeledContent("Network", value: net.source)
                        }
                        if !net.mac.isEmpty {
                            LabeledContent("MAC Address", value: net.mac)
                        }
                        Picker("Emulated Network Card", selection: $networkModel) {
                            Text("VirtIO (High Performance)").tag("virtio")
                            Text("Intel e1000e").tag("e1000e")
                            Text("Intel e1000").tag("e1000")
                            Text("Realtek RTL8139").tag("rtl8139")
                        }
                        .disabled(!vm.stopped)
                    }
                } else {
                    Section("Network") {
                        Text("This virtual machine has no network interfaces.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

        case .snapshots:
            Form {
                Section("New Snapshot") {
                    TextField("Snapshot Name", text: $newSnapshotName, prompt: Text("clean-install"))
                    TextField("Description (Optional)", text: $newSnapshotDesc)
                    HStack {
                        Spacer()
                        Button("Create Snapshot") {
                            createSnapshot(vm: vm)
                        }
                        .disabled(saving || newSnapshotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("Saved Snapshots") {
                    if loadingSnapshots {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else if snapshots.isEmpty {
                        Text("No snapshots yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(snapshots) { snap in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(snap.name).fontWeight(.medium)
                                    Text([snap.formattedDate, snap.status, snap.description].filter { !$0.isEmpty }.joined(separator: " • "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Restore") {
                                    revertSnapshot(vm: vm, snap: snap)
                                }
                                .controlSize(.small)
                                .disabled(saving)
                                Button(role: .destructive) {
                                    deleteSnapshot(vm: vm, snap: snap)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .disabled(saving)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .task(id: section) {
                if section == .snapshots { await loadSnapshots(vm: vm) }
            }
        }
    }

    private var addDiskSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Disk").font(.title3.bold())
            Form {
                TextField("Size (GiB)", value: $newDiskSizeGiB, format: .number)
                Picker("Interface", selection: $newDiskBus) {
                    Text("VirtIO").tag("virtio")
                    Text("SATA").tag("sata")
                    Text("SCSI").tag("scsi")
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { showAddDisk = false }
                Button("Create") {
                    guard let vm else { return }
                    showAddDisk = false
                    saving = true
                    localError = nil
                    Task {
                        defer { saving = false }
                        do {
                            try await store.addDisk(vm, sizeGiB: max(1, newDiskSizeGiB), bus: newDiskBus)
                        } catch {
                            localError = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newDiskSizeGiB < 1)
            }
        }
        .padding(20)
        .frame(width: 360, height: 220)
    }

    // MARK: - Actions

    private func loadFromVM() {
        guard let vm else { return }
        iconOverride = vm.iconOverride.flatMap(GuestOSHint.init(rawValue:))
        vmName = vm.name
        descriptionText = vm.description
        cores = vm.vcpus
        memoryMiB = vm.memoryMiB
        autostart = vm.autostart
        displayKind = vm.displayKind ?? "spice"
        videoModel = vm.videoModel
        accel3d = vm.accel3d
        networkModel = vm.networks.first?.model ?? "virtio"
    }

    private func saveChanges() {
        guard let vm else { return }
        saving = true
        localError = nil
        Task {
            defer { saving = false }
            do {
                let trimmedName = vmName.trimmingCharacters(in: .whitespacesAndNewlines)
                if vm.stopped && !trimmedName.isEmpty && trimmedName != vm.name {
                    let _: String? = try await store.connection.call("rename", [vm.id, trimmedName])
                }
                var update = MachineConfigUpdate()
                if iconOverride != vm.iconOverride.flatMap(GuestOSHint.init(rawValue:)) {
                    update.iconOverride = iconOverride?.rawValue ?? ""
                }
                if descriptionText != vm.description { update.description = descriptionText }
                if autostart != vm.autostart { update.autostart = autostart }
                if vm.stopped {
                    if cores != vm.vcpus { update.vcpus = cores }
                    if memoryMiB != vm.memoryMiB { update.memoryMiB = memoryMiB }
                    if displayKind != (vm.displayKind ?? "spice") || videoModel != vm.videoModel || accel3d != vm.accel3d {
                        update.displayKind = displayKind
                        update.videoModel = videoModel
                        update.accel3d = accel3d
                    }
                    if let currentNet = vm.networks.first?.model, networkModel != currentNet {
                        update.networkModel = networkModel
                    }
                }
                try await store.configure(vm, update: update)
                dismiss()
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func removeDisk(vm: Machine, disk: DiskInfo) {
        saving = true
        localError = nil
        Task {
            defer { saving = false }
            do {
                try await store.removeDisk(vm, target: disk.target, deleteVolume: false)
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func loadSnapshots(vm: Machine) async {
        loadingSnapshots = true
        defer { loadingSnapshots = false }
        do {
            snapshots = try await store.fetchSnapshots(vm)
        } catch {
            localError = error.localizedDescription
        }
    }

    private func createSnapshot(vm: Machine) {
        let name = newSnapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        saving = true
        localError = nil
        Task {
            defer { saving = false }
            do {
                try await store.createSnapshot(vm, name: name, description: newSnapshotDesc)
                newSnapshotName = ""
                newSnapshotDesc = ""
                await loadSnapshots(vm: vm)
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func revertSnapshot(vm: Machine, snap: VMSnapshot) {
        saving = true
        localError = nil
        Task {
            defer { saving = false }
            do {
                try await store.revertSnapshot(vm, name: snap.name)
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func deleteSnapshot(vm: Machine, snap: VMSnapshot) {
        saving = true
        localError = nil
        Task {
            defer { saving = false }
            do {
                try await store.deleteSnapshot(vm, name: snap.name)
                await loadSnapshots(vm: vm)
            } catch {
                localError = error.localizedDescription
            }
        }
    }
}
