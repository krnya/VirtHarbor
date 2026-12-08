import Combine
import Foundation
import AppKit

/// One guest display surface reported by the SPICE server.
public struct SpiceMonitor: Identifiable, Equatable, Sendable {
    public let channelId: Int
    public let monitorId: Int
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public var id: String { "\(channelId)-\(monitorId)" }

    public var label: String {
        if width > 0, height > 0 {
            return "\(width)×\(height)"
        }
        return String(localized: "Display")
    }

    init(_ info: VMMMonitorInfo) {
        channelId = Int(info.channel_id)
        monitorId = Int(info.monitor_id)
        x = Int(info.x)
        y = Int(info.y)
        width = Int(info.width)
        height = Int(info.height)
    }
}

/// Drives a SPICE console: opens the SSH tunnel (if needed), runs the spice-gtk
/// session on its own GLib thread, and publishes a live display `NSView`.
/// Mirrors `VNCSession` so the UI can treat the two consoles uniformly.
@MainActor
public final class SpiceConsoleSession: ObservableObject {
    public enum Status: Equatable {
        case idle, tunneling, connecting, connected, disconnected
        case failed(String)
    }

    @Published public private(set) var status: Status = .idle
    @Published public private(set) var displayView: NSView?
    @Published public private(set) var monitors: [SpiceMonitor] = []
    @Published public private(set) var selectedMonitorID: String?
    @Published public private(set) var glScanoutActive = false

    private var handle: OpaquePointer?            // VMMSpiceSession*
    private var bridge: SpiceBridge?
    private var clipboard: SpiceClipboard?
    private var tunnel: SSHTunnel?
    private var attempt = UUID()
    private var clipboardEnabled = false

    public init() {}

    public func start(_ target: ConsoleTarget,
                      clipboardEnabled: Bool = false,
                      audioEnabled: Bool = true) async {
        guard canStart else { return }
        stop()
        let currentAttempt = attempt
        self.clipboardEnabled = clipboardEnabled
        status = .tunneling

        let host: String
        let port: Int
        do {
            if let sshHost = target.sshHost {
                let t = try SSHTunnel(sshHost: sshHost, sshUser: target.sshUser,
                                      sshPort: target.sshPort,
                                      remoteHost: target.remoteVNCHost, remotePort: target.vncPort)
                try t.start()
                tunnel = t
                try await t.waitUntilReady(timeout: 15)
                host = "127.0.0.1"; port = t.localPort
            } else {
                host = target.remoteVNCHost; port = target.vncPort
            }
            try Task.checkCancellation()
        } catch {
            guard attempt == currentAttempt else { return }
            stop()
            if !(error is CancellationError) {
                status = .failed(error.localizedDescription)
            }
            return
        }
        guard attempt == currentAttempt else { return }

        status = .connecting
        let bridge = SpiceBridge()
        self.bridge = bridge
        let clipboard = SpiceClipboard()
        self.clipboard = clipboard
        let view = SpiceDisplayView()
        view.bridge = bridge
        view.session = self
        bridge.view = view
        bridge.session = self
        bridge.clipboard = clipboard
        displayView = view

        var cb = VMMSpiceCallbacks()
        cb.ctx = Unmanaged.passUnretained(bridge).toOpaque()
        cb.primary_create = spicePrimaryCreate
        cb.cursor_shape = spiceCursorShape
        cb.primary_destroy = spicePrimaryDestroy
        cb.invalidate = spiceInvalidate
        cb.state = spiceState
        cb.clipboard_guest_grab = spiceClipboardGrab
        cb.clipboard_guest_request = spiceClipboardRequest
        cb.clipboard_guest_release = spiceClipboardRelease
        cb.clipboard_guest_data = spiceClipboardData
        cb.monitors_changed = spiceMonitorsChanged
        cb.gl_scanout_active = spiceGlScanoutActive

        guard let handle = vmm_spice_session_create(host, Int32(port), target.password, cb) else {
            stop()
            status = .failed(String(localized: "Could not allocate a SPICE session."))
            return
        }
        self.handle = handle
        vmm_spice_audio_enable(handle, audioEnabled ? 1 : 0)
        clipboard.attach(handle: handle, enabled: self.clipboardEnabled)
        vmm_spice_session_start(handle)
    }

    public func setClipboardEnabled(_ enabled: Bool) {
        clipboardEnabled = enabled
        clipboard?.setEnabled(enabled)
    }

    public func stop() {
        attempt = UUID()
        clipboard?.stop()
        if let handle { vmm_spice_session_stop(handle) }
        handle = nil
        bridge?.detach()
        bridge = nil
        clipboard = nil
        tunnel?.stop(); tunnel = nil
        displayView = nil
        monitors = []
        selectedMonitorID = nil
        glScanoutActive = false
        status = .idle
    }

    deinit {
        if let handle { vmm_spice_session_stop(handle) }
        tunnel?.stop()
    }

    // MARK: - Called back from the bridge

    func markConnected() { status = .connected }

    func handleState(connected: Bool, error: String?) {
        if let error {
            // These fixed messages come from the bundled SPICE shim.
            switch error {
            case "Could not connect to SPICE server":
                status = .failed(String(localized: "Could not connect to the SPICE server."))
            case "SPICE link error":
                status = .failed(String(localized: "The SPICE connection failed."))
            case "SPICE authentication failed (wrong password?)":
                status = .failed(String(localized: "SPICE authentication failed. Check the console password."))
            default:
                status = .failed(error)
            }
        } else if !connected, status == .connected {
            status = .disconnected
        }
    }

    /// Input forwarding to the SPICE inputs channel (used by the display view).
    func sendKey(scancode: UInt32, down: Bool) {
        guard let handle else { return }
        vmm_spice_key(handle, scancode, down ? 1 : 0)
    }
    func sendMotion(x: Int, y: Int, buttonMask: Int32) {
        guard let handle else { return }
        vmm_spice_mouse_motion_abs(handle, Int32(x), Int32(y), buttonMask)
    }
    func sendButton(_ button: Int32, mask: Int32, down: Bool) {
        guard let handle else { return }
        vmm_spice_mouse_button(handle, button, mask, down ? 1 : 0)
    }
    func sendWheel(up: Bool, mask: Int32) {
        guard let handle else { return }
        vmm_spice_mouse_wheel(handle, up ? 1 : 0, mask)
    }

    // MARK: - Multi-monitor

    func handleMonitorsChanged(_ list: [SpiceMonitor]) {
        monitors = list
        if let selectedMonitorID, list.contains(where: { $0.id == selectedMonitorID }) {
            return
        }
        selectedMonitorID = list.first?.id
        (displayView as? SpiceDisplayView)?.cursorChannel = Int32(list.first?.channelId ?? 0)
    }

    public func selectMonitor(channelId: Int, monitorId: Int) {
        guard let handle else { return }
        let key = "\(channelId)-\(monitorId)"
        selectedMonitorID = key
        (displayView as? SpiceDisplayView)?.cursorChannel = Int32(channelId)
        vmm_spice_select_monitor(handle, Int32(channelId), Int32(monitorId))
    }

    func handleGlScanoutActive(_ active: Bool) { glScanoutActive = active }

    private var canStart: Bool {
        switch status {
        case .idle, .disconnected, .failed: return true
        default: return false
        }
    }
}
