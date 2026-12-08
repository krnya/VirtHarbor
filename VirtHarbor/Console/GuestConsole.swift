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

struct ConsoleDisplayReady: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private func mouseHint(captured: Bool) -> String {
    captured ? String(localized: "Release mouse: ⌃ + ⌥") : ""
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
    @State private var mouseCaptured = false
    let fullscreenRequest: Int
    let captureRequest: Int

    init(
        configuration: ConsoleConfiguration,
        clipboardEnabled: Bool = false,
        audioEnabled: Bool = false,
        fullscreenRequest: Int = 0,
        captureRequest: Int = 0,
        onDisplayFailure: @escaping () async -> Void = {},
        onMonitorsChanged: (([SpiceMonitor], String?, @escaping (Int, Int) -> Void) -> Void)? = nil
    ) {
        self.onDisplayFailure = onDisplayFailure
        self.configuration = configuration
        self.clipboardEnabled = clipboardEnabled
        self.audioEnabled = audioEnabled
        self.fullscreenRequest = fullscreenRequest
        self.captureRequest = captureRequest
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
                Framebuffer(view: screen, fullscreenRequest: fullscreenRequest, captureRequest: captureRequest,
                            captureChanged: { mouseCaptured = $0 })
                    .id(ObjectIdentifier(screen))
                    .navigationSubtitle(Text(verbatim: mouseHint(captured: mouseCaptured)))
                    .accessibilityHint(Text(verbatim: mouseHint(captured: mouseCaptured)))
                    .preference(key: ConsoleDisplayReady.self, value: true)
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
    let fullscreenRequest: Int
    let captureRequest: Int
    let captureChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ConsoleHostView {
        let container = ConsoleHostView(content: view, captureChanged: captureChanged)
        container.lastRequest = fullscreenRequest
        container.lastCaptureRequest = captureRequest
        container.setAccessibilityElement(true)
        container.setAccessibilityRole(.group)
        container.setAccessibilityLabel(String(localized: "Virtual Machine Display"))
        container.setAccessibilityIdentifier("guestFramebuffer")
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return container
    }

    func updateNSView(_ nsView: ConsoleHostView, context: Context) {
        if nsView.lastCaptureRequest != captureRequest {
            nsView.lastCaptureRequest = captureRequest
            DispatchQueue.main.async { [weak nsView] in nsView?.captureMouse() }
        }
        if nsView.lastRequest != fullscreenRequest {
            nsView.lastRequest = fullscreenRequest
            nsView.openFullscreen()
        }
    }

    static func dismantleNSView(_ nsView: ConsoleHostView, coordinator: ()) {
        nsView.tearDown()
    }
}

private final class ConsoleHostView: NSView, NSWindowDelegate {
    private enum FullscreenTransition { case entering, exiting }

    private let content: NSView
    private let pointer: ConsolePointerCapture
    private var fullscreenWindow: NSWindow?
    private weak var sourceWindow: NSWindow?
    private var fullscreenTransition: FullscreenTransition?
    private var fullscreenTeardown: Task<Void, Never>?
    private weak var fullscreenControls: NSStackView?
    private weak var fullscreenHint: NSTextField?
    private var showingIntro = false
    private var introTask: Task<Void, Never>?
    var lastRequest = 0
    var lastCaptureRequest = 0

    @objc func captureMouse() { pointer.capture() }

    init(content: NSView, captureChanged: @escaping (Bool) -> Void) {
        self.content = content
        pointer = ConsolePointerCapture(display: content)
        super.init(frame: .zero)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        pointer.captureChanged = { [weak self] captured in
            self?.fullscreenHint?.isHidden = !captured
            if captured { self?.fullscreenControls?.isHidden = false }
            captureChanged(captured)
        }
        pointer.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        guard content.superview === self else { return }
        content.frame = bounds
        refreshConsoleViewAfterResize(content)
    }

    func openFullscreen() {
        guard fullscreenWindow == nil, let source = window else { return }
        let frame = source.convertToScreen(convert(bounds, to: nil))
        let target = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        target.title = source.title
        target.collectionBehavior = [.fullScreenPrimary]
        target.backgroundColor = .black
        target.isReleasedWhenClosed = false
        target.delegate = self
        fullscreenWindow = target
        sourceWindow = source
        fullscreenTransition = .entering
        content.removeFromSuperview()
        let surface = NSView(frame: NSRect(origin: .zero, size: frame.size))
        target.contentView = surface
        content.frame = surface.bounds
        surface.addSubview(content)
        installFullscreenControls(in: surface)
        target.acceptsMouseMovedEvents = true
        target.makeKeyAndOrderFront(nil)
        target.makeFirstResponder(content)
        target.toggleFullScreen(nil)
    }

