import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum WizardStep: Int, CaseIterable {
    case os, bootImage, hardware, storage, summary

    var title: LocalizedStringKey {
        switch self {
        case .os: "Operating System"
        case .bootImage: "Boot Image"
        case .hardware: "Hardware"
        case .storage: "Storage"
        case .summary: "Summary"
        }
    }
}

struct VMWizardView: View {
    @ObservedObject var store: HarborStore
    @Environment(\.dismiss) private var dismiss

    @State private var step: WizardStep = .os
    @State private var osHint: GuestOSHint = .linux
    @State private var localISO: URL?
    @State private var selectedHostISO: String?
    @State private var dropTargeted = false
    @State private var cores = 2
    @State private var memoryMiB = 4096
    @State private var diskGiB = 32
    @State private var graphics = "spice"
    @State private var accelerated = false
    @State private var vmName = ""
    @State private var startImmediately = true

    var body: some View {
        VStack(spacing: 0) {
            // Top UTM-style step header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(step.title)
                        .font(.title2.bold())
                    Text("Step \(step.rawValue + 1) of \(WizardStep.allCases.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                OSBadgeView(hint: osHint, size: 36)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            // Step content
            Group {
                switch step {
                case .os: osStep
                case .bootImage: bootImageStep
                case .hardware: hardwareStep
                case .storage: storageStep
                case .summary: summaryStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Bottom wizard navigation bar
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if step != .os {
                    Button("Back") {
                        if let prev = WizardStep(rawValue: step.rawValue - 1) {
                            withAnimation(.easeInOut(duration: 0.15)) { step = prev }
                        }
                    }
                }
                if step != .summary {
                    Button("Continue") {
                        if let next = WizardStep(rawValue: step.rawValue + 1) {
                            if next == .summary && vmName.isEmpty {
                                vmName = suggestedName()
                            }
                            withAnimation(.easeInOut(duration: 0.15)) { step = next }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(startImmediately ? "Create and Start" : "Create") {
                        submit()
                    }
                    .accessibilityIdentifier("submitForm")
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(vmName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 580, height: 470)
        .task {
            await store.refreshISOs()
        }
    }

    // MARK: - Step 1: OS Selection (UTM cards)

    private var osStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose an operating system to use its recommended settings.")
                .font(.callout)
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                osTile(.windows, subtitle: "UEFI, Hyper-V, 4 CPUs, 8 GiB RAM, 64 GiB disk")
                osTile(.linux, subtitle: "VirtIO, 2 CPUs, 4 GiB RAM, 32 GiB disk")
                osTile(.bsd, subtitle: "VirtIO, 2 CPUs, 2 GiB RAM, 24 GiB disk")
                osTile(.other, subtitle: "Basic QEMU/KVM configuration")
            }
            Spacer()
        }
        .padding(24)
    }

    private func osTile(_ hint: GuestOSHint, subtitle: LocalizedStringKey) -> some View {
        let selected = osHint == hint
        return Button {
            applyPreset(hint)
            withAnimation(.easeInOut(duration: 0.15)) { step = .bootImage }
        } label: {
            HStack(spacing: 14) {
                OSBadgeView(hint: hint, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(hint.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                }
                Spacer()
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: selected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func applyPreset(_ hint: GuestOSHint) {
        osHint = hint
        switch hint {
        case .windows:
            cores = 4
            memoryMiB = 8192
            diskGiB = 64
            graphics = "spice"
        case .linux, .ubuntu, .debian, .fedora, .archlinux:
            cores = 2
            memoryMiB = 4096
            diskGiB = 32
            graphics = "spice"
        case .bsd:
            cores = 2
            memoryMiB = 2048
            diskGiB = 24
            graphics = "spice"
        case .macos, .other:
            cores = 2
            memoryMiB = 4096
            diskGiB = 32
            graphics = "spice"
        }
    }

    // MARK: - Step 2: Boot ISO (Drag & Drop or Library)

    private var bootImageStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        dropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                        style: StrokeStyle(lineWidth: dropTargeted ? 2 : 1.5, dash: [6, 5])
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(dropTargeted ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
                    )

                VStack(spacing: 10) {
                    Image(systemName: localISO != nil || selectedHostISO != nil ? "opticaldisc.fill" : "opticaldiscdrive")
                        .font(.system(size: 34))
                        .foregroundStyle(localISO != nil || selectedHostISO != nil ? Color.accentColor : .secondary)

                    if let localISO {
                        Text(localISO.lastPathComponent)
                            .font(.headline)
                        Button("Clear") { self.localISO = nil }
                            .controlSize(.small)
                    } else if let selectedHostISO {
                        Text(selectedHostISO)
                            .font(.headline)
                        Text("This image is already on the host.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Clear") { self.selectedHostISO = nil }
                            .controlSize(.small)
                    } else {
                        Text("Drop an ISO image here or choose a file")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Browse…") { pickISO() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(20)
            }
            .frame(height: 170)
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                handleDrop(providers)
            }

            if !store.hostISOs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Or choose an image from the library:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: Binding(
                        get: { selectedHostISO ?? "" },
                        set: { value in
                            if value.isEmpty {
                                selectedHostISO = nil
                            } else {
                                localISO = nil
                                selectedHostISO = value
                            }
                        }
                    )) {
                        Text("None Selected").tag("")
                        ForEach(store.hostISOs) { iso in
                            Text(iso.size.isEmpty ? iso.name : "\(iso.name) (\(iso.size))").tag(iso.name)
                        }
                    }
                    .labelsHidden()
                }
            }

            Text("You can continue without an ISO and mount one later from the virtual machine details.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(24)
    }

    // MARK: - Step 3: Hardware

    private var hardwareStep: some View {
        Form {
            Section("Processor and Memory") {
                Stepper("CPU Cores: \(cores)", value: $cores, in: 1...32)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Memory")
                        Spacer()
                        Text(Machine.formattedMemory(memoryMiB))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(memoryMiB) },
                            set: { memoryMiB = max(1024, Int(($0 / 1024).rounded()) * 1024) }
                        ),
                        in: 1024...32768,
                        step: 1024
                    )
                    HStack(spacing: 6) {
                        ForEach([2048, 4096, 8192, 16384], id: \.self) { preset in
                            Button("\(preset / 1024) GiB") { memoryMiB = preset }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                                .tint(memoryMiB == preset ? .accentColor : .secondary)
                        }
                    }
                }
            }
            Section("Display") {
                Picker("Protocol", selection: $graphics) {
                    Text("SPICE (Recommended)").tag("spice")
                    Text("VNC").tag("vnc")
                }
                Toggle("OpenGL Acceleration (VirGL)", isOn: $accelerated)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Step 4: Storage

    private var storageStep: some View {
        Form {
            Section("Disk Size") {
                HStack {
                    Text("Capacity")
                    Spacer()
                    TextField("", value: $diskGiB, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .multilineTextAlignment(.trailing)
                    Text("GiB").foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(get: { Double(diskGiB) }, set: { diskGiB = Int($0.rounded()) }),
                    in: 8...512,
                    step: 8
                )
                HStack(spacing: 6) {
                    ForEach([16, 32, 64, 128, 256], id: \.self) { preset in
                        Button("\(preset) GiB") { diskGiB = preset }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .tint(diskGiB == preset ? .accentColor : .secondary)
                    }
                }
                Text("The QCOW2 disk uses more host storage as data is written to it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Step 5: Summary

    private var summaryStep: some View {
        Form {
            Section("Name") {
                TextField("Virtual Machine Name", text: $vmName)
            }
            Section("Configuration") {
                LabeledContent("OS", value: osHint.title)
                LabeledContent("Processor", value: String(localized: "\(cores) vCPUs"))
                LabeledContent("Memory", value: Machine.formattedMemory(memoryMiB))
                LabeledContent("Disk", value: String(localized: "\(diskGiB) GiB (QCOW2)"))
                LabeledContent("Display", value: graphics.uppercased() + (accelerated ? " • 3D VirGL" : ""))
                LabeledContent("Boot ISO", value: localISO?.lastPathComponent ?? selectedHostISO ?? String(localized: "No Image"))
            }
            Section {
                Toggle("Start after creation", isOn: $startImmediately)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Helpers

    private func pickISO() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.prompt = String(localized: "Choose")
        if picker.runModal() == .OK, let url = picker.url {
            localISO = url
            selectedHostISO = nil
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                Task { @MainActor in
                    localISO = url
                    selectedHostISO = nil
                }
            } else if let url = item as? URL {
                Task { @MainActor in
                    localISO = url
                    selectedHostISO = nil
                }
            }
        }
        return true
    }

    private func suggestedName() -> String {
        let source = localISO?.lastPathComponent ?? selectedHostISO
        let base = source.map { ($0 as NSString).deletingPathExtension } ?? osHint.title
        let name = base.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return name.isEmpty ? "VM" : name
    }

    private func submit() {
        let finalName = vmName.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
        store.createVM(
            name: finalName,
            osHint: osHint,
            cores: cores,
            memoryMiB: memoryMiB,
            diskGiB: max(1, diskGiB),
            graphics: graphics,
            accelerated: accelerated,
            localISO: localISO,
            existingHostISO: selectedHostISO,
            startImmediately: startImmediately
        )
    }
}
