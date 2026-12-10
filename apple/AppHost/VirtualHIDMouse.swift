// Mac Android Subsystem - Virtual HID Mouse over UHID (`/dev/uhid`).
//
// Creates a real Linux/Android relative HID mouse through the active
// `AndroidWindowSession` (`mas-windowd` UHID transport — no scrcpy required).
// Android registers it as a genuine hardware `SOURCE_MOUSE` device associated
// with this window's virtual display, enabling:
//   - Native Android hardware cursor in menus and desktop-style apps
//   - Android `View.requestPointerCapture()` / `SOURCE_MOUSE_RELATIVE` 360°
//     mouse-look in 3D games such as Minecraft Education
//   - Left, Right, Middle, Back, Forward buttons + vertical/horizontal scroll
//   - Full keyboard passthrough (WASD, Esc, Space, Shift, E, 1-9) to Android
//
// Cursor capture uses `CGAssociateMouseAndMouseCursorPosition(0)` + `NSCursor.hide()`
// and is guaranteed to release on ⌃⌥ (Control+Option), ⌘⇧M, focus loss, session
// end, or window close so the Mac cursor can never become trapped.
//
// Licensed under the GNU General Public License v3 or later.

import AppKit
import Carbon.HIToolbox
import CoreGraphics

@MainActor
final class VirtualHIDMouse {
    /// UHID device ID reserved for the virtual mouse (`SC_HID_ID_MOUSE = 2`;
    /// `GamepadBridge` starts at `firstID = 3`).
    static let uhidID: UInt16 = 2
    static let vendorID: UInt16 = 0x18D1   // Google / virtual HID mouse
    static let productID: UInt16 = 0x4EE8
    static let deviceName = "MAS Virtual Mouse"

    /// Standard 5-button relative HID mouse with 16-bit X/Y deltas, vertical
    /// wheel, and horizontal AC Pan wheel.
    ///
    /// Report layout (7 bytes, little-endian):
    ///   - byte 0:     buttons bitmask (0=Left, 1=Right, 2=Middle, 3=Back, 4=Forward)
    ///   - bytes 1..2: Int16 relative X (-32767...32767)
    ///   - bytes 3..4: Int16 relative Y (-32767...32767)
    ///   - byte 5:     Int8 vertical wheel (-127...127)
    ///   - byte 6:     Int8 horizontal wheel / AC Pan (-127...127)
    static let reportDescriptor = Data([
        0x05, 0x01,             // Usage Page (Generic Desktop)
        0x09, 0x02,             // Usage (Mouse)
        0xA1, 0x01,             // Collection (Application)
        0x09, 0x01,             //   Usage (Pointer)
        0xA1, 0x00,             //   Collection (Physical)
        // 5 buttons + 3-bit padding = 1 byte
        0x05, 0x09,             //     Usage Page (Button)
        0x19, 0x01,             //     Usage Minimum (Button 1 - Left)
        0x29, 0x05,             //     Usage Maximum (Button 5 - Forward)
        0x15, 0x00,             //     Logical Minimum (0)
        0x25, 0x01,             //     Logical Maximum (1)
        0x95, 0x05,             //     Report Count (5)
        0x75, 0x01,             //     Report Size (1)
        0x81, 0x02,             //     Input (Data, Variable, Absolute)
        0x95, 0x01,             //     Report Count (1)
        0x75, 0x03,             //     Report Size (3)
        0x81, 0x01,             //     Input (Constant)
        // Relative X, Y (Int16 each = 4 bytes)
        0x05, 0x01,             //     Usage Page (Generic Desktop)
        0x09, 0x30,             //     Usage (X)
        0x09, 0x31,             //     Usage (Y)
        0x16, 0x01, 0x80,       //     Logical Minimum (-32767)
        0x26, 0xFF, 0x7F,       //     Logical Maximum (32767)
        0x75, 0x10,             //     Report Size (16)
        0x95, 0x02,             //     Report Count (2)
        0x81, 0x06,             //     Input (Data, Variable, Relative)
        // Vertical Wheel (Int8 = 1 byte)
        0x09, 0x38,             //     Usage (Wheel)
        0x15, 0x81,             //     Logical Minimum (-127)
        0x25, 0x7F,             //     Logical Maximum (127)
        0x75, 0x08,             //     Report Size (8)
        0x95, 0x01,             //     Report Count (1)
        0x81, 0x06,             //     Input (Data, Variable, Relative)
        // Horizontal Wheel / AC Pan (Int8 = 1 byte)
        0x05, 0x0C,             //     Usage Page (Consumer)
        0x0A, 0x38, 0x02,       //     Usage (AC Pan)
        0x15, 0x81,             //     Logical Minimum (-127)
        0x25, 0x7F,             //     Logical Maximum (127)
        0x75, 0x08,             //     Report Size (8)
        0x95, 0x01,             //     Report Count (1)
        0x81, 0x06,             //     Input (Data, Variable, Relative)
        0xC0,                   //   End Collection (Physical)
        0xC0,                   // End Collection (Application)
    ])