    private func installFullscreenControls(in surface: NSView) {
        let hint = NSTextField(labelWithString: mouseHint(captured: true))
        hint.isHidden = !pointer.isCaptured
        fullscreenHint = hint
        let captureTitle = String(localized: "Capture Mouse")
        let capture = NSButton(image: NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: captureTitle)!,
                               target: self, action: #selector(captureMouse))
        capture.toolTip = captureTitle
        let exit = NSButton(title: String(localized: "Exit Full Screen"), target: self, action: #selector(exitFullscreen))
        exit.toolTip = "⌃⌘F"
        let bar = NSStackView(views: [hint, capture, exit])
        bar.orientation = .horizontal
        bar.spacing = 12
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 8)
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        bar.layer?.cornerRadius = 9
        bar.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(bar)
        NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
                                     bar.topAnchor.constraint(equalTo: surface.safeAreaLayoutGuide.topAnchor, constant: 4)])
        fullscreenControls = bar
        showingIntro = true
        pointer.updateFullscreenControls = { [weak self] point, rect in
            self?.updateControls(at: point, image: rect) ?? false
        }
    }

    private func updateControls(at point: CGPoint, image: CGRect) -> Bool {
        guard let bar = fullscreenControls, let surface = bar.superview else { return false }
        let bounds = surface.convert(bar.frame, to: nil)
        // A letterboxed guest can reach its own top edge before the screen edge.
        let threshold = image.isEmpty ? bounds.minY : min(bounds.minY, image.maxY - 5)
        let hovering = point.x >= bounds.minX && point.x <= bounds.maxX && point.y >= threshold
        bar.isHidden = !showingIntro && !hovering
        if hovering && !bounds.contains(point) { pointer.releaseCapture() }
        return !bar.isHidden && bounds.contains(point)
    }

    @objc private func exitFullscreen() {
        guard fullscreenTransition == nil, let target = fullscreenWindow else { return }
        pointer.releaseCapture()
        fullscreenTransition = .exiting
        target.toggleFullScreen(nil)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        fullscreenTransition = nil
        if fullscreenTeardown != nil {
            DispatchQueue.main.async { [weak self] in self?.exitFullscreen() }
            return
        }
        refreshConsoleViewAfterResize(content)
        introTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, let window = fullscreenWindow else { return }
            showingIntro = false
            _ = updateControls(at: window.mouseLocationOutsideOfEventStream, image: pointer.captureRect)
        }
    }
    func windowDidResize(_ notification: Notification) { refreshConsoleViewAfterResize(content) }
    func windowWillExitFullScreen(_ notification: Notification) { fullscreenTransition = .exiting }
    func windowDidExitFullScreen(_ notification: Notification) { restoreDisplay() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { restoreDisplay() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        fullscreenTransition = nil
        if fullscreenTeardown != nil { restoreDisplay() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { restoreDisplay(); return false }

    private func restoreDisplay() {
        guard let target = fullscreenWindow else { return }
        let isTearingDown = fullscreenTeardown != nil
        fullscreenTeardown?.cancel()
        fullscreenTeardown = nil
        clearFullscreenControls()
        pointer.releaseCapture()
        fullscreenWindow = nil
        fullscreenTransition = nil
        target.delegate = nil
        target.contentView = nil
        target.close()
        let source = sourceWindow
        sourceWindow = nil
        if source?.isVisible == true { source?.makeKeyAndOrderFront(nil) }
        guard !isTearingDown else { return }
        addSubview(content)
        content.frame = bounds
        source?.makeFirstResponder(content)
        refreshConsoleViewAfterResize(content)
    }

    func tearDown() {
        clearFullscreenControls()
        pointer.stop()
        guard let target = fullscreenWindow, fullscreenTeardown == nil else { return }
        // Keep the delegate alive after SwiftUI dismantles the view. Close even
        // if AppKit fails to deliver a transition callback.
        fullscreenTeardown = Task { [self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { restoreDisplay() }
        }
        guard fullscreenTransition == nil else { return }
        if target.styleMask.contains(.fullScreen) {
            exitFullscreen()
        } else {
            restoreDisplay()
        }
    }

    private func clearFullscreenControls() {
        introTask?.cancel()
        introTask = nil
        pointer.updateFullscreenControls = nil
        fullscreenControls = nil
        showingIntro = false
    }
}
