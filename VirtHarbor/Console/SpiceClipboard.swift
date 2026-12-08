import AppKit
import Foundation

/// Bidirectional UTF-8 clipboard sync for SPICE consoles.
@MainActor
final class SpiceClipboard {
    private var handle: OpaquePointer?
    private var lastChangeCount = 0
    private var pollTimer: Timer?
    private var guestOwns = false
    private var activeEpoch: Int32?
    private var offeredText: String?

    func attach(handle: OpaquePointer, enabled: Bool) {
        stop()
        self.handle = handle
        setEnabled(enabled)
    }

    func setEnabled(_ enabled: Bool) {
        guard let handle, enabled != (activeEpoch != nil) else { return }
        let epoch = vmm_spice_clipboard_enable(handle, enabled ? 1 : 0)
        activeEpoch = enabled ? epoch : nil
        pollTimer?.invalidate()
        pollTimer = nil
        guestOwns = false
        offeredText = nil
        guard enabled else { return }
        lastChangeCount = NSPasteboard.general.changeCount
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollPasteboard(epoch: epoch) }
        }
    }

    func stop() {
        setEnabled(false)
        handle = nil
    }

    deinit { pollTimer?.invalidate() }

    private func pollPasteboard(epoch: Int32) {
        guard activeEpoch == epoch, let handle, !guestOwns else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        offeredText = pb.string(forType: .string)
        guard offeredText?.isEmpty == false else { return }
        vmm_spice_clipboard_host_grab(handle)
    }

    // MARK: - Called from the C shim (runner thread → main)

    func guestGrab(epoch: Int32, hasText: Bool) {
        guard activeEpoch == epoch else { return }
        offeredText = nil
        guestOwns = hasText
    }

    func guestRequest(epoch: Int32, type: UInt32) {
        // Reply with the text advertised by the poller. A request for an old
        // offer must not read whatever happens to be on the pasteboard now.
        guard activeEpoch == epoch, type == 1, let handle, let text = offeredText,
              !text.isEmpty else { return }
        Array(text.utf8).withUnsafeBufferPointer { buf in
            vmm_spice_clipboard_host_notify(handle, type, buf.baseAddress, buf.count)
        }
    }

    func guestRelease(epoch: Int32) {
        guard activeEpoch == epoch else { return }
        guestOwns = false
    }

    func guestData(epoch: Int32, type: UInt32, data: Data) {
        guard activeEpoch == epoch, type == 1 else { return }
        guestOwns = false
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        lastChangeCount = NSPasteboard.general.changeCount
    }
}
