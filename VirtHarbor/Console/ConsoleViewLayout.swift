import AppKit
import RoyalVNCKit

public func refreshConsoleViewAfterResize(_ view: NSView) {
    if let vnc = view as? VNCCAFramebufferView {
        vnc.refreshDisplayAfterResize()
    } else if let spice = view as? SpiceDisplayView {
        spice.refreshDisplay()
    }
    view.window?.invalidateCursorRects(for: view)
}

extension VNCCAFramebufferView {
    func refreshDisplayAfterResize() {
        guard settings.isScalingEnabled, let layer else { return }
        layer.contentsScale = 1
        layer.contentsGravity = scaleRatio == 1 ? .center : .resizeAspect
    }
}
