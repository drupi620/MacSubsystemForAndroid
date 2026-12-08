// Mac Android Subsystem - Virtual HID Keyboard over UHID (`/dev/uhid`).
//
// Creates a real Linux/Android USB-style HID boot keyboard (`KeyboardType: 2`,
// `Generic.kl` / `Generic.kcm`, real evdev scancodes, 6-key rollover) through
// the active `AndroidWindowSession` (`mas-windowd` UHID transport — no scrcpy).
//
// Android games such as Minecraft Education inspect `InputDevice.getDeviceIds()`
// (`hasHardwareKeyboard()` / `getKeyFromKeyCode()`) and require a genuine
// hardware keyboard device (deviceId >= 0 with real scancodes) for gameplay
// keys (W, A, S, D, T, Shift, Space, 1-9, etc.) rather than injected virtual
// KeyEvents (deviceId = -1, scanCode = 0).
//
// Licensed under the GNU General Public License v3 or later.

import AppKit
import Carbon.HIToolbox

@MainActor
final class VirtualHIDKeyboard {
    /// UHID device ID reserved for the virtual keyboard (`SC_HID_ID_KEYBOARD = 1`;
    /// mouse uses `2`, gamepads start at `3`).
    static let uhidID: UInt16 = 1
    static let vendorID: UInt16 = 0x18D1
    static let productID: UInt16 = 0x4EE7
    static let deviceName = "MAS Virtual Keyboard"

    /// Standard USB HID Boot Keyboard report descriptor (8-byte input report):
    ///   - byte 0:     modifier bitmask (LCtrl, LShift, LAlt, LGui, RCtrl, RShift, RAlt, RGui)
    ///   - byte 1:     0x00 reserved
    ///   - bytes 2..7: up to 6 simultaneous active USB HID Usage IDs (Page 0x07)
    static let reportDescriptor = Data([
        0x05, 0x01,       // Usage Page (Generic Desktop)
        0x09, 0x06,       // Usage (Keyboard)
        0xA1, 0x01,       // Collection (Application)
        // Modifier byte (8 bits: 0xE0 Left Control .. 0xE7 Right GUI)
        0x05, 0x07,       //   Usage Page (Keyboard/Keypad)
        0x19, 0xE0,       //   Usage Minimum (Left Control)
        0x29, 0xE7,       //   Usage Maximum (Right GUI)
        0x15, 0x00,       //   Logical Minimum (0)
        0x25, 0x01,       //   Logical Maximum (1)
        0x75, 0x01,       //   Report Size (1)
        0x95, 0x08,       //   Report Count (8)
        0x81, 0x02,       //   Input (Data, Variable, Absolute)
        // Reserved byte
        0x95, 0x01,       //   Report Count (1)
        0x75, 0x08,       //   Report Size (8)
        0x81, 0x01,       //   Input (Constant)
        // 6-key rollover array (USB HID Usage IDs 0x00..0x73)
        0x95, 0x06,       //   Report Count (6)
        0x75, 0x08,       //   Report Size (8)
        0x15, 0x00,       //   Logical Minimum (0)
        0x25, 0x73,       //   Logical Maximum (115 / F24)
        0x05, 0x07,       //   Usage Page (Keyboard/Keypad)
        0x19, 0x00,       //   Usage Minimum (0)
        0x29, 0x73,       //   Usage Maximum (115)
        0x81, 0x00,       //   Input (Data, Array)
        0xC0,             // End Collection
    ])

    // USB HID modifier bits (byte 0)
    static let modLeftControl: UInt8  = 1 << 0
    static let modLeftShift: UInt8    = 1 << 1
    static let modLeftAlt: UInt8      = 1 << 2
    static let modLeftGUI: UInt8      = 1 << 3
    static let modRightControl: UInt8 = 1 << 4
    static let modRightShift: UInt8   = 1 << 5
    static let modRightAlt: UInt8     = 1 << 6
    static let modRightGUI: UInt8     = 1 << 7

    weak var session: (any AndroidWindowSession)? {
        didSet {
            if session == nil {
                deviceCreated = false
                modifiers = 0
                pressedKeys.removeAll()
                pressedOrder.removeAll()
            }
        }
    }

    private var deviceCreated = false
    private var modifiers: UInt8 = 0
    /// Physical macOS keyCode -> USB HID Usage ID currently held down.
    private var pressedKeys: [UInt16: UInt8] = [:]
    /// Ordered list of active HID Usage IDs (keeps stable slot ordering in 6-key report).
    private var pressedOrder: [UInt8] = []

    // MARK: - Lifecycle

