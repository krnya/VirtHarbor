import CryptoKit
import Foundation

enum GuestTools: CaseIterable, Sendable {
    case windows, linux, freeBSD

    var title: String {
        switch self {
        case .windows: "Windows"
        case .linux: "Linux"
        case .freeBSD: "FreeBSD"
        }
    }

    var filename: String {
        switch self {
        case .windows: "utm-guest-tools-0.1.271.iso"
        case .linux: "virtharbor-guest-tools-linux-1.iso"
        case .freeBSD: "virtharbor-guest-tools-freebsd-1.iso"
        }
    }

    static func detect(for vm: Machine, reportedOS: String?) -> Self? {
        if let reportedOS, let detected = detect(in: reportedOS) { return detected }
        if let osInfoID = vm.osInfoID, let detected = detect(in: osInfoID) { return detected }
        if let guestKind = vm.guestKind, let detected = detect(in: guestKind) { return detected }
        if let detected = detect(in: vm.name + " " + vm.description) { return detected }
        if let iconOverride = vm.iconOverride, let detected = detect(in: iconOverride) { return detected }
        return nil
    }

    private static func detect(in description: String) -> Self? {
        let words = Set(description.lowercased().split { !$0.isLetter })
        if !words.isDisjoint(with: ["windows", "win", "winxp", "winpe", "winserver"]) { return .windows }
        if words.contains("freebsd") { return .freeBSD }
        if !words.isDisjoint(with: [
            "linux", "ubuntu", "debian", "fedora", "arch", "archlinux", "rhel",
            "centos", "rocky", "almalinux", "alpine", "nixos", "mint", "linuxmint",
            "kali", "opensuse", "suse", "sles", "gentoo", "manjaro", "amzn", "void",
        ]) { return .linux }
        return nil
    }

    var cachedImage: URL {
        URL.cachesDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "VirtHarbor", isDirectory: true)
            .appendingPathComponent("GuestTools", isDirectory: true)
            .appendingPathComponent(filename)
    }

    func prepareImage(at destination: URL) async throws {
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) { return }

        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        let image = staging.appendingPathComponent(filename)

        switch self {
        case .windows:
            let source = URL(string: "https://github.com/utmapp/qemu/releases/download/v10.0.2-utm/utm-guest-tools-0.1.271.iso")!
            let (temporary, response) = try await URLSession.shared.download(from: source)
            defer { try? files.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw HarborError(String(localized: "Could not download the Windows Guest Tools ISO."))
            }
            let digest = try await Task.detached {
                let data = try Data(contentsOf: temporary, options: .mappedIfSafe)
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }.value
            guard digest == "65b6a69b392ee01dd314c10f3dad9ebbf9c4160be43f5f0dd6bb715944d9095b" else {
                throw HarborError(String(localized: "The downloaded Guest Tools ISO failed verification."))
            }
            try files.moveItem(at: temporary, to: image)
        case .linux, .freeBSD:
            try await Task.detached(priority: .userInitiated) {
                try self.buildUnixImage(at: image)
            }.value
        }

        do {
            try files.moveItem(at: image, to: destination)
        } catch CocoaError.fileWriteFileExists {
            // Another instance finished preparing the same image.
        }
    }

    private func buildUnixImage(at image: URL) throws {
        let contents = image.deletingLastPathComponent().appendingPathComponent("contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: false)
        let installer = self == .linux ? Self.linuxInstaller : Self.freeBSDInstaller
        try installer.write(to: contents.appendingPathComponent("install.sh"), atomically: true, encoding: .utf8)

        let command = self == .freeBSD ? "su root -c 'sh /path/to/cdrom/install.sh'" : "sudo sh /path/to/cdrom/install.sh"
        let readme = """
        VirtHarbor Guest Tools for \(title)

        Open a terminal in the guest and run:

            \(command)

        Replace /path/to/cdrom with the path where you mounted this CD.
        The installer downloads packages using the guest's configured repositories.
        """
        try readme.write(to: contents.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "Guest Tools",
                             "-o", image.path, contents.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw HarborError(String(localized: "Could not create the Guest Tools ISO."))
        }
    }

    private static let linuxInstaller = """
    #!/bin/sh
    set -eu

    if [ "$(uname -s)" != Linux ] || [ "$(id -u)" -ne 0 ]; then
        echo 'Run this installer as root inside a Linux guest.' >&2
        exit 1
    fi

    if command -v apt-get >/dev/null; then
        apt-get update
        apt-get install spice-vdagent
    elif command -v dnf >/dev/null; then
        dnf install spice-vdagent
    elif command -v yum >/dev/null; then
        yum install spice-vdagent
    elif command -v pacman >/dev/null; then
        pacman -S --needed spice-vdagent
    elif command -v zypper >/dev/null; then
        zypper install spice-vdagent
    elif command -v apk >/dev/null; then
        apk add spice-vdagent
    elif command -v xbps-install >/dev/null; then
        xbps-install -S spice-vdagent
    elif [ -e /etc/NIXOS ]; then
        echo 'Set services.spice-vdagentd.enable = true in your NixOS configuration and rebuild.'
        exit 1
    else
        echo 'Install spice-vdagent with your distribution’s package manager.' >&2
        exit 1
    fi

    echo 'Log out and back in to start the SPICE agent in your desktop session.'
    """

    private static let freeBSDInstaller = """
    #!/bin/sh
    set -eu

    if [ "$(uname -s)" != FreeBSD ] || [ "$(id -u)" -ne 0 ]; then
        echo 'Run this installer as root inside a FreeBSD guest.' >&2
        exit 1
    fi

    pkg install qemu-guest-agent
    sysrc qemu_guest_agent_enable=YES
    if [ -c /dev/vtcon/org.qemu.guest_agent.0 ]; then
        service qemu-guest-agent status >/dev/null 2>&1 || service qemu-guest-agent start
    else
        echo 'Add a virtio guest agent channel named org.qemu.guest_agent.0 in libvirt and restart the guest.'
    fi
    """
}
