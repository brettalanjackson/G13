// =============================================================
//  KeyMapper.swift
//  Key remapping from G13 keys to macOS via CGEvent
// =============================================================

import Foundation
import Combine
import CoreGraphics
import ApplicationServices
import AppKit

// MARK: - KeyAction

// Represents a keyboard action: a main key plus optional modifiers.
// Parses strings like "W", "SHIFT", "RIGHTSHIFT", "CMD+C", "CTRL+SHIFT+S".
struct KeyAction: Codable, Equatable {
    let keycode: UInt16
    let shift: Bool
    let control: Bool
    let option: Bool
    let command: Bool

    static func parse(_ string: String) -> KeyAction? {
        let parts = string.uppercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var shift = false, control = false, option = false, command = false
        var mainKey: String? = nil

        for part in parts {
            switch part {
            case "SHIFT", "LEFTSHIFT", "RIGHTSHIFT":
                shift = true
            case "CTRL", "CONTROL", "LEFTCTRL", "LEFTCONTROL", "RIGHTCTRL", "RIGHTCONTROL":
                control = true
            case "ALT", "OPTION", "LEFTALT", "LEFTOPTION", "RIGHTALT", "RIGHTOPTION":
                option = true
            case "CMD", "COMMAND", "LEFTCMD", "LEFTCOMMAND", "RIGHTCMD", "RIGHTCOMMAND":
                command = true
            default:
                mainKey = part
            }
        }

        // Modifier alone (e.g. G15 mapped to "SHIFT" or "RIGHTSHIFT").
        // A single token keeps its side. "SHIFT+1" falls through below with
        // the shift flag set and the digit as the main key, which is a chord,
        // not a key to hold.
        if mainKey == nil {
            if parts.count == 1, let code = modifierKeycode(named: parts[0]) {
                return KeyAction(keycode: code, shift: false, control: false, option: false, command: false)
            }
            if shift   { return KeyAction(keycode: 0x38, shift: false, control: false, option: false, command: false) }
            if control { return KeyAction(keycode: 0x3B, shift: false, control: false, option: false, command: false) }
            if option  { return KeyAction(keycode: 0x3A, shift: false, control: false, option: false, command: false) }
            if command { return KeyAction(keycode: 0x37, shift: false, control: false, option: false, command: false) }
            return nil
        }

        guard let keycode = KeyMapper.macKeycodes[mainKey!] else {
            print("[KeyMapper] Unknown key: '\(mainKey!)'")
            return nil
        }

        return KeyAction(keycode: keycode, shift: shift, control: control, option: option, command: command)
    }

    // Left/right variants are different keycodes. The flag bits are shared,
    // so "RIGHTSHIFT+1" is still a shifted "1", while a bare "RIGHTSHIFT"
    // holds the right Shift key.
    private static func modifierKeycode(named name: String) -> UInt16? {
        switch name {
        case "SHIFT", "LEFTSHIFT":
            return 0x38
        case "RIGHTSHIFT":
            return 0x3C
        case "CTRL", "CONTROL", "LEFTCTRL", "LEFTCONTROL":
            return 0x3B
        case "RIGHTCTRL", "RIGHTCONTROL":
            return 0x3E
        case "ALT", "OPTION", "LEFTALT", "LEFTOPTION":
            return 0x3A
        case "RIGHTALT", "RIGHTOPTION":
            return 0x3D
        case "CMD", "COMMAND", "LEFTCMD", "LEFTCOMMAND":
            return 0x37
        case "RIGHTCMD", "RIGHTCOMMAND":
            return 0x36
        default:
            return nil
        }
    }

    // Human-readable name (e.g. "CMD+S", "SHIFT", "RIGHTSHIFT", "W")
    var displayName: String {
        let keyName = KeyMapper.keyName(for: keycode) ?? "?"
        var parts: [String] = []
        if command { parts.append("CMD") }
        if control { parts.append("CTRL") }
        if option  { parts.append("ALT") }
        if shift   { parts.append("SHIFT") }
        parts.append(keyName)
        return parts.joined(separator: "+")
    }
}

// MARK: - KeyMapper

class KeyMapper: ObservableObject {

    @Published var hasAccessibility = false

