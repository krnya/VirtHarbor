import AppKit
import SwiftUI

struct VMDetailsView: View {
    @ObservedObject var store: HarborStore
    let vm: Machine

    @State private var hoverPlay = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                heroPreview
                headerRow
                specsCard
                drivesCard
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: "\(vm.id)-\(vm.state)") {
            if vm.running {
                await store.refreshScreenshot(for: vm.id)
            }
            await store.refreshISOs()
        }
    }

    // MARK: - Hero Preview (UTM style)

    private var heroPreview: some View {
        Color.clear
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 330)
            .background(LinearGradient(
                colors: [Color(white: 0.12), Color(white: 0.06)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
            .overlay { heroControls }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onHover { hoverPlay = $0 }
            .onTapGesture {
                if store.online { store.openOrStart(vm) }
            }
    }

    private var heroControls: some View {
        ZStack {
            if vm.running, let screenshot = store.screenshots[vm.id] {
                Image(nsImage: screenshot)
                    .resizable()
                    .scaledToFit()
                    .overlay(Color.black.opacity(hoverPlay ? 0.25 : 0.12))
            }

            // Center UTM Play / Open button
            Button {
                store.openOrStart(vm)
            } label: {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 72, height: 72)
                        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                    Image(systemName: "play.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: 2)
                }
                .scaleEffect(hoverPlay ? 1.07 : 1.0)
                .animation(.easeOut(duration: 0.16), value: hoverPlay)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(vm.running ? "Open Display" : vm.paused ? "Resume" : "Start")
            .accessibilityIdentifier("heroPlayButton")
            .help(vm.running ? "Open the virtual machine display" : vm.paused ? "Resume and open the display" : "Start the virtual machine")
            .disabled(!store.online)

            // Status pill in top-left corner
            VStack {
                HStack {
                    statusPill
                    Spacer()
                    if vm.running {
                        Button {
                            store.openOrStart(vm)
                        } label: {
                            Label("Open Display", systemImage: "macwindow")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                    }
                }
                .padding(14)
                Spacer()
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(vm.running ? Color.green : vm.paused ? Color.orange : Color.secondary)
                .frame(width: 8, height: 8)
            Text(vm.status)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.black.opacity(0.45), in: Capsule())
    }

    // MARK: - Title & Quick Actions Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 14) {
            OSBadgeView(hint: vm.osHint, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                Text(vm.name)
                    .font(.title2.bold())
                    .textSelection(.enabled)
                if !vm.description.isEmpty {
                    Text(vm.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else {
                    Text(vm.formattedHardwareSummary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if vm.running {
                HStack(spacing: 8) {
                    Button {
                        store.openOrStart(vm)
                    } label: {
                        Label("Open Display", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.online)

                    Button {
                        store.pause(vm)
                    } label: {
                        Image(systemName: "pause.fill")
                    }
                    .help("Pause")
                    .disabled(!store.online)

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
                        Divider()
                        Button(role: .destructive) {
                            store.forceStop(vm)
                        } label: {
                            Label("Force Shut Down", systemImage: "stop.circle")
                        }
                    } label: {
                        Image(systemName: "power")
                    }
                    .menuIndicator(.hidden)
                    .help("Power")
                    .disabled(!store.online)
                }
            } else if vm.paused {
                HStack(spacing: 8) {
                    Button {
                        store.openOrStart(vm)
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.online)

                    Button(role: .destructive) {
                        store.forceStop(vm)
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .disabled(!store.online)
                }
            } else {
                HStack(spacing: 8) {
                    Button {
                        store.openOrStart(vm)
                    } label: {
                        Label("Start", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.online)

                    Button {
                        store.editingMachineID = vm.id
                    } label: {
                        Label("Edit", systemImage: "slider.horizontal.3")
                    }
                    .disabled(!store.online)
                }
            }
        }
    }

    // MARK: - UTM Specs Table

    private var specsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            specRow(icon: "circle.inset.filled", title: "Status", value: vm.status)
            Divider().padding(.leading, 34)
            specRow(icon: "cpu", title: "Architecture", value: vm.arch)
            Divider().padding(.leading, 34)
            specRow(
                icon: "desktopcomputer",
                title: "System",
                value: [vm.machine.isEmpty ? "QEMU KVM" : vm.machine, vm.firmware.uppercased()].joined(separator: " • ")
            )
            Divider().padding(.leading, 34)
            specRow(icon: "square.stack.3d.up", title: "Processor", value: vm.formattedCPUCount)
            Divider().padding(.leading, 34)
            specRow(icon: "memorychip", title: "Memory", value: vm.formattedMemory)
            Divider().padding(.leading, 34)
            specRow(icon: "display", title: "Display", value: vm.displaySummary)
            if let net = vm.networks.first {
                Divider().padding(.leading, 34)
                let netLabel = [net.source.isEmpty ? net.typeLabel : net.source, net.model].filter { !$0.isEmpty }.joined(separator: " • ")
                specRow(icon: "network", title: "Network", value: netLabel)
            }
            if vm.totalStorageBytes > 0 {
                Divider().padding(.leading, 34)
                specRow(icon: "internaldrive", title: "Storage", value: vm.formattedTotalStorage)
            }
        }
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func specRow(icon: String, title: LocalizedStringKey, value: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .fontWeight(.medium)
                .textSelection(.enabled)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - UTM Drives & Inline CD/DVD Section

    private var drivesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Drives")
                    .font(.headline)
                Spacer()
                Button {
                    store.editingMachineID = vm.id
                } label: {
                    Text("Configure Drives…")
                        .font(.caption)
                }
                .buttonStyle(.link)
                .disabled(!store.online)
            }

            VStack(spacing: 0) {
                if vm.cdromDrives.isEmpty && vm.hardDrives.isEmpty {
                    Text("No drives attached")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(Array(vm.cdromDrives.enumerated()), id: \.element.id) { idx, cd in
                        if idx > 0 { Divider().padding(.leading, 38) }
                        cdromRow(cd)
                    }
                    if !vm.cdromDrives.isEmpty && !vm.hardDrives.isEmpty {
                        Divider().padding(.leading, 38)
                    }
                    ForEach(Array(vm.hardDrives.enumerated()), id: \.element.id) { idx, disk in
                        if idx > 0 { Divider().padding(.leading, 38) }
                        hardDriveRow(disk)
                    }
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    private func cdromRow(_ cd: DiskInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "opticaldiscdrive.fill")
                .frame(width: 20)
                .foregroundStyle(cd.hasMedia ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("CD/DVD (\(cd.target))")
                    .font(.callout.weight(.medium))
                Text(cd.mediaLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if cd.hasMedia {
                Button("Eject") {
                    store.ejectCDROM(vm, target: cd.target)
                }
                .controlSize(.small)
                .disabled(!store.online)
            }
            Menu("Browse…") {
                Button {
                    store.pickAndMountLocalISO(for: vm, target: cd.target)
                } label: {
                    Label("Choose ISO from This Mac…", systemImage: "folder")
                }
                if !store.hostISOs.isEmpty {
                    Divider()
                    Section("Images in Library") {
                        ForEach(store.hostISOs) { iso in
                            Button(iso.name) {
                                store.insertHostISO(vm, target: cd.target, isoName: iso.name)
                            }
                        }
                    }
                }
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(!store.online)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func hardDriveRow(_ disk: DiskInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "internaldrive.fill")
                .frame(width: 20)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(disk.sourceLabel.isEmpty ? disk.target : disk.sourceLabel)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text([disk.bus.uppercased(), disk.format.uppercased(), disk.target].filter { !$0.isEmpty }.joined(separator: " • "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !disk.formattedSize.isEmpty {
                Text(disk.formattedSize)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