    func ensureCreated() {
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

    func releaseAllKeys() {
        let hadState = modifiers != 0 || !pressedKeys.isEmpty
        modifiers = 0
        pressedKeys.removeAll()
        pressedOrder.removeAll()
        if hadState {
            sendReport()
        }
    }

    func destroy() {
        releaseAllKeys()
        guard deviceCreated else { return }
        deviceCreated = false
        session?.uhidDestroy(id: Self.uhidID)
    }

    // MARK: - Event Handling

    /// Handles a macOS `keyDown` event. Returns true if consumed.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard deviceCreated else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Never intercept macOS Command shortcuts (⌘Q, ⌘W, ⌘Tab, ⌘⇧M, etc.).
        if flags.contains(.command) { return false }

        guard let usage = Self.hidUsage(for: event) else { return false }
        // HID keyboards report state changes only; Android handles repeat from held state.
        if event.isARepeat && pressedKeys[event.keyCode] == usage {
            return true
        }
        if let prev = pressedKeys[event.keyCode], prev != usage {
            pressedOrder.removeAll { $0 == prev }
        }
        pressedKeys[event.keyCode] = usage
        if !pressedOrder.contains(usage) {
            if pressedOrder.count >= 6 {
                pressedOrder.removeFirst()
            }
            pressedOrder.append(usage)
        }
        syncModifiers(from: flags)
        sendReport()
        return true
    }