    // Joystick direction state (published so the UI can highlight active directions)
    @Published var joyUp = false
    @Published var joyDown = false
    @Published var joyLeft = false
    @Published var joyRight = false

    private var accessibilityTimer: Timer?
    private var terminateObserver: NSObjectProtocol?

    // Used only for flagsChanged. A private source with no suppression, so a
    // modifier press does not touch the HID system's key-repeat state and does
    // not swallow the next real key. Plain keys keep a nil source, matching
    // v1.1.0; posting them through the HID system source made held turn keys stutter.
    private let modifierEventSource: CGEventSource? = {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        return source
    }()

    // G-key or joystick direction -> modifier keycode currently held.
    // Two keys can hold Shift at once; releasing one must not release the other.
    private var heldModifiers: [String: UInt16] = [:]

    // Same key was already physically down before we posted it. Releasing
    // our hold must leave that physical Shift alone.
    private var physicalModifierAtPress: Set<UInt16> = []
    // After release, keep ignoring keyState for these keys until the resync
    // has had a chance to see the release. Otherwise a late key event that
    // still carries Shift puts the modifier back and the next resync would
    // believe it is a real Shift.
    private var ignoredHardwareKeys: Set<UInt16> = []
    private var releaseResyncGeneration: [UInt16: Int] = [:]

    // Copy of the synthetic modifier flags for the event tap. The tap runs on
    // the main run loop (same thread that updates this) but from a C callback,
    // so the value is marked nonisolated.
    nonisolated(unsafe) private var latchedModifierFlags: CGEventFlags = []
    nonisolated(unsafe) private var modifierTapWanted = false
    nonisolated(unsafe) private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?

    func checkAccessibility() {
        observeTermination()
        hasAccessibility = AXIsProcessTrusted()
        if !hasAccessibility {
            print("[KeyMapper] Accessibility permission required")
            let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue(): true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
            startAccessibilityPolling()
        }
    }

