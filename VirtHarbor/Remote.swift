import AppKit
import Foundation
import SwiftUI

struct DiskInfo: Identifiable, Codable, Hashable, Sendable {
    var id: String { target }
    let target: String
    let device: String      // "disk" | "cdrom"
    let bus: String
    let format: String
    let sourcePath: String
    let sourceLabel: String
    let sizeBytes: Int64?

    var isCDROM: Bool { device == "cdrom" }
    var hasMedia: Bool { !sourcePath.isEmpty }
    var mediaLabel: String { hasMedia ? sourceLabel : String(localized: "Empty") }

    var formattedSize: String {
        guard let sizeBytes, sizeBytes > 0 else { return "" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB, .useTB]
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: sizeBytes)
    }
}

struct NetworkInfo: Identifiable, Codable, Hashable, Sendable {
    var id: String { mac.isEmpty ? "\(type)-\(source)-\(model)" : mac }
    let type: String
    let source: String
    let model: String
    let mac: String

    var typeLabel: String {
        switch type {
        case "network": String(localized: "Virtual Network")
        case "bridge": String(localized: "Bridge")
        case "direct": String(localized: "Direct Connection")
        case "user": String(localized: "User Networking")
        default: type
        }
    }
}

struct HostISO: Identifiable, Codable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let path: String
    let size: String
}

struct VMSnapshot: Identifiable, Codable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let createdAt: Int
    let state: String
    let description: String

    var status: String { Machine.statusLabel(for: state) }

    var formattedDate: String {
        guard createdAt > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(createdAt))
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

enum GuestOSHint: String, CaseIterable, Identifiable, Sendable {
    case windows, linux, ubuntu, debian, fedora, archlinux, macos, bsd, other
    var id: String { rawValue }

    var title: String {
        switch self {
        case .windows: "Windows"
        case .linux: "Linux"
        case .ubuntu: "Ubuntu"
        case .debian: "Debian"
        case .fedora: "Fedora"
        case .archlinux: "Arch Linux"
        case .macos: "macOS"
        case .bsd: "BSD"
        case .other: String(localized: "Other OS")
        }
    }

    var symbolName: String? {
        switch self {
        case .windows: "square.grid.2x2.fill"
        case .linux, .ubuntu, .debian, .fedora, .archlinux: nil
        case .macos: "laptopcomputer"
        case .bsd: "server.rack"
        case .other: "desktopcomputer"
        }
    }

    var accentColor: Color {
        switch self {
        case .windows: .blue
        case .linux, .ubuntu, .debian, .fedora, .archlinux: .white
        case .macos: .indigo
        case .bsd: .red
        case .other: .gray
        }
    }

    static func infer(from name: String, description: String = "") -> GuestOSHint {
        let haystack = (name + " " + description).lowercased()
        if haystack.contains("mac") || haystack.contains("osx") || haystack.contains("darwin") { return .macos }
        if haystack.contains("win") { return .windows }
        if haystack.contains("bsd") || haystack.contains("pfsense") || haystack.contains("opnsense") { return .bsd }
        if ["ubuntu", "debian", "fedora", "arch", "linux", "centos", "rocky", "alma", "alpine", "nixos", "mint", "kali", "suse", "gentoo", "pop"]
            .contains(where: { haystack.contains($0) }) {
            return .linux
        }
        return .other
    }
}

