import Foundation

/// A key or chord as the page's script sends it: KeyboardEvent's key, code and keyCode, the modifiers held, and the text
/// the key types (nil for keys that type nothing, and while Control, Alt or Meta is held).
public struct BrowserKey: Sendable, Equatable {
    public var key: String
    public var code: String
    public var keyCode: Int
    public var text: String?
    /// Alt, Control, Meta, Shift, in that order.
    public var modifiers: [String]

    /// What the script is given.
    public var json: JSONValue {
        var fields: [String: JSONValue] = [
            "key": .string(key), "code": .string(code), "keyCode": .number(Double(keyCode)),
            "modifiers": .array(modifiers.map { JSONValue.string($0) }),
        ]
        if let text { fields["text"] = .string(text) }
        return .object(fields)
    }

    /// "Control+Shift+K", "Enter".
    public var label: String { (modifiers + [key == " " ? "Space" : key]).joined(separator: "+") }
}

public enum BrowserKeys {
    static let modifierNames: [String: String] = [
        "alt": "Alt", "option": "Alt", "opt": "Alt",
        "control": "Control", "ctrl": "Control",
        "shift": "Shift",
        "meta": "Meta", "cmd": "Meta", "command": "Meta", "super": "Meta", "win": "Meta", "windows": "Meta",
        "controlormeta": "Meta", "cmdorctrl": "Meta", "commandorcontrol": "Meta",
    ]
    static let modifierOrder = ["Alt", "Control", "Meta", "Shift"]

    /// Named keys: KeyboardEvent.key, .code and .keyCode.
    static let named: [String: (key: String, code: String, keyCode: Int)] = [
        "enter": ("Enter", "Enter", 13), "return": ("Enter", "Enter", 13),
        "tab": ("Tab", "Tab", 9),
        "escape": ("Escape", "Escape", 27), "esc": ("Escape", "Escape", 27),
        "backspace": ("Backspace", "Backspace", 8),
        "delete": ("Delete", "Delete", 46), "del": ("Delete", "Delete", 46),
        "space": (" ", "Space", 32), "spacebar": (" ", "Space", 32),
        "arrowup": ("ArrowUp", "ArrowUp", 38), "up": ("ArrowUp", "ArrowUp", 38),
        "arrowdown": ("ArrowDown", "ArrowDown", 40), "down": ("ArrowDown", "ArrowDown", 40),
        "arrowleft": ("ArrowLeft", "ArrowLeft", 37), "left": ("ArrowLeft", "ArrowLeft", 37),
        "arrowright": ("ArrowRight", "ArrowRight", 39), "right": ("ArrowRight", "ArrowRight", 39),
        "home": ("Home", "Home", 36), "end": ("End", "End", 35),
        "pageup": ("PageUp", "PageUp", 33), "pgup": ("PageUp", "PageUp", 33),
        "pagedown": ("PageDown", "PageDown", 34), "pgdn": ("PageDown", "PageDown", 34),
        "insert": ("Insert", "Insert", 45),
    ]

    static let punctuation: [Character: (code: String, keyCode: Int)] = [
        "-": ("Minus", 189), "=": ("Equal", 187), "[": ("BracketLeft", 219), "]": ("BracketRight", 221),
        "\\": ("Backslash", 220), ";": ("Semicolon", 186), "'": ("Quote", 222), ",": ("Comma", 188),
        ".": ("Period", 190), "/": ("Slash", 191), "`": ("Backquote", 192),
    ]

    /// "Control+Shift+K", "Enter", "a", "+", "Shift++".
    public static func parse(_ chord: String) throws -> BrowserKey {
        let text = chord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            // A lone space is the space bar.
            if chord.contains(" ") { return try key(" ", modifiers: []) }
            throw BrowserArgError("key is required.")
        }
        var parts = text.components(separatedBy: "+")
        // "+" itself, and chords ending in it ("Shift++"), leave empty pieces at the end.
        var last = parts.removeLast()
        if last.isEmpty && text.hasSuffix("+") {
            last = "+"
            while parts.last == "" { parts.removeLast() }
        }
        var held: Set<String> = []
        for part in parts {
            let name = part.trimmingCharacters(in: .whitespaces).lowercased()
            guard let modifier = modifierNames[name] else {
                throw BrowserArgError("\"\(part)\" in \"\(text)\" is not a modifier (Alt, Control, Meta or Shift).")
            }
            held.insert(modifier)
        }
        // "Shift" alone is a key press too.
        if let modifier = modifierNames[last.lowercased()], parts.isEmpty {
            return BrowserKey(key: modifier, code: modifier + "Left", keyCode: modifierCode(modifier), text: nil, modifiers: [])
        }
        return try key(last, modifiers: modifierOrder.filter { held.contains($0) })
    }

    static func modifierCode(_ modifier: String) -> Int {
        switch modifier {
        case "Shift": return 16
        case "Control": return 17
        case "Alt": return 18
        default: return 91
        }
    }

    static func key(_ name: String, modifiers: [String]) throws -> BrowserKey {
        let types = !modifiers.contains("Control") && !modifiers.contains("Alt") && !modifiers.contains("Meta")
        let shift = modifiers.contains("Shift")
        if let known = named[name.lowercased()] {
            let typed: String? = known.key == " " && types ? " " : nil
            return BrowserKey(key: known.key, code: known.code, keyCode: known.keyCode, text: typed, modifiers: modifiers)
        }
        if name.count == 1, let character = name.first {
            if character.isASCII && character.isLetter {
                let upper = character.uppercased()
                let shown = shift ? upper : character.lowercased()
                return BrowserKey(key: shown, code: "Key" + upper, keyCode: Int(Character(upper).asciiValue ?? 0),
                                  text: types ? shown : nil, modifiers: modifiers)
            }
            if character.isASCII && character.isNumber {
                return BrowserKey(key: name, code: "Digit" + name, keyCode: Int(character.asciiValue ?? 0),
                                  text: types ? name : nil, modifiers: modifiers)
            }
            if let mark = punctuation[character] {
                return BrowserKey(key: name, code: mark.code, keyCode: mark.keyCode, text: types ? name : nil, modifiers: modifiers)
            }
            return BrowserKey(key: name, code: "", keyCode: 0, text: types ? name : nil, modifiers: modifiers)
        }
        let lower = name.lowercased()
        if lower.hasPrefix("f"), let number = Int(lower.dropFirst()), (1...24).contains(number) {
            return BrowserKey(key: "F\(number)", code: "F\(number)", keyCode: 111 + number, text: nil, modifiers: modifiers)
        }
        throw BrowserArgError("Unknown key \"\(name)\". Use a key name such as Enter, Escape, Tab, ArrowDown, PageDown, Backspace, Delete, Home, End, F5, or a single character.")
    }
}
