import Foundation
import CoreGraphics

// MARK: - Typing and keys, said the way each device takes them

public enum DeviceInput {

    // MARK: Android: adb shell input

    /// The shell commands that type a text on Android, what they type, and what had to change.
    public struct AndroidTyping: Sendable, Equatable {
        /// Device-shell command lines, run one by one with `adb shell`.
        public var commands: [String]
        public var typed: String
        /// "é→e, “→\"" for characters typed as their nearest ASCII, or nil.
        public var replaced: String?
        /// Characters with no key at all (日本, emoji), or nil.
        public var dropped: String?
    }

    /// `input text` takes one argument, turns "%s" into a space (there is no other way to send one) and types only
    /// printable ASCII. So the text goes in single quotes (the device shell then leaves every character alone),
    /// spaces become "%s", a literal "%s" is split over two commands so it isn't read as a space, line breaks and tabs
    /// are sent as keys, and other characters are typed as their nearest ASCII (é → e, “ → ") or left out.
    public static func androidTyping(_ text: String) -> AndroidTyping {
        let ascii = plainASCII(text)
        let plain = Array(ascii.text)

        var commands: [String] = []
        var chunk = ""
        var typed = ""
        func flush() {
            guard !chunk.isEmpty else { return }
            commands.append("input text " + shellQuote(chunk))
            chunk = ""
        }
        for (index, character) in plain.enumerated() {
            switch character {
            case "\n":
                flush()
                commands.append("input keyevent KEYCODE_ENTER")
            case "\t":
                flush()
                commands.append("input keyevent KEYCODE_TAB")
            case " ":
                chunk += "%s"
            case "%":
                chunk += "%"
                // "%s" in the text itself: send the % and the s separately, or input would type a space.
                if index + 1 < plain.count, plain[index + 1] == "s" { flush() }
            default:
                chunk.append(character)
            }
            typed.append(character)
        }
        flush()
        return AndroidTyping(commands: commands, typed: typed, replaced: ascii.replaced, dropped: ascii.dropped)
    }

