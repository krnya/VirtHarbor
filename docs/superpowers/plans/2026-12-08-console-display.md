# Console display implementation plan

**Goal:** Guest-only fullscreen and click-to-capture input on macOS.

**Architecture:** Keep session ownership in GuestConsole. Reparent its AppKit display, use the rendered image rectangle for capture and input, and display cursor shapes supplied by the backend.

**Tech stack:** AppKit, Quartz, SwiftUI, RoyalVNCKit, spice-gtk.

**Spec:** `docs/superpowers/specs/2026-12-08-console-display-design.md`

- [ ] Align VNC and SPICE rendering, input coordinates and cursor rectangles in windowed and fullscreen modes.
- [ ] Connect the SPICE cursor channel, copy transient RGBA data and rebuild the bundled shim.
- [ ] Add window-local capture with Control–Option release and teardown on focus loss or disconnect.
- [ ] Move the existing console into a native fullscreen window; restore focus and layout on exit.
- [ ] Build and run the console tests. Review letterboxing, Retina, monitor changes, teardown during fullscreen and modifier release.