struct Machine: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let state: String
    let description: String
    let vcpus: Int
    let memoryMiB: Int
    let arch: String
    let machine: String
    let firmware: String
    let displayKind: String?
    let videoModel: String
    let accel3d: Bool
    let autostart: Bool
    let disks: [DiskInfo]
    let networks: [NetworkInfo]

    var stopped: Bool { state == "shut off" || state == "shutoff" }
    var running: Bool { state == "running" || state == "idle" }
    var paused: Bool { state == "paused" }
    var busyState: Bool { state == "in shutdown" }

    var status: String { Self.statusLabel(for: state) }

    static func statusLabel(for state: String) -> String {
        switch state {
        case "running", "idle": String(localized: "Running")
        case "shut off", "shutoff": String(localized: "Stopped")
        case "paused": String(localized: "Paused")
        case "in shutdown", "shutdown": String(localized: "Shutting Down")
        case "crashed": String(localized: "Crashed")
        case "pmsuspended": String(localized: "Suspended")
        case "disk-snapshot": String(localized: "Disk Snapshot")
        case "blocked": String(localized: "Blocked")
        case "no state", "nostate": String(localized: "Unknown State")
        default: state
        }
    }

    var iconOverride: String? = nil
    var guestKind: String? = nil
    var osInfoID: String? = nil

    var osHint: GuestOSHint {
        iconOverride.flatMap(GuestOSHint.init(rawValue:)) ?? GuestOSHint.infer(from: name, description: description)
    }

    var formattedMemory: String { Self.formattedMemory(memoryMiB) }

    static func formattedMemory(_ memoryMiB: Int) -> String {
        if memoryMiB >= 1024, memoryMiB % 1024 == 0 {
            return String(localized: "\(memoryMiB / 1024) GiB")
        }
        if memoryMiB >= 1024 {
            let amount = (Double(memoryMiB) / 1024).formatted(.number.precision(.fractionLength(1)))
            return String(localized: "\(amount) GiB")
        }
        return String(localized: "\(memoryMiB) MiB")
    }

    var formattedSpecsSubtitle: String {
        if running || paused { return String(localized: "\(status) • \(formattedMemory)") }
        return formattedHardwareSummary
    }

    var formattedCPUCount: String { String(localized: "\(vcpus) vCPUs") }

    var formattedHardwareSummary: String {
        String(localized: "\(arch) • \(formattedCPUCount) • \(formattedMemory)")
    }

    var cdromDrives: [DiskInfo] { disks.filter(\.isCDROM) }
    var hardDrives: [DiskInfo] { disks.filter { !$0.isCDROM } }

    var displaySummary: String {
        guard let displayKind else { return String(localized: "None") }
        let proto = displayKind.uppercased()
        let extra = accel3d ? " • 3D VirGL" : ""
        return "\(proto) (\(videoModel))\(extra)"
    }

    var totalStorageBytes: Int64 {
        hardDrives.compactMap(\.sizeBytes).reduce(0, +)
    }

    var formattedTotalStorage: String {
        guard totalStorageBytes > 0 else { return "—" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useTB, .useMB]
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: totalStorageBytes)
    }
}

struct MachineConfigUpdate: Encodable, Sendable {
    var iconOverride: String?
    var description: String?
    var autostart: Bool?
    var vcpus: Int?
    var memoryMiB: Int?
    var displayKind: String?
    var videoModel: String?
    var accel3d: Bool?
    var networkModel: String?
}

struct Connection: Codable, Equatable, Sendable {
    var host = ""
    var user = ""
    var port = ""

    var valid: Bool {
        SSHAddress.host(host) != nil
            && (user.isEmpty || SSHAddress.isUser(user))
            && (port.isEmpty || Int(port).map(SSHAddress.isPort) == true)
    }