    /// Handles a macOS `keyUp` event. Returns true if consumed.
    func handleKeyUp(_ event: NSEvent) -> Bool {
        guard deviceCreated else { return false }
        guard let usage = pressedKeys.removeValue(forKey: event.keyCode) else { return false }
        pressedOrder.removeAll { $0 == usage }
        syncModifiers(from: event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        sendReport()
        return true
    }

    /// Handles a macOS `flagsChanged` event for Shift / Control / Option.
    func handleFlagsChanged(_ event: NSEvent) -> Bool {
        guard deviceCreated else { return false }
        let code = Int(event.keyCode)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Do not forward modifiers that are part of macOS Command shortcuts (e.g. ⌘⇧M).
        if flags.contains(.command) && modifiers == 0 { return false }

        let prevModifiers = modifiers
        switch code {
        case kVK_Shift:
            setMod(Self.modLeftShift, active: flags.contains(.shift))
        case kVK_RightShift:
            setMod(Self.modRightShift, active: flags.contains(.shift))
        case kVK_Control:
            setMod(Self.modLeftControl, active: flags.contains(.control))
        case kVK_RightControl:
            setMod(Self.modRightControl, active: flags.contains(.control))
        case kVK_Option:
            setMod(Self.modLeftAlt, active: flags.contains(.option))
        case kVK_RightOption:
            setMod(Self.modRightAlt, active: flags.contains(.option))
        case kVK_CapsLock:
            // Caps Lock is a regular key in USB HID (0x39), pulse down+up on toggle.
            sendTransientKey(0x39)
            return true
        default:
            syncModifiers(from: flags)
        }

        if modifiers != prevModifiers {
            sendReport()
            return true
        }
        return false
    }

    // MARK: - Report Encoding

    nonisolated static func encodeReport(modifiers: UInt8, keys: [UInt8]) -> Data {
        var report = Data(count: 8)
        report[0] = modifiers
        report[1] = 0
        for i in 0..<min(6, keys.count) {
            report[2 + i] = keys[i]
        }
        return report
    }

    // MARK: - Key Mapping (macOS NSEvent -> USB HID Usage Page 0x07)

    nonisolated static func hidUsage(for event: NSEvent) -> UInt8? {
        // Layout-aware ASCII letters A-Z so printed keys (W, A, S, D, E, C, T)
        // work intuitively across QWERTY / AZERTY / QWERTZ layouts.
        if let base = event.charactersIgnoringModifiers,
           base.unicodeScalars.count == 1,
           let scalar = base.unicodeScalars.first {
            let v = scalar.value
            if (0x61...0x7A).contains(v) { // a-z -> 0x04..0x1D
                return UInt8(0x04 + (v - 0x61))
            }
            if (0x41...0x5A).contains(v) { // A-Z -> 0x04..0x1D
                return UInt8(0x04 + (v - 0x41))
            }
        }
        return macKeyCodeToHIDUsage[Int(event.keyCode)]
    }

    nonisolated private static let macKeyCodeToHIDUsage: [Int: UInt8] = [
        // Letters (fallback if charactersIgnoringModifiers is non-ASCII)
        kVK_ANSI_A: 0x04, kVK_ANSI_B: 0x05, kVK_ANSI_C: 0x06, kVK_ANSI_D: 0x07,
        kVK_ANSI_E: 0x08, kVK_ANSI_F: 0x09, kVK_ANSI_G: 0x0A, kVK_ANSI_H: 0x0B,
        kVK_ANSI_I: 0x0C, kVK_ANSI_J: 0x0D, kVK_ANSI_K: 0x0E, kVK_ANSI_L: 0x0F,
        kVK_ANSI_M: 0x10, kVK_ANSI_N: 0x11, kVK_ANSI_O: 0x12, kVK_ANSI_P: 0x13,
        kVK_ANSI_Q: 0x14, kVK_ANSI_R: 0x15, kVK_ANSI_S: 0x16, kVK_ANSI_T: 0x17,
        kVK_ANSI_U: 0x18, kVK_ANSI_V: 0x19, kVK_ANSI_W: 0x1A, kVK_ANSI_X: 0x1B,
        kVK_ANSI_Y: 0x1C, kVK_ANSI_Z: 0x1D,

        // Number row (1..9 = 0x1E..0x26, 0 = 0x27)
        kVK_ANSI_1: 0x1E, kVK_ANSI_2: 0x1F, kVK_ANSI_3: 0x20, kVK_ANSI_4: 0x21,
        kVK_ANSI_5: 0x22, kVK_ANSI_6: 0x23, kVK_ANSI_7: 0x24, kVK_ANSI_8: 0x25,
        kVK_ANSI_9: 0x26, kVK_ANSI_0: 0x27,

        // Core keys
        kVK_Return: 0x28,
        kVK_Escape: 0x29,
        kVK_Delete: 0x2A,          // Backspace
        kVK_Tab: 0x2B,
        kVK_Space: 0x2C,

        // Punctuation
        kVK_ANSI_Minus: 0x2D,
        kVK_ANSI_Equal: 0x2E,
        kVK_ANSI_LeftBracket: 0x2F,
        kVK_ANSI_RightBracket: 0x30,
        kVK_ANSI_Backslash: 0x31,
        kVK_ANSI_Semicolon: 0x33,
        kVK_ANSI_Quote: 0x34,
        kVK_ANSI_Grave: 0x35,
        kVK_ANSI_Comma: 0x36,
        kVK_ANSI_Period: 0x37,
        kVK_ANSI_Slash: 0x38,

        // Function keys
        kVK_F1: 0x3A, kVK_F2: 0x3B, kVK_F3: 0x3C, kVK_F4: 0x3D,
        kVK_F5: 0x3E, kVK_F6: 0x3F, kVK_F7: 0x40, kVK_F8: 0x41,
        kVK_F9: 0x42, kVK_F10: 0x43, kVK_F11: 0x44, kVK_F12: 0x45,

        // Navigation & arrows
        kVK_Help: 0x49,            // Insert
        kVK_Home: 0x4A,
        kVK_PageUp: 0x4B,
        kVK_ForwardDelete: 0x4C,
        kVK_End: 0x4D,
        kVK_PageDown: 0x4E,
        kVK_RightArrow: 0x4F,
        kVK_LeftArrow: 0x50,
        kVK_DownArrow: 0x51,
        kVK_UpArrow: 0x52,

        // Numpad
        kVK_ANSI_KeypadDivide: 0x54,
        kVK_ANSI_KeypadMultiply: 0x55,
        kVK_ANSI_KeypadMinus: 0x56,
        kVK_ANSI_KeypadPlus: 0x57,
        kVK_ANSI_KeypadEnter: 0x58,
        kVK_ANSI_Keypad1: 0x59, kVK_ANSI_Keypad2: 0x5A, kVK_ANSI_Keypad3: 0x5B,
        kVK_ANSI_Keypad4: 0x5C, kVK_ANSI_Keypad5: 0x5D, kVK_ANSI_Keypad6: 0x5E,
        kVK_ANSI_Keypad7: 0x5F, kVK_ANSI_Keypad8: 0x60, kVK_ANSI_Keypad9: 0x61,
        kVK_ANSI_Keypad0: 0x62, kVK_ANSI_KeypadDecimal: 0x63,
    ]

    // MARK: - Helpers

    private func setMod(_ bit: UInt8, active: Bool) {
        if active {
            modifiers |= bit
        } else {
            modifiers &= ~bit
        }
    }

    private func syncModifiers(from flags: NSEvent.ModifierFlags) {
        if !flags.contains(.shift) {
            modifiers &= ~(Self.modLeftShift | Self.modRightShift)
        } else if (modifiers & (Self.modLeftShift | Self.modRightShift)) == 0 {
            modifiers |= Self.modLeftShift
        }
        if !flags.contains(.control) {
            modifiers &= ~(Self.modLeftControl | Self.modRightControl)
        } else if (modifiers & (Self.modLeftControl | Self.modRightControl)) == 0 {
            modifiers |= Self.modLeftControl
        }
        if !flags.contains(.option) {
            modifiers &= ~(Self.modLeftAlt | Self.modRightAlt)
        } else if (modifiers & (Self.modLeftAlt | Self.modRightAlt)) == 0 {
            modifiers |= Self.modLeftAlt
        }
    }

    private func sendTransientKey(_ usage: UInt8) {
        guard deviceCreated, let session else { return }
        var downKeys = pressedOrder
        if !downKeys.contains(usage) {
            if downKeys.count >= 6 { downKeys.removeFirst() }
            downKeys.append(usage)
        }
        session.uhidInput(id: Self.uhidID, report: Self.encodeReport(modifiers: modifiers, keys: downKeys))
        session.uhidInput(id: Self.uhidID, report: Self.encodeReport(modifiers: modifiers, keys: pressedOrder))
    }

    private func sendReport() {
        guard deviceCreated, let session else { return }
        session.uhidInput(id: Self.uhidID, report: Self.encodeReport(modifiers: modifiers, keys: pressedOrder))
    }
}