    nonisolated static let buttonLeft: UInt8    = 1 << 0
    nonisolated static let buttonRight: UInt8   = 1 << 1
    nonisolated static let buttonMiddle: UInt8  = 1 << 2
    nonisolated static let buttonBack: UInt8    = 1 << 3
    nonisolated static let buttonForward: UInt8 = 1 << 4

    let keyboard: VirtualHIDKeyboard

    init(keyboard: VirtualHIDKeyboard? = nil) {
        self.keyboard = keyboard ?? VirtualHIDKeyboard()
    }

    weak var session: (any AndroidWindowSession)? {
        didSet {
            keyboard.session = session
            if session == nil {
                deviceCreated = false
                buttons = 0
                unlockCursor()
            }
        }
    }

    /// True while Virtual Mouse mode is turned on for this window.
    private(set) var enabled = false
    /// True while the macOS cursor is captured/hidden and driving the UHID mouse.
    private(set) var captured = false
    /// Called whenever `enabled` or `captured` changes (for toolbar tint & toast).
    var onStateChange: ((_ enabled: Bool, _ captured: Bool) -> Void)?

    private var deviceCreated = false
    private var cursorHidden = false
    private var buttons: UInt8 = 0
    private var fracX: Double = 0
    private var fracY: Double = 0
    private var scrollAccumX: Double = 0
    private var scrollAccumY: Double = 0
    /// Trackpad/mouse pointer scale multiplier (points -> HID counts).
    var sensitivity: Double = 1.5

    // MARK: - Lifecycle

    /// Enable or disable Virtual Mouse mode. Enabling registers `/dev/uhid` and
    /// captures the cursor inside `view`.
    func setEnabled(_ enable: Bool, captureIn view: NSView? = nil) {
        guard enable != enabled else {
            if enable && !captured, let view { setCaptured(true, in: view) }
            return
        }
        enabled = enable
        if enable {
            ensureDeviceCreated()
            keyboard.ensureCreated()
            setCaptured(true, in: view)
        } else {
            releaseButtonsAndUnlock()
            destroyDevice()
            keyboard.destroy()
            onStateChange?(enabled, captured)
        }
    }

    /// Capture or release the macOS cursor while keeping Virtual Mouse mode active.
    func setCaptured(_ capture: Bool, in view: NSView? = nil) {
        guard enabled else { return }
        guard capture != captured else { return }
        if capture {
            ensureDeviceCreated()
            keyboard.ensureCreated()
            captured = true
            resetAccumulators()
            focusVirtualDisplay(in: view)
            lockCursor(in: view)
        } else {
            releaseButtonsAndUnlock()
        }
        onStateChange?(enabled, captured)
    }

    /// Safely release buttons and restore the Mac cursor when the window loses focus.
    func suspendForFocusLoss() {
        guard captured || buttons != 0 else { return }
        releaseButtonsAndUnlock()
        onStateChange?(enabled, captured)
    }

