import AppKit
import SwiftUI

struct DisplayEndpoint: Decodable, Sendable {
    enum Kind: String, Decodable { case vnc, spice }
    let kind: Kind
    let host: String
    let port: Int
    let password: String?
}

struct ConsoleConfiguration: Equatable {
    let machineID: String
    let kind: DisplayEndpoint.Kind
    let target: ConsoleTarget

    static func == (lhs: ConsoleConfiguration, rhs: ConsoleConfiguration) -> Bool {
        lhs.machineID == rhs.machineID
            && lhs.kind == rhs.kind
            && lhs.target.sshHost == rhs.target.sshHost
            && lhs.target.remoteVNCHost == rhs.target.remoteVNCHost
            && lhs.target.vncPort == rhs.target.vncPort
    }

    init(machineID: String, connection: Connection, endpoint: DisplayEndpoint) {
        self.machineID = machineID
        kind = endpoint.kind
        target = ConsoleTarget(
            sshHost: connection.host,
            sshUser: connection.user.isEmpty ? nil : connection.user,
            sshPort: Int(connection.port),
            remoteVNCHost: endpoint.host,
            vncPort: endpoint.port,
            password: endpoint.password
        )
    }
}

struct GuestConsole: View {
    let configuration: ConsoleConfiguration
    var clipboardEnabled: Bool = false
    var audioEnabled: Bool = false
    let onDisplayFailure: () async -> Void
    var onMonitorsChanged: (([SpiceMonitor], String?, @escaping (Int, Int) -> Void) -> Void)?

    private var kind: DisplayEndpoint.Kind { configuration.kind }
    @StateObject private var vnc = VNCSession()
    @StateObject private var spice = SpiceConsoleSession()
    @State private var attempt = 0

    init(
        configuration: ConsoleConfiguration,
        clipboardEnabled: Bool = false,
        audioEnabled: Bool = false,
        onDisplayFailure: @escaping () async -> Void = {},
        onMonitorsChanged: (([SpiceMonitor], String?, @escaping (Int, Int) -> Void) -> Void)? = nil
    ) {
        self.onDisplayFailure = onDisplayFailure
        self.configuration = configuration
        self.clipboardEnabled = clipboardEnabled
        self.audioEnabled = audioEnabled
        self.onMonitorsChanged = onMonitorsChanged
    }

    private var failure: String? {
        if kind == .vnc {
            if case let .failed(detail) = vnc.status { return detail }
            if vnc.status == .disconnected { return String(localized: "The display disconnected.") }
        } else {
            if case let .failed(detail) = spice.status { return detail }
            if spice.status == .disconnected { return String(localized: "The display disconnected.") }
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color.black
            if let failure {
                VStack(spacing: 14) {
                    Image(systemName: "display.trianglebadge.exclamationmark")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text(failure)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: 420)
                    Button("Reconnect") {
                        vnc.stop()
                        spice.stop()
                        attempt += 1
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            } else if let screen = kind == .vnc ? vnc.framebufferView : spice.displayView,
                      kind == .vnc ? vnc.status == .connected : spice.status == .connected {
                Framebuffer(view: screen).id(ObjectIdentifier(screen))
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Connecting to the display…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .task(id: failure) {
            if failure != nil { await onDisplayFailure() }
        }
        .task(id: attempt) {
            if kind == .vnc {
                await vnc.start(configuration.target, clipboardEnabled: clipboardEnabled)
            } else {
                await spice.start(configuration.target, clipboardEnabled: clipboardEnabled, audioEnabled: audioEnabled)
            }
        }
        .onChange(of: clipboardEnabled) { _, enabled in
            if kind == .vnc {
                vnc.setClipboardEnabled(enabled)
            } else {
                spice.setClipboardEnabled(enabled)
            }
        }
        .onChange(of: spice.monitors) { _, monitors in
            onMonitorsChanged?(monitors, spice.selectedMonitorID) { ch, mon in
                spice.selectMonitor(channelId: ch, monitorId: mon)
            }
        }
        .onChange(of: spice.selectedMonitorID) { _, selected in
            onMonitorsChanged?(spice.monitors, selected) { ch, mon in
                spice.selectMonitor(channelId: ch, monitorId: mon)
            }
        }
        .onDisappear {
            vnc.stop()
            spice.stop()
        }
    }
}

private struct Framebuffer: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView {
        let container = ConsoleHostView(content: view)
        container.setAccessibilityElement(true)
        container.setAccessibilityRole(.group)
        container.setAccessibilityLabel(String(localized: "Virtual Machine Display"))
        container.setAccessibilityIdentifier("guestFramebuffer")
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        refreshConsoleViewAfterResize(view)
    }
}

private final class ConsoleHostView: NSView {
    private let content: NSView

    init(content: NSView) {
        self.content = content
        super.init(frame: .zero)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        content.frame = bounds
        refreshConsoleViewAfterResize(content)
    }
}
