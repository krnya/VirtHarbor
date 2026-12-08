import AppKit
import RoyalVNCKit

@MainActor
final class ConsolePointerCapture: NSObject {
    private weak var display: NSView?
    private var monitor: Any?
    private var outsideMonitor: Any?
    private(set) var isCaptured = false {
        didSet { if oldValue != isCaptured { captureChanged?(isCaptured) } }
    }
    var captureChanged: ((Bool) -> Void)?
    var updateFullscreenControls: ((CGPoint, CGRect) -> Bool)?

    init(display: NSView) { self.display = display }

    func start() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
            .otherMouseDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .mouseEntered, .mouseExited, .cursorUpdate, .flagsChanged, .keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        NotificationCenter.default.addObserver(self, selector: #selector(windowResigned(_:)),
            name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(releaseCapture),
            name: NSApplication.willResignActiveNotification, object: nil)
    }

    func stop() {
        releaseCapture()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func windowResigned(_ notification: Notification) {
        if notification.object as? NSWindow === display?.window { releaseCapture() }
    }

    @objc func releaseCapture() {
        isCaptured = false
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        outsideMonitor = nil
    }

    func capture() {
        guard !isCaptured, let display, let window = display.window, window.isKeyWindow,
              let primary = NSScreen.screens.first else { return }
        let rect = window.convertToScreen(captureRect)
        guard rect.width >= 2, rect.height >= 2 else { return }
        window.makeFirstResponder(display)
        guard CGWarpMouseCursorPosition(CGPoint(x: rect.midX, y: primary.frame.maxY - rect.midY)) == .success else { return }
        isCaptured = true
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged,
            .rightMouseDragged, .otherMouseDragged]) { [weak self] _ in self?.confinePointer() }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let display, let window = display.window, window.isKeyWindow else { return event }
        if event.window !== window {
            if isCaptured && (event.type == .mouseMoved || event.type == .mouseExited) { confinePointer() }
            return event
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .flagsChanged {
            if flags.contains([.control, .option]) { releaseCapture() }
            if window.firstResponder === display, event.keyCode == 0x37 || event.keyCode == 0x36 {
                display.flagsChanged(with: event)
                return nil
            }
            return event // Deliver matching modifier-up events to the guest.
        }
        if event.type == .keyDown || event.type == .keyUp {
            if window.styleMask.contains(.fullScreen), flags.contains([.command, .control]), event.keyCode == 3 {
                if event.type == .keyDown && !event.isARepeat {
                    releaseCapture()
                    window.toggleFullScreen(nil)
                }
                return nil
            }
            // Route Command chords before AppKit resolves menu key equivalents.
            if window.firstResponder === display, flags.contains(.command) {
                if event.type == .keyDown { display.keyDown(with: event) }
                else { display.keyUp(with: event) }
                return nil
            }
            return event
        }
        let rect = captureRect
        let point = event.locationInWindow
        if updateFullscreenControls?(point, rect) == true {
            releaseCapture()
            NSCursor.arrow.set()
            return event
        }
        if rect.contains(point) {
            let cursor = (display as? SpiceDisplayView)?.guestCursor ?? (display as? VNCCAFramebufferView)?.currentCursor
            cursor?.set()
            // AppKit would otherwise restore its arrow after this local monitor runs.
            if event.type == .cursorUpdate, cursor != nil { return nil }
        }
        confinePointer()
        return event
    }

    var captureRect: CGRect {
        guard let display else { return .zero }
        let image = (display as? SpiceDisplayView)?.imageRect ?? (display as? VNCCAFramebufferView)?.contentRect ?? .zero
        return display.convert(image.intersection(display.visibleRect), to: nil)
    }

    private func confinePointer() {
        guard isCaptured, let window = display?.window, window.isKeyWindow, let primary = NSScreen.screens.first else { return }
        let rect = window.convertToScreen(captureRect)
        guard rect.width >= 2, rect.height >= 2 else { releaseCapture(); return }
        let point = NSEvent.mouseLocation
        guard !rect.contains(point) else { return }
        // Leave acceleration, event ordering and guest coordinates to AppKit. Only
        // reposition the physical pointer when it actually escapes the guest image.
        let x = min(max(point.x, rect.minX + 1), rect.maxX - 1)
        let y = min(max(point.y, rect.minY + 1), rect.maxY - 1)
        CGWarpMouseCursorPosition(CGPoint(x: x, y: primary.frame.maxY - y))
    }
}
