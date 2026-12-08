import Foundation
import CoreGraphics

/// Holds the framebuffer and bridges the C shim's (GLib-thread) callbacks to the
/// UI. Buffer access is locked; everything touching AppKit hops to main.
final class SpiceBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: UnsafeMutablePointer<UInt8>?
    private var source: UnsafePointer<UInt8>?
    private(set) var width = 0
    private(set) var height = 0
    private var stride = 0
    private var redrawPending = false

    @MainActor weak var view: SpiceDisplayView?
    @MainActor weak var session: SpiceConsoleSession?
    @MainActor weak var clipboard: SpiceClipboard?

    // MARK: - Called from the SPICE thread

    func primaryCreate(width: Int, height: Int, stride: Int, data: UnsafePointer<UInt8>) {
        lock.lock()
        buffer?.deallocate()
        let size = max(0, stride * height)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        buf.update(from: data, count: size)
        self.buffer = buf
        self.source = data
        self.width = width; self.height = height; self.stride = stride
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.view?.primaryChanged(width: width, height: height)
            self?.session?.markConnected()
        }
    }

    func invalidate(y: Int, height h: Int) {
        lock.lock()
        // Keep the offscreen buffer current on every invalidate (cheap, dirty
        // rows only)…
        if let buffer, let source, stride > 0, height > 0 {
            let yy = max(0, y)
            let hh = min(height - yy, h)
            if hh > 0 {
                let offset = yy * stride
                buffer.advanced(by: offset)
                    .update(from: source.advanced(by: offset), count: hh * stride)
            }
        }
        // …but coalesce redraws: never have more than one pending on the main
        // thread, so a flood of invalidates (e.g. fast-scrolling text) can't
        // swamp the UI. This caps redraws at the run loop's pace.
        let schedule = !redrawPending
        redrawPending = true
        lock.unlock()

        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.redrawPending = false; self.lock.unlock()
            self.view?.refreshDisplay()
        }
    }

    func primaryDestroy() {
        lock.lock(); source = nil; lock.unlock()
    }

    // MARK: - Called from the main thread

    /// Builds an independent CGImage snapshot of the current framebuffer.
    func makeImage() -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard let buffer, width > 0, height > 0, stride > 0 else { return nil }
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: buffer, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
        else { return nil }
        return ctx.makeImage()
    }

    @MainActor func detach() {
        view?.session = nil
        view?.bridge = nil
        view = nil
        session = nil
        clipboard = nil
    }

    deinit {
        buffer?.deallocate()
    }
}

// MARK: - C callback trampolines

func spiceBridge(_ ctx: UnsafeMutableRawPointer?) -> SpiceBridge? {
    guard let ctx else { return nil }
    return Unmanaged<SpiceBridge>.fromOpaque(ctx).takeUnretainedValue()
}

let spicePrimaryCreate: @convention(c) (
    UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32, UnsafePointer<UInt8>?) -> Void = {
    ctx, _, w, h, stride, data in
    guard let bridge = spiceBridge(ctx), let data else { return }
    bridge.primaryCreate(width: Int(w), height: Int(h), stride: Int(stride), data: data)
}

let spicePrimaryDestroy: @convention(c) (UnsafeMutableRawPointer?) -> Void = { ctx in
    spiceBridge(ctx)?.primaryDestroy()
}

let spiceCursorShape: @convention(c) (
    UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32, Int32, UnsafePointer<UInt8>?) -> Void = {
    ctx, channel, width, height, x, y, rgba in
    guard let bridge = spiceBridge(ctx), (0...1024).contains(width), (0...1024).contains(height) else { return }
    let bytes = rgba.map { Data(bytes: $0, count: Int(width * height * 4)) }
    DispatchQueue.main.async { [weak bridge] in
        bridge?.view?.setCursor(channel: channel, width: Int(width), height: Int(height),
                                hotspot: CGPoint(x: Int(x), y: Int(y)), rgba: bytes)
    }
}

let spiceInvalidate: @convention(c) (
    UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32) -> Void = { ctx, _, y, _, h in
    spiceBridge(ctx)?.invalidate(y: Int(y), height: Int(h))
}

let spiceState: @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void = { ctx, connected, err in
    guard let bridge = spiceBridge(ctx) else { return }
    let message = err.map { String(cString: $0) }
    DispatchQueue.main.async { [weak bridge] in
        bridge?.session?.handleState(connected: connected != 0, error: message)
    }
}

let spiceClipboardGrab: @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<UInt32>?, Int32) -> Void = { ctx, epoch, types, n in
    guard let bridge = spiceBridge(ctx), n >= 0 else { return }
    let hasText = UnsafeBufferPointer(start: types, count: types == nil ? 0 : Int(n)).contains(1)
    DispatchQueue.main.async { [weak bridge] in bridge?.clipboard?.guestGrab(epoch: epoch, hasText: hasText) }
}

let spiceClipboardRequest: @convention(c) (
    UnsafeMutableRawPointer?, Int32, UInt32) -> Void = { ctx, epoch, type in
    guard let bridge = spiceBridge(ctx) else { return }
    DispatchQueue.main.async { [weak bridge] in bridge?.clipboard?.guestRequest(epoch: epoch, type: type) }
}

let spiceClipboardRelease: @convention(c) (
    UnsafeMutableRawPointer?, Int32) -> Void = { ctx, epoch in
    guard let bridge = spiceBridge(ctx) else { return }
    DispatchQueue.main.async { [weak bridge] in bridge?.clipboard?.guestRelease(epoch: epoch) }
}

let spiceClipboardData: @convention(c) (
    UnsafeMutableRawPointer?, Int32, UInt32, UnsafePointer<UInt8>?, Int) -> Void = { ctx, epoch, type, data, size in
    guard let bridge = spiceBridge(ctx) else { return }
    let bytes = data.map { Data(bytes: $0, count: size) } ?? Data()
    DispatchQueue.main.async { [weak bridge] in bridge?.clipboard?.guestData(epoch: epoch, type: type, data: bytes) }
}

let spiceMonitorsChanged: @convention(c) (
    UnsafeMutableRawPointer?, UnsafePointer<VMMMonitorInfo>?, Int32) -> Void = { ctx, monitors, count in
    guard let bridge = spiceBridge(ctx), let monitors, count > 0 else { return }
    let list = UnsafeBufferPointer(start: monitors, count: Int(count)).map(SpiceMonitor.init)
    DispatchQueue.main.async { [weak bridge] in bridge?.session?.handleMonitorsChanged(list) }
}

let spiceGlScanoutActive: @convention(c) (
    UnsafeMutableRawPointer?, Int32) -> Void = { ctx, active in
    guard let bridge = spiceBridge(ctx) else { return }
    DispatchQueue.main.async { [weak bridge] in
        bridge?.session?.handleGlScanoutActive(active != 0)
    }
}
