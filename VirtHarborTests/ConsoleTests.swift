import AppKit
import SwiftUI
import Testing
@testable import VirtHarbor

struct ConsoleTests {
    @Test func commandUsesSpiceExtendedWindowsScancodes() {
        #expect(SpiceKeymap.scancode(forMacKeyCode: 0x37) == 0x15B)
        #expect(SpiceKeymap.scancode(forMacKeyCode: 0x36) == 0x15C)
    }

    @MainActor @Test
    func spiceInputRectMatchesAspectFitAtBothZoomLevels() {
        let view = SpiceDisplayView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.primaryChanged(width: 320, height: 200)
        #expect(view.imageRect == CGRect(x: 0, y: 50, width: 800, height: 500))
        view.primaryChanged(width: 1600, height: 1000)
        #expect(view.imageRect == CGRect(x: 0, y: 50, width: 800, height: 500))
    }

    @MainActor
    @Test(arguments: ["shut off", "shutoff"])
    func shutdownReturnsOpenConsoleToMachineDetails(stoppedState: String) {
        let store = HarborStore()
        func machine(_ state: String) -> Machine {
            Machine(id: "vm", name: "Guest", state: state, description: "", vcpus: 2,
                    memoryMiB: 1024, arch: "x86_64", machine: "q35", firmware: "efi",
                    displayKind: "vnc", videoModel: "vga", accel3d: false, autostart: false,
                    disks: [], networks: [])
        }
        store.selection = "vm"
        store.machines = [machine("running")]
        store.console = ConsoleConfiguration(
            machineID: "vm", connection: Connection(),
            endpoint: DisplayEndpoint(kind: .vnc, host: "localhost", port: 5900, password: nil)
        )
        store.machines = [machine("running")]
        #expect(store.isViewingConsole)
        store.machines = [machine(stoppedState)]
        #expect(store.console == nil)
        #expect(store.selectedMachine?.stopped == true)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HARBOR_TEST_SSH_HOST"] != nil))
    func loadInventoryAndScreenshot() async throws {
        let env = ProcessInfo.processInfo.environment
        let connection = Connection(host: try #require(env["HARBOR_TEST_SSH_HOST"]), user: env["HARBOR_TEST_SSH_USER"] ?? "")
        let machines: [Machine] = try await connection.call("list")
        #expect(!machines.isEmpty)
        if let domain = env["HARBOR_TEST_DOMAIN"], let vm = machines.first(where: { $0.name == domain }) {
            #expect(vm.vcpus >= 1)
            #expect(vm.memoryMiB >= 256)
            if vm.running {
                let preview = await connection.fetchScreenshot(machineID: vm.id)
                #expect(preview != nil)
                #expect((preview?.size.width ?? 0) > 0)
            }
        }
    }

    // Opt-in integration test. The supplied ports belong to disposable QEMU guests.
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HARBOR_TEST_SSH_HOST"] != nil))
    func receiveRemoteFramebuffers() async throws {
        let env = ProcessInfo.processInfo.environment
        let connection = Connection(host: try #require(env["HARBOR_TEST_SSH_HOST"]), user: env["HARBOR_TEST_SSH_USER"] ?? "")
        var endpoints: [DisplayEndpoint] = []
        if let domain = env["HARBOR_TEST_DOMAIN"] {
            endpoints.append(try await connection.call("display", [domain]))
        }
        for kind in [DisplayEndpoint.Kind.spice, .vnc] {
            if let rawPort = env["HARBOR_TEST_" + kind.rawValue.uppercased() + "_PORT"] {
                endpoints.append(DisplayEndpoint(kind: kind, host: "127.0.0.1",
                                                 port: try #require(Int(rawPort)), password: nil))
            }
        }
        try #require(!endpoints.isEmpty)
        for endpoint in endpoints {
            let config = ConsoleConfiguration(machineID: "test", connection: connection, endpoint: endpoint)
            let controller = NSHostingController(rootView: GuestConsole(configuration: config))
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 800, height: 500))
            window.orderFront(nil)
            func containsFramebuffer(_ view: NSView) -> Bool {
                if let screen = view as? SpiceDisplayView { return screen.layer?.contents != nil }
                if NSStringFromClass(type(of: view)).hasSuffix("VNCCAFramebufferView") { return true }
                return view.subviews.contains(where: containsFramebuffer)
            }
            defer { window.close() }
            let container = try #require(window.contentView)
            let deadline = Date().addingTimeInterval(15)
            while !containsFramebuffer(container) && Date() < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(containsFramebuffer(container), "Native window received a framebuffer over \(endpoint.kind)")
            try await Task.sleep(for: .seconds(4))
            #expect(containsFramebuffer(container))
        }
    }
}
