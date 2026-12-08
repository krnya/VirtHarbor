import Foundation
import Testing
@testable import VirtHarbor

struct GuestToolsTests {
    @Test func detectsGuestFromConfigurationAndLegacyNames() {
        let windows = machine("Workstation", guestKind: "windows")
        #expect(GuestTools.detect(for: windows, reportedOS: nil) == .windows)
        #expect(GuestTools.detect(for: windows, reportedOS: "debian Debian GNU/Linux") == .linux)
        #expect(GuestTools.detect(for: machine("Server", osInfoID: "http://freebsd.org/freebsd/14.3"),
                                  reportedOS: nil) == .freeBSD)
        #expect(GuestTools.detect(for: machine("Win11"), reportedOS: nil) == .windows)
        #expect(GuestTools.detect(for: machine("FreeBSD-test"), reportedOS: nil) == .freeBSD)
        #expect(GuestTools.detect(for: machine("Twin"), reportedOS: nil) == nil)
    }

    @Test(arguments: [GuestTools.linux, .freeBSD])
    func preparesAndReusesUnixISO(tools: GuestTools) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent(tools.filename)

        try await tools.prepareImage(at: image)
        let file = try FileHandle(forReadingFrom: image)
        defer { try? file.close() }
        try file.seek(toOffset: 32_769)
        #expect(try file.read(upToCount: 5) == Data("CD001".utf8))
        let initialInode = try FileManager.default.attributesOfItem(atPath: image.path)[.systemFileNumber] as? NSNumber
        try await tools.prepareImage(at: image)
        #expect(try FileManager.default.attributesOfItem(atPath: image.path)[.systemFileNumber] as? NSNumber == initialInode)
    }

    private func machine(_ name: String, guestKind: String? = nil, osInfoID: String? = nil) -> Machine {
        Machine(id: "guest", name: name, state: "running", description: "", vcpus: 2, memoryMiB: 2048,
                arch: "x86_64", machine: "q35", firmware: "efi", displayKind: "spice", videoModel: "virtio",
                accel3d: false, autostart: false, disks: [], networks: [], guestKind: guestKind, osInfoID: osInfoID)
    }
}