    // KeyMapper outlives the menu that hosts the Quit item. Releasing here
    // covers Cmd+Q and any other terminate path, not only the menu button.
    private func observeTermination() {
        guard terminateObserver == nil else { return }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.releaseAllHeldModifiers()
        }
    }

    func startAccessibilityPolling() {
        guard accessibilityTimer == nil else { return }
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let trusted = AXIsProcessTrusted()
            if trusted != self.hasAccessibility {
                DispatchQueue.main.async {
                    self.hasAccessibility = trusted
                    if trusted {
                        print("[KeyMapper] Accessibility permission granted")
                        timer.invalidate()
                        self.accessibilityTimer = nil
                    }
                }
            }
        }
    }

    // Handle a G13 key press/release. If the key has no mapping, it is ignored.
    func handleKey(name: String, isPressed: Bool, mapping: [String: KeyAction]) {
        guard hasAccessibility else { return }
        let source = "key:\(name)"
        guard let action = mapping[name] else {
            if !isPressed { releaseHeldModifier(source: source) }
            return
        }
        dispatch(action: action, source: source, keyDown: isPressed)
    }

    // Handle joystick as configurable key directions.
    // Each direction (UP/DOWN/LEFT/RIGHT) can be mapped independently.
    // Diagonals are handled by combining two directions simultaneously.
    // `deadzone` is a radius in stick counts from center (128). The stick
    // travels about 128 counts either way, so values up to 120 still leave
    // a thin band at the edge that counts as a direction.
    // A direction stays on until the stick returns `joystickHysteresis`
    // counts back inside the deadzone. Without that, a drifting stick sitting
    // on a high threshold posts keyDown/keyUp on every report and turning stutters.
    // If a direction has no mapping, it is ignored.
    func handleJoystickArrows(x: UInt8, y: UInt8, deadzone: Int, mapping: [String: KeyAction]) {
        guard hasAccessibility else { return }
        let center = 128
        let ix = Int(x)
        let iy = Int(y)

        let newUp    = directionEngaged(value: iy, center: center, deadzone: deadzone, held: joyUp, towardLow: true)
        let newDown  = directionEngaged(value: iy, center: center, deadzone: deadzone, held: joyDown, towardLow: false)
        let newLeft  = directionEngaged(value: ix, center: center, deadzone: deadzone, held: joyLeft, towardLow: true)
        let newRight = directionEngaged(value: ix, center: center, deadzone: deadzone, held: joyRight, towardLow: false)

        if newUp != joyUp {
            joyUp = newUp
            dispatchJoystick("UP", active: newUp, mapping: mapping)
        }
        if newDown != joyDown {
            joyDown = newDown
            dispatchJoystick("DOWN", active: newDown, mapping: mapping)
        }
        if newLeft != joyLeft {
            joyLeft = newLeft
            dispatchJoystick("LEFT", active: newLeft, mapping: mapping)
        }
        if newRight != joyRight {
            joyRight = newRight
            dispatchJoystick("RIGHT", active: newRight, mapping: mapping)
        }
    }

    // Drop every modifier this app is virtually holding and tell the system.
    // Used on profile changes, unplug, and quit so a Shift cannot stick.
    func releaseAllHeldModifiers() {
        let codes = Array(Set(heldModifiers.values))
        guard !codes.isEmpty else { return }
        heldModifiers.removeAll()
        latchedModifierFlags = []
        syncModifierTap()
        for code in codes {
            ignoredHardwareKeys.insert(code)
            postFlagsChanged(keycode: code)
            scheduleModifierResync(keycode: code)
        }
    }

    // Counts the stick must travel back toward center before a direction key
    // is released. Sixteen is enough to cover analog noise at a deadzone of
    // 80–120, and it is clamped so a small deadzone can still release.
    private static let joystickHysteresis = 16

    private func directionEngaged(value: Int, center: Int, deadzone: Int, held: Bool, towardLow: Bool) -> Bool {
        let margin = min(Self.joystickHysteresis, max(deadzone - 1, 0))
        let zone = held ? deadzone - margin : deadzone
        return towardLow ? value < center - zone : value > center + zone
    }

    private func dispatchJoystick(_ direction: String, active: Bool, mapping: [String: KeyAction]) {
        let source = "joy:\(direction)"
        if let action = mapping[direction] {
            dispatch(action: action, source: source, keyDown: active)
        } else if !active {
            releaseHeldModifier(source: source)
        }
    }

    // A bare Shift/Control/Option/Command (either side) is held for as long
    // as the G key or stick direction is held. A binding that already carries
    // its own flags, such as Shift+1, stays a one-shot chord.
    private func dispatch(action: KeyAction, source: String, keyDown: Bool) {
        if let keycode = standaloneModifierKeycode(for: action) {
            setHeldModifier(source: source, keycode: keycode, keyDown: keyDown)
        } else {
            if !keyDown { releaseHeldModifier(source: source) }
            sendKeyEvent(action: action, keyDown: keyDown)
        }
    }

    private func standaloneModifierKeycode(for action: KeyAction) -> UInt16? {
        guard Self.modifierBits(for: action.keycode).isEmpty == false else { return nil }
        if action.shift || action.control || action.option || action.command { return nil }
        return action.keycode
    }

    private func setHeldModifier(source: String, keycode: UInt16, keyDown: Bool) {
        if keyDown {
            if heldModifiers[source] == keycode { return }
            let previous = heldModifiers[source]
            if !heldModifiers.values.contains(keycode) {
                // Sample the physical key before we post it. After the post,
                // keyState can no longer tell our Shift from a real one.
                // While a release is still settling, keyState can still show
                // the Shift we posted. That is not a physical Shift.
                if !ignoredHardwareKeys.contains(keycode),
                   CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keycode)) {
                    physicalModifierAtPress.insert(keycode)
                }
                ignoredHardwareKeys.insert(keycode)
            }
            heldModifiers[source] = keycode
            latchedModifierFlags = syntheticFlags
            syncModifierTap()
            if let previous, previous != keycode {
                noteModifierReleased(previous)
            }
            postFlagsChanged(keycode: keycode)
        } else {
            guard let released = heldModifiers.removeValue(forKey: source) else { return }
            latchedModifierFlags = syntheticFlags
            syncModifierTap()
            noteModifierReleased(released)
            postFlagsChanged(keycode: released)
        }
    }

    private func releaseHeldModifier(source: String) {
        guard let keycode = heldModifiers.removeValue(forKey: source) else { return }
        latchedModifierFlags = syntheticFlags
        syncModifierTap()
        noteModifierReleased(keycode)
        postFlagsChanged(keycode: keycode)
    }

    // Stop counting this keycode as ours once nothing is holding it, but keep
    // ignoring HID key state until the resync finishes. A flagsChanged posted
    // in that window must not read our own Shift back in.
    private func noteModifierReleased(_ keycode: UInt16) {
        guard !heldModifiers.values.contains(keycode) else { return }
        ignoredHardwareKeys.insert(keycode)
        scheduleModifierResync(keycode: keycode)
    }

    private func scheduleModifierResync(keycode: UInt16) {
        let generation = (releaseResyncGeneration[keycode] ?? 0) + 1
        releaseResyncGeneration[keycode] = generation
        let passes: [(TimeInterval, Bool)] = [(0.03, false), (0.12, true)]
        for (delay, finalPass) in passes {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.releaseResyncGeneration[keycode] == generation else { return }
                // Another modifier may still be held. Only skip if this key
                // itself is down again.
                guard !self.heldModifiers.values.contains(keycode) else { return }
                // A key event that was stamped with Shift can land after the
                // release and put Shift back. Post the cleared state again.
                self.postFlagsChanged(keycode: keycode)
                if finalPass {
                    self.ignoredHardwareKeys.remove(keycode)
                    self.physicalModifierAtPress.remove(keycode)
                }
            }
        }
    }

    // MARK: - CGEvent injection

    // macOS treats Shift, Control, Option, and Command as flagsChanged events,
    // not as ordinary keyDown/keyUp. Posting a keyDown with a nil source only
    // sets the flag on that one event. The next G key, physical key, or click
    // is built without it, so a held Shift-bound G key produces a plain "1"
    // and does not shift-click. flagsChanged posted at the HID tap updates
    // the session modifier state those later inputs consult.
    private func postFlagsChanged(keycode: UInt16) {
        guard let event = CGEvent(
            keyboardEventSource: modifierEventSource,
            virtualKey: CGKeyCode(keycode),
            keyDown: true
        ) else { return }

        event.type = .flagsChanged
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(keycode))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        // Non-coalesced so a press and release are not merged into one event.
        var flags = mergedFlags(extra: [])
        flags.insert(Self.nonCoalesced)
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    // Same shape as v1.1.0 when this app is not holding a modifier and the
    // binding has no flags of its own: nil source, flags left unset, no
    // autorepeat override. Assigning an empty flag set, or building the event
    // from the HID system source, made a held joystick turn key stutter.
    // An app-held modifier is merged in only while one is actually down.
    private func sendKeyEvent(action: KeyAction, keyDown: Bool) {
        guard let event = CGEvent(
            keyboardEventSource: nil,
            virtualKey: CGKeyCode(action.keycode),
            keyDown: keyDown
        ) else { return }

        var flags = heldModifierMasks()
        if action.shift   { flags.insert(.maskShift) }
        if action.control { flags.insert(.maskControl) }
        if action.option  { flags.insert(.maskAlternate) }
        if action.command { flags.insert(.maskCommand) }
        if !flags.isEmpty { event.flags = flags }

        event.post(tap: .cghidEventTap)
    }

    private func heldModifierMasks() -> CGEventFlags {
        var flags: CGEventFlags = []
        for code in Set(heldModifiers.values) {
            switch code {
            case 0x38, 0x3C: flags.insert(.maskShift)
            case 0x3B, 0x3E: flags.insert(.maskControl)
            case 0x3A, 0x3D: flags.insert(.maskAlternate)
            case 0x37, 0x36: flags.insert(.maskCommand)
            default: break
            }
        }
        return flags
    }

    // Rebuild the four modifier classes from the physical keyboard, the
    // modifiers this driver is holding, and any flags that belong to this
    // binding alone (Shift+1). System flag state can still contain a modifier
    // we posted a moment ago; stripping the classes we own and putting back
    // only what is really down is what lets a release unstick Shift without
    // wiping a Shift the user is also holding on the keyboard.
    private func mergedFlags(extra: CGEventFlags) -> CGEventFlags {
        let hardware = hardwareModifierFlags()
        let synthetic = syntheticFlags
        var flags = CGEventSource.flagsState(.hidSystemState)
        flags.subtract(Self.allManagedModifierBits)
        flags.formUnion(hardware)
        flags.formUnion(synthetic)
        flags.formUnion(extra)
        return flags
    }

    private var syntheticFlags: CGEventFlags {
        var flags: CGEventFlags = []
        for code in Set(heldModifiers.values) {
            flags.formUnion(Self.modifierBits(for: code))
        }
        return flags
    }

    // HID key state is the hardware keyboard. It does not follow events we
    // post, which is how a physical Shift and a G-key Shift can be combined
    // and released independently.
    private func hardwareModifierFlags() -> CGEventFlags {
        var flags: CGEventFlags = []
        for code in Self.sidedModifierKeycodes {
            // Our own posted Shift shows up in keyState on some macOS versions.
            // Trust the sample taken before we posted it, and the other keys.
            if ignoredHardwareKeys.contains(code) {
                if physicalModifierAtPress.contains(code) {
                    flags.formUnion(Self.modifierBits(for: code))
                }
                continue
            }
            if CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) {
                flags.formUnion(Self.modifierBits(for: code))
            }
        }
        return flags
    }

    // MARK: - Event tap

    // The tap exists only while this app is holding a modifier, and it does
    // not listen to mouseMoved. A session tap on every mouse move runs on the
    // same run loop as the G13 reports and was stalling joystick key edges.
    // Clicks, drags, and physical keys are still stamped so shift-click and
    // the keyboard combine with a held G-key modifier.
    private func syncModifierTap() {
        let wanted = !heldModifiers.isEmpty
        modifierTapWanted = wanted
        guard hasAccessibility else { return }
        if wanted {
            ensureModifierTap()
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
        } else if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
    }

    private func ensureModifierTap() {
        guard hasAccessibility, eventTap == nil else { return }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.modifierTapMask,
            callback: g13ModifierTapCallback,
            userInfo: selfPtr
        ) else {
            print("[KeyMapper] Modifier event tap unavailable")
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTapSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        print("[KeyMapper] Modifier event tap installed")
    }

    nonisolated fileprivate func stampHeldModifiers(onto event: CGEvent, type: CGEventType) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if modifierTapWanted, let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return
        }
        let extra = latchedModifierFlags
        if extra.isEmpty { return }
        event.flags.formUnion(extra)
    }

    // MARK: - Modifier flag bits

    // Device-independent masks are what apps test. The low-word NX_DEVICE*
    // bits are what a real hardware modifier event carries; some clients
    // (and shift-click) ignore a flagsChanged that only has the high mask.
    private static let nonCoalesced = CGEventFlags(rawValue: 0x0000_0100)

    private static let sidedModifierKeycodes: [UInt16] = [
        0x38, 0x3C, // left / right shift
        0x3B, 0x3E, // left / right control
        0x3A, 0x3D, // left / right option
        0x37, 0x36, // left / right command
    ]

    private static func modifierBits(for keycode: UInt16) -> CGEventFlags {
        switch keycode {
        case 0x38: return union(.maskShift, 0x0000_0002)       // left shift
        case 0x3C: return union(.maskShift, 0x0000_0004)       // right shift
        case 0x3B: return union(.maskControl, 0x0000_0001)     // left control
        case 0x3E: return union(.maskControl, 0x0000_2000)     // right control
        case 0x3A: return union(.maskAlternate, 0x0000_0020)   // left option
        case 0x3D: return union(.maskAlternate, 0x0000_0040)   // right option
        case 0x37: return union(.maskCommand, 0x0000_0008)     // left command
        case 0x36: return union(.maskCommand, 0x0000_0010)     // right command
        default:   return []
        }
    }

    private static func union(_ flag: CGEventFlags, _ deviceBit: UInt64) -> CGEventFlags {
        var flags = flag
        flags.insert(CGEventFlags(rawValue: deviceBit))
        return flags
    }

    private static let allManagedModifierBits: CGEventFlags = {
        var flags: CGEventFlags = []
        for code in sidedModifierKeycodes {
            flags.formUnion(modifierBits(for: code))
        }
        return flags
    }()

    private static let modifierTapMask: CGEventMask = {
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel,
        ]
        return types.reduce(0) { mask, type in
            mask | (CGEventMask(1) << CGEventMask(type.rawValue))
        }
    }()

    // MARK: - macOS keycodes

    // Stable names for keycodes that have more than one label. Dictionary
    // order is not stable, and capture/display must keep storing "SHIFT"
    // (not "LEFTSHIFT") so existing profiles still match.
    private static let canonicalKeyNames: [UInt16: String] = [
        0x38: "SHIFT",
        0x3C: "RIGHTSHIFT",
        0x3B: "CTRL",
        0x3E: "RIGHTCTRL",
        0x3A: "ALT",
        0x3D: "RIGHTALT",
        0x37: "CMD",
        0x36: "RIGHTCMD",
        0x39: "CAPSLOCK",
    ]

    static func keyName(for keycode: UInt16) -> String? {
        if let name = canonicalKeyNames[keycode] { return name }
        return macKeycodes.first { $0.value == keycode }?.key
    }

    static let macKeycodes: [String: UInt16] = [
        "A": 0x00, "S": 0x01, "D": 0x02, "F": 0x03, "H": 0x04,
        "G": 0x05, "Z": 0x06, "X": 0x07, "C": 0x08, "V": 0x09,
        "B": 0x0B, "Q": 0x0C, "W": 0x0D, "E": 0x0E, "R": 0x0F,
        "Y": 0x10, "T": 0x11, "U": 0x20, "I": 0x22, "O": 0x1F,
        "P": 0x23, "L": 0x25, "J": 0x26, "K": 0x28, "N": 0x2D,
        "M": 0x2E,
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "5": 0x17,
        "6": 0x16, "7": 0x1A, "8": 0x1C, "9": 0x19, "0": 0x1D,
        "ESCAPE": 0x35, "ESC": 0x35, "TAB": 0x30, "SPACE": 0x31,
        "RETURN": 0x24, "ENTER": 0x24,
        "DELETE": 0x33, "BACKSPACE": 0x33, "FORWARDDELETE": 0x75,
        "SHIFT": 0x38, "LEFTSHIFT": 0x38, "RIGHTSHIFT": 0x3C,
        "CONTROL": 0x3B, "CTRL": 0x3B, "LEFTCONTROL": 0x3B, "LEFTCTRL": 0x3B,
        "RIGHTCONTROL": 0x3E, "RIGHTCTRL": 0x3E,
        "OPTION": 0x3A, "ALT": 0x3A, "LEFTOPTION": 0x3A, "LEFTALT": 0x3A,
        "RIGHTOPTION": 0x3D, "RIGHTALT": 0x3D,
        "COMMAND": 0x37, "CMD": 0x37, "LEFTCOMMAND": 0x37, "LEFTCMD": 0x37,
        "RIGHTCOMMAND": 0x36, "RIGHTCMD": 0x36,
        "CAPSLOCK": 0x39,
        "UP": 0x7E, "DOWN": 0x7D, "LEFT_ARROW": 0x7B, "RIGHT_ARROW": 0x7C,
        "F1": 0x7A, "F2": 0x78, "F3": 0x63, "F4": 0x76,
        "F5": 0x60, "F6": 0x61, "F7": 0x62, "F8": 0x64,
        "F9": 0x65, "F10": 0x6D, "F11": 0x67, "F12": 0x6F,
        "MINUS": 0x1B, "EQUAL": 0x18,
        "LEFTBRACKET": 0x21, "RIGHTBRACKET": 0x1E,
        "BACKSLASH": 0x2A, "SEMICOLON": 0x29, "QUOTE": 0x27,
        "COMMA": 0x2B, "PERIOD": 0x2F, "DOT": 0x2F,
        "SLASH": 0x2C, "GRAVE": 0x32,
        "HOME": 0x73, "END": 0x77,
        "PAGEUP": 0x74, "PAGEDOWN": 0x79,
    ]
}

// File-level and nonisolated so it can be a C function pointer. Default actor
// isolation for this target is MainActor, which a CGEvent tap callback cannot be.
private nonisolated func g13ModifierTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let mapper = Unmanaged<KeyMapper>.fromOpaque(userInfo).takeUnretainedValue()
    mapper.stampHeldModifiers(onto: event, type: type)
    return Unmanaged.passUnretained(event)
}