    /// Called when the window is closing or the display session ends.
    func deactivate() {
        let wasActive = enabled || captured || deviceCreated
        releaseButtonsAndUnlock()
        destroyDevice()
        keyboard.destroy()
        enabled = false
        if wasActive {
            onStateChange?(enabled, captured)
        }
    }

    // MARK: - Input Routing (called from AndroidDisplayView)

    /// Returns true if the `keyDown` event was consumed by the companion UHID keyboard.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard enabled, captured else { return false }
        // Escape always releases cursor capture immediately so the Mac cursor
        // can never become trapped (matching FPS Game Controls behavior).
        if Int(event.keyCode) == kVK_Escape {
            if !event.isARepeat {
                setCaptured(false)
            }
            return true
        }
        return keyboard.handleKeyDown(event)
    }

    /// Returns true if the `keyUp` event was consumed by the companion UHID keyboard.
    func handleKeyUp(_ event: NSEvent) -> Bool {
        guard enabled else { return false }
        return keyboard.handleKeyUp(event)
    }

    /// Handles `flagsChanged`: releases cursor capture on ⌃⌥, otherwise forwards
    /// Shift / Control / Option to the companion UHID keyboard while captured.
    func handleFlagsChanged(_ event: NSEvent) -> Bool {
        guard captured else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains([.control, .option]) {
            setCaptured(false)
            return true
        }
        return keyboard.handleFlagsChanged(event)
    }

    /// Returns true if the mouse down event was consumed by Virtual Mouse.
    func handleMouseDown(button: UInt8, in view: NSView?) -> Bool {
        guard enabled else { return false }
        if !captured {
            // Clicking inside the window while Virtual Mouse is enabled re-captures the cursor.
            setCaptured(true, in: view)
            return true
        }
        buttons |= button
        sendReport(dx: 0, dy: 0, vWheel: 0, hWheel: 0)
        return true
    }

    /// Returns true if the mouse up event was consumed by Virtual Mouse.
    func handleMouseUp(button: UInt8) -> Bool {
        guard enabled else { return false }
        guard captured || (buttons & button) != 0 else { return true }
        buttons &= ~button
        sendReport(dx: 0, dy: 0, vWheel: 0, hWheel: 0)
        return true
    }

    /// Returns true if the relative mouse motion was consumed by Virtual Mouse.
    /// Must be called for `mouseMoved`, `mouseDragged`, `rightMouseDragged`, and `otherMouseDragged`.
    func handleMouseDelta(dx: CGFloat, dy: CGFloat) -> Bool {
        guard enabled else { return false }
        guard captured else { return false }
        guard dx != 0 || dy != 0 else { return true }

        fracX += Double(dx) * sensitivity
        fracY += Double(dy) * sensitivity
        let stepX = Int(fracX.rounded(.towardZero))
        let stepY = Int(fracY.rounded(.towardZero))
        fracX -= Double(stepX)
        fracY -= Double(stepY)

        guard stepX != 0 || stepY != 0 else { return true }
        sendReport(dx: stepX, dy: stepY, vWheel: 0, hWheel: 0)
        return true
    }

    /// Returns true if the scroll wheel event was consumed by Virtual Mouse.
    func handleScrollWheel(_ event: NSEvent) -> Bool {
        guard enabled, captured else { return false }
        // Trackpads emit precise point deltas; mice emit discrete line deltas.
        let divisor: Double = event.hasPreciseScrollingDeltas ? 12.0 : 1.0
        scrollAccumY += Double(event.scrollingDeltaY) / divisor
        scrollAccumX += Double(event.scrollingDeltaX) / divisor
        let vStep = Int(scrollAccumY.rounded(.towardZero))
        let hStep = Int(scrollAccumX.rounded(.towardZero))
        scrollAccumY -= Double(vStep)
        scrollAccumX -= Double(hStep)

        guard vStep != 0 || hStep != 0 else { return true }
        // HID AC Pan positive scrolls right; macOS scrollingDeltaX positive scrolls left.
        sendReport(dx: 0, dy: 0, vWheel: vStep, hWheel: -hStep)
        return true
    }

    /// Maps an `NSEvent.buttonNumber` (0=left, 1=right, 2=middle, 3=back, 4=forward)
    /// to its HID button bit.
    nonisolated static func hidButtonMask(forButtonNumber number: Int) -> UInt8? {
        switch number {
        case 0: return buttonLeft
        case 1: return buttonRight
        case 2: return buttonMiddle
        case 3: return buttonBack
        case 4: return buttonForward
        default: return nil
        }
    }

    // MARK: - HID Report Encoding

    nonisolated static func encodeReport(buttons: UInt8, dx: Int, dy: Int, vWheel: Int, hWheel: Int) -> Data {
        let cx = Int16(max(-32767, min(32767, dx)))
        let cy = Int16(max(-32767, min(32767, dy)))
        let cv = Int8(max(-127, min(127, vWheel)))
        let ch = Int8(max(-127, min(127, hWheel)))

        var report = Data(capacity: 7)
        report.append(buttons)
        let ux = UInt16(bitPattern: cx)
        let uy = UInt16(bitPattern: cy)
        report.append(UInt8(ux & 0xFF))
        report.append(UInt8(ux >> 8))
        report.append(UInt8(uy & 0xFF))
        report.append(UInt8(uy >> 8))
        report.append(UInt8(bitPattern: cv))
        report.append(UInt8(bitPattern: ch))
        return report
    }

    // MARK: - UHID Device Management

    private func ensureDeviceCreated() {
        guard !deviceCreated, let session else { return }
        session.uhidCreate(
            id: Self.uhidID,
            vendorID: Self.vendorID,
            productID: Self.productID,
            name: Self.deviceName,
            reportDescriptor: Self.reportDescriptor
        )
        deviceCreated = true
    }

    private func destroyDevice() {
        guard deviceCreated else { return }
        deviceCreated = false
        session?.uhidDestroy(id: Self.uhidID)
    }

    private func sendReport(dx: Int, dy: Int, vWheel: Int, hWheel: Int) {
        guard deviceCreated, let session else { return }
        let report = Self.encodeReport(buttons: buttons, dx: dx, dy: dy, vWheel: vWheel, hWheel: hWheel)
        session.uhidInput(id: Self.uhidID, report: report)
    }

    private func resetAccumulators() {
        fracX = 0
        fracY = 0
        scrollAccumX = 0
        scrollAccumY = 0
    }

    /// Sends a single `SOURCE_MOUSE` hover event to the centre of this window's
    /// virtual display so Android focuses the display and mouse-aware games
    /// (such as Minecraft Education) immediately enter mouse mode / request
    /// pointer capture.
    private func focusVirtualDisplay(in view: NSView?) {
        guard let session else { return }
        let frame = (view as? AndroidDisplayView)?.frameSize ?? CGSize(width: 1280, height: 720)
        let cx = max(0, Int((frame.width / 2).rounded()))
        let cy = max(0, Int((frame.height / 2).rounded()))
        session.injectTouch(.hoverMove, x: cx, y: cy, pointer: AndroidTouchAction.pointerMouse,
                            pressure: 0, actionButton: 0, buttons: 0)
    }

    private func releaseButtonsAndUnlock() {
        keyboard.releaseAllKeys()
        if buttons != 0 {
            buttons = 0
            sendReport(dx: 0, dy: 0, vWheel: 0, hWheel: 0)
        }
        resetAccumulators()
        unlockCursor()
    }

    // MARK: - Cursor Capture

    private func lockCursor(in view: NSView?) {
        if let view, let window = view.window {
            let rectInWindow = view.convert(view.bounds, to: nil)
            let rectOnScreen = window.convertToScreen(rectInWindow)
            if let primaryHeight = NSScreen.screens.first?.frame.height {
                let cgPoint = CGPoint(x: rectOnScreen.midX, y: primaryHeight - rectOnScreen.midY)
                CGWarpMouseCursorPosition(cgPoint)
            }
        }
        CGAssociateMouseAndMouseCursorPosition(0)
        if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }
    }

    private func unlockCursor() {
        captured = false
        CGAssociateMouseAndMouseCursorPosition(1)
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
    }
}