    func call<T: Decodable & Sendable>(
        _ operation: String,
        _ arguments: [String] = [],
        input: URL? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> T {
        try await Task.detached {
            guard valid, let host = SSHAddress.host(host),
                  let script = Bundle.main.url(forResource: "host", withExtension: "py") else {
                throw HarborError(String(localized: "Could not connect to the host."))
            }
            let source = try String(contentsOf: script, encoding: .utf8)
            let command = (["python3", "-c", source, operation] + arguments)
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: " ")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            var options = [
                "-T", "-a",
                "-oBatchMode=yes",
                "-oStrictHostKeyChecking=accept-new",
                "-oConnectTimeout=10",
                "-oServerAliveInterval=15",
                "-oServerAliveCountMax=2",
            ]
            if !user.isEmpty { options += ["-l", user] }
            if !port.isEmpty { options += ["-p", port] }
            process.arguments = options + ["--", host, command]

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            defer { try? FileManager.default.removeItem(at: dir) }

            func output(_ name: String) throws -> FileHandle {
                let url = dir.appendingPathComponent(name)
                try Data().write(to: url)
                return try FileHandle(forUpdating: url)
            }
            let stdout = try output("output")
            let stderr = try output("error")
            defer { try? stdout.close(); try? stderr.close() }
            process.standardOutput = stdout
            process.standardError = stderr

            let file = try input.map(FileHandle.init(forReadingFrom:))
            defer { try? file?.close() }
            process.standardInput = file ?? FileHandle.nullDevice
            let size = try file?.seekToEnd() ?? 0
            try file?.seek(toOffset: 0)

            try process.run()
            if let file, size > 0 {
                while process.isRunning {
                    progress?(Double(try file.offset()) / Double(size))
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
            process.waitUntilExit()
            try stdout.seek(toOffset: 0)
            let response = try stdout.readToEnd() ?? Data()
            guard process.terminationStatus == 0 else {
                if let failure = try? JSONDecoder().decode(HostFailure.self, from: response) {
                    throw HarborError(failure.message)
                }
                try stderr.seek(toOffset: 0)
                let diagnostic = String(decoding: try stderr.readToEnd() ?? Data(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if diagnostic.isEmpty {
                    throw HarborError(String(localized: "The operation exited with status \(process.terminationStatus)."))
                }
                throw HarborError(String(localized: "Could not complete the remote operation.\n\n\(diagnostic)"))
            }
            return try JSONDecoder().decode(T.self, from: response)
        }.value
    }

    func fetchScreenshot(machineID: String) async -> NSImage? {
        guard let b64: String? = try? await call("screenshot", [machineID]),
              let b64,
              let data = Data(base64Encoded: b64) else {
            return nil
        }
        return NSImage(data: data)
    }
}

private struct HostFailure: Decodable {
    let code: String
    let detail: String
    let cleanupFailures: [String]

    var message: String {
        let explanation: String
        switch code {
        case "missingDRM":
            explanation = String(localized: "The host has no DRM render node for OpenGL acceleration.")
        case "missingEGL":
            explanation = String(localized: "The host could not load the EGL library for OpenGL.\n\n\(detail)")
        case "invalidDisplay":
            explanation = String(localized: "The display mode is invalid.")
        case "unsupportedDisplay":
            explanation = String(localized: "This virtual machine uses an unsupported display configuration.")
        case "missingConsole":
            explanation = String(localized: "No SPICE or VNC console is available over TCP. Shut down the virtual machine and select SPICE or VNC in its settings.")
        case "incompleteUpload":
            explanation = String(localized: "The ISO upload was incomplete.")
        case "hardwareRequiresShutdown":
            explanation = String(localized: "Shut down the virtual machine before changing hardware settings.")
        case "addDiskRequiresShutdown":
            explanation = String(localized: "Shut down the virtual machine before adding a disk.")
        case "noFreeDiskSlot":
            explanation = String(localized: "There are no free slots for another disk.")
        case "removeDiskRequiresShutdown":
            explanation = String(localized: "Shut down the virtual machine before removing a disk.")
        case "cloneRequiresShutdown":
            explanation = String(localized: "Shut down the virtual machine before cloning it.")
        case "missingVirtClone":
            explanation = String(localized: "The host does not have virt-clone installed.")
        case "renameRequiresShutdown":
            explanation = String(localized: "Shut down the virtual machine before renaming it.")
        case "invalidKeyCombination":
            explanation = String(localized: "The keyboard shortcut is invalid.")
        case "unknownOperation":
            explanation = String(localized: "Unknown operation: \(detail)")
        default:
            explanation = String(localized: "Could not complete the remote operation.\n\n\(detail)")
        }
        guard !cleanupFailures.isEmpty else { return explanation }
        let failures = cleanupFailures.joined(separator: "\n")
        return String(localized: "\(explanation)\n\nCould not remove these volumes:\n\(failures)")
    }
}

struct HarborError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