    /// `text` as what a device's keyboard input can type: printable ASCII, line breaks and tabs as they are, other
    /// characters as their nearest ASCII (é → e, “ → ") or left out. Says what changed ("é→e, “→\"") and what was left
    /// out, or nil for each.
    public static func plainASCII(_ text: String) -> (text: String, replaced: String?, dropped: String?) {
        var plain = ""
        var replaced: [String] = []
        var dropped = ""
        for character in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") {
            if character == "\n" || character == "\t" || isPrintableASCII(character) {
                plain.append(character)
                continue
            }
            let ascii = nearestASCII(character)
            if ascii.isEmpty {
                dropped.append(character)
            } else {
                plain += ascii
                let note = "\(character)→\(ascii)"
                if !replaced.contains(note) { replaced.append(note) }
            }
        }
        return (plain, replaced.isEmpty ? nil : replaced.joined(separator: ", "), dropped.isEmpty ? nil : dropped)
    }

    /// `text` as one word for the device's shell (/system/bin/sh): in single quotes, a quote inside written as '\''.
    public static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func isPrintableASCII(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else { return false }
        return scalar.value >= 0x20 && scalar.value <= 0x7E
    }

    /// The nearest ASCII for a character that can't be typed as it is: its letter without accents, or a plain form of
    /// typographic punctuation. Empty when there is none.
    static func nearestASCII(_ character: Character) -> String {
        let text = String(character)
        if let known = plainForms[text] { return known }
        if let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 {
            if scalar.value >= 0xFF01 && scalar.value <= 0xFF5E, let ascii = Unicode.Scalar(scalar.value - 0xFEE0) {
                return String(Character(ascii)) // full-width ASCII
            }
            if scalar.properties.isWhitespace { return " " }
        }
        var bare = ""
        for scalar in text.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark { continue }
            guard scalar.value >= 0x20 && scalar.value <= 0x7E else { return "" }
            bare.unicodeScalars.append(scalar)
        }
        return bare
    }

    private static let plainForms: [String: String] = [
        "ß": "ss", "æ": "ae", "Æ": "AE", "œ": "oe", "Œ": "OE", "ø": "o", "Ø": "O", "đ": "d", "Đ": "D",
        "ł": "l", "Ł": "L", "þ": "th", "Þ": "Th", "ð": "d", "ı": "i",
        "‘": "'", "’": "'", "‚": "'", "‛": "'", "′": "'", "“": "\"", "”": "\"", "„": "\"", "‟": "\"",
        "″": "\"", "«": "\"", "»": "\"", "‹": "<", "›": ">", "–": "-", "—": "-", "―": "-", "‐": "-",
        "−": "-", "…": "...", "•": "*", "·": ".", "×": "x", "÷": "/",
    ]

    /// Plain names for the keys the agent asks for most, as Android key codes.
    private static let androidNames: [String: String] = [
        "back": "KEYCODE_BACK", "home": "KEYCODE_HOME", "enter": "KEYCODE_ENTER", "return": "KEYCODE_ENTER",
        "delete": "KEYCODE_DEL", "backspace": "KEYCODE_DEL", "del": "KEYCODE_DEL", "forward_delete": "KEYCODE_FORWARD_DEL",
        "tab": "KEYCODE_TAB", "space": "KEYCODE_SPACE", "escape": "KEYCODE_ESCAPE", "esc": "KEYCODE_ESCAPE",
        "app_switch": "KEYCODE_APP_SWITCH", "recents": "KEYCODE_APP_SWITCH", "overview": "KEYCODE_APP_SWITCH",
        "menu": "KEYCODE_MENU", "search": "KEYCODE_SEARCH", "power": "KEYCODE_POWER", "lock": "KEYCODE_POWER",
        "wakeup": "KEYCODE_WAKEUP", "wake": "KEYCODE_WAKEUP", "sleep": "KEYCODE_SLEEP",
        "volume_up": "KEYCODE_VOLUME_UP", "volume_down": "KEYCODE_VOLUME_DOWN", "volume_mute": "KEYCODE_VOLUME_MUTE",
        "mute": "KEYCODE_VOLUME_MUTE", "up": "KEYCODE_DPAD_UP", "down": "KEYCODE_DPAD_DOWN",
        "left": "KEYCODE_DPAD_LEFT", "right": "KEYCODE_DPAD_RIGHT", "center": "KEYCODE_DPAD_CENTER",
        "dpad_center": "KEYCODE_DPAD_CENTER", "page_up": "KEYCODE_PAGE_UP", "page_down": "KEYCODE_PAGE_DOWN",
        "move_home": "KEYCODE_MOVE_HOME", "move_end": "KEYCODE_MOVE_END", "notifications": "KEYCODE_NOTIFICATION",
        "notification": "KEYCODE_NOTIFICATION", "settings": "KEYCODE_SETTINGS", "camera": "KEYCODE_CAMERA",
        "paste": "KEYCODE_PASTE", "copy": "KEYCODE_COPY", "cut": "KEYCODE_CUT",
        "play_pause": "KEYCODE_MEDIA_PLAY_PAUSE", "next": "KEYCODE_MEDIA_NEXT", "previous": "KEYCODE_MEDIA_PREVIOUS",
        "ctrl": "KEYCODE_CTRL_LEFT", "control": "KEYCODE_CTRL_LEFT", "shift": "KEYCODE_SHIFT_LEFT",
        "alt": "KEYCODE_ALT_LEFT", "meta": "KEYCODE_META_LEFT",
    ]

    /// The names `androidKeyCode` knows, for the tool's description and its errors.
    public static let androidKnownKeys = "back, home, enter, delete (backspace), tab, space, escape, app_switch (recents), menu, search, power, volume_up, volume_down, up/down/left/right (D-pad), page_up, page_down, move_home, move_end, notifications, paste"

    /// The key code for "back", "volume up", "KEYCODE_TAB", "66" or a single letter or digit; nil for anything else.
    public static func androidKeyCode(_ key: String) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // One digit is that digit's key; a longer number is a raw key code (66 is Enter).
        if trimmed.count == 1, let digit = trimmed.first, digit.isASCII, digit.isNumber { return "KEYCODE_" + trimmed }
        if let number = Int(trimmed) { return number > 0 && number < 1000 ? String(number) : nil }
        let name = trimmed.lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
        if name.hasPrefix("keycode_") {
            let rest = name.dropFirst("keycode_".count)
            return !rest.isEmpty && rest.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
                ? name.uppercased() : nil
        }
        if let code = androidNames[name] { return code }
        if name.count == 1, let c = name.first, c.isASCII, c.isLetter || c.isNumber { return "KEYCODE_" + name.uppercased() }
        return nil
    }

    /// The first API level whose `input` has `keycombination` (Android 12).
    public static let keyCombinationAPI = 31

    /// The shell command for a key, a combination ("ctrl+a", `keyCombinationAPI` and later) or a long press; nil when
    /// a part isn't a key.
    public static func androidKeyCommand(_ key: String, longPress: Bool = false) -> String? {
        let parts = key.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        var codes: [String] = []
        for part in parts {
            guard let code = androidKeyCode(part) else { return nil }
            codes.append(code)
        }
        if codes.count > 1 { return "input keycombination " + codes.joined(separator: " ") }
        return longPress ? "input keyevent --longpress \(codes[0])" : "input keyevent \(codes[0])"
    }

    // MARK: iOS

    /// What a key on the iOS Simulator is: a hardware button (idb's and AXe's names), or a keyboard key as a HID usage
    /// code.
    public enum IOSKey: Sendable, Equatable {
        case button(String)
        case hid(Int)
    }

    /// The names `iosKey` knows.
    public static let iosKnownKeys = "home, lock, siri, side_button, enter (return), delete (backspace), tab, space, escape, up/down/left/right, a–z, 0–9"

    /// "home", "return", "a"… as an iOS key; nil for keys iOS doesn't have (there is no back key: tap the app's own
    /// back button, or swipe in from the left edge).
    public static func iosKey(_ key: String) -> IOSKey? {
        let name = key.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
        switch name {
        case "home": return .button("HOME")
        case "lock", "power", "sleep": return .button("LOCK")
        case "siri": return .button("SIRI")
        case "side_button", "side": return .button("SIDE_BUTTON")
        case "apple_pay": return .button("APPLE_PAY")
        case "enter", "return": return .hid(40)
        case "escape", "esc": return .hid(41)
        case "delete", "backspace", "del": return .hid(42)
        case "tab": return .hid(43)
        case "space": return .hid(44)
        case "forward_delete": return .hid(76)
        case "right": return .hid(79)
        case "left": return .hid(80)
        case "down": return .hid(81)
        case "up": return .hid(82)
        default: break
        }
        // One letter or digit is that key; a longer number is a raw HID usage code.
        if name.count == 1, let c = name.unicodeScalars.first {
            switch c.value {
            case 0x61...0x7A: return .hid(4 + Int(c.value - 0x61))       // a–z
            case 0x31...0x39: return .hid(30 + Int(c.value - 0x31))      // 1–9
            case 0x30: return .hid(39)                                   // 0
            default: return nil
            }
        }
        if let number = Int(name), number > 0, number < 256 { return .hid(number) }
        return nil
    }

    /// idb's button name as AXe writes it ("SIDE_BUTTON" → "side-button").
    public static func axeButton(_ button: String) -> String {
        button.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    // MARK: The Simulator window, with the Mac's keyboard (no idb or AXe)

    /// One key press for the Simulator window: a Mac virtual key code and whether shift (or command) is held.
    public struct MacKey: Sendable, Equatable {
        public var code: CGKeyCode
        public var shift = false
        public var command = false
    }

    /// The Mac keys that type `text` on the Simulator's hardware keyboard (a US layout: the Simulator sends key
    /// positions, not characters). Characters with no key are left out and named.
    public static func macKeys(for text: String) -> (keys: [MacKey], dropped: String) {
        var keys: [MacKey] = []
        var dropped = ""
        for character in text.replacingOccurrences(of: "\r\n", with: "\n") {
            var candidates = [character]
            if !isPrintableASCII(character), character != "\n", character != "\t" {
                candidates = Array(nearestASCII(character))
                if candidates.isEmpty { dropped.append(character); continue }
            }
            for c in candidates {
                if let key = macKey(c) { keys.append(key) } else { dropped.append(c) }
            }
        }
        return (keys, dropped)
    }

    static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    static func macKey(_ character: Character) -> MacKey? {
        switch character {
        case "\n": return KeyboardTool.keyCodes["return"].map { MacKey(code: $0) }
        case "\t": return KeyboardTool.keyCodes["tab"].map { MacKey(code: $0) }
        case " ": return KeyboardTool.keyCodes["space"].map { MacKey(code: $0) }
        default: break
        }
        if let base = shifted[character], let code = KeyboardTool.keyCodes[String(base)] {
            return MacKey(code: code, shift: true)
        }
        if character.isUppercase, character.isASCII, let code = KeyboardTool.keyCodes[character.lowercased()] {
            return MacKey(code: code, shift: true)
        }
        if let code = KeyboardTool.keyCodes[String(character)] { return MacKey(code: code) }
        return nil
    }

    /// An iOS key as a Mac key press on the Simulator window: its menu shortcuts for the buttons (Home ⇧⌘H, Lock ⌘L),
    /// the Mac's key for the rest.
    public static func macKey(for key: IOSKey) -> MacKey? {
        switch key {
        case .button("HOME"): return KeyboardTool.keyCodes["h"].map { MacKey(code: $0, shift: true, command: true) }
        case .button("LOCK"): return KeyboardTool.keyCodes["l"].map { MacKey(code: $0, command: true) }
        case .button: return nil
        case .hid(let usage):
            let names: [Int: String] = [40: "return", 41: "escape", 42: "delete", 43: "tab", 44: "space",
                                        76: "forwarddelete", 79: "right", 80: "left", 81: "down", 82: "up"]
            if let name = names[usage] { return KeyboardTool.keyCodes[name].map { MacKey(code: $0) } }
            if usage >= 4 && usage <= 29, let scalar = Unicode.Scalar(UInt32(0x61 + usage - 4)) {
                return KeyboardTool.keyCodes[String(Character(scalar))].map { MacKey(code: $0) }
            }
            if usage >= 30 && usage <= 38 { return KeyboardTool.keyCodes[String(usage - 29)].map { MacKey(code: $0) } }
            if usage == 39 { return KeyboardTool.keyCodes["0"].map { MacKey(code: $0) } }
            return nil
        }
    }
}
