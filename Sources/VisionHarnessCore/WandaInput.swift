import Foundation

/// User-editable wake phrases and keyboard bindings for Wanda. These values are deliberately small, normalized, and
/// independent of AppKit so they can be tested without a keyboard or microphone.
public enum WandaInput {
    public static let defaultWakePhrases = ["hey wanda", "okay wanda", "ok wanda", "wanda", "hey jarvis", "jarvis"]

    public static func parseWakePhrases(_ raw: String) -> [String] {
        var seen: Set<String> = []
        return raw.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" })
            .map { normalizePhrase(String($0)) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func normalizePhrase(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .joined(separator: " ")
    }

    /// Match a phrase at the beginning of the utterance, including punctuation after it. A configured phrase may be
    /// recognized slightly late (ASR often leaves "hey" for a later revision), so the whole recognized request is
    /// returned for stripping, never only a substring selected by character offsets.
    public static func hasWakePhrase(_ text: String, phrases: [String]) -> String? {
        let lower = normalizePhrase(text)
        return phrases.map(normalizePhrase).filter { phrase in
            !phrase.isEmpty && (lower == phrase || lower.hasPrefix(phrase + " "))
        }.max { $0.split(separator: " ").count < $1.split(separator: " ").count }
    }

    public static func removeWakePhrase(_ text: String, phrase: String) -> String {
        // Phrases are punctuation-free after normalization; find the corresponding prefix in the original, allowing
        // commas/colons and repeated whitespace between words. Prefer exact word boundaries over arbitrary substrings.
        let words = normalizePhrase(phrase).split(separator: " ")
        guard !words.isEmpty else { return text }
        var index = text.startIndex
        for word in words {
            while index < text.endIndex, !text[index].isLetter, !text[index].isNumber { index = text.index(after: index) }
            for character in word {
                guard index < text.endIndex,
                      String(text[index]).lowercased() == String(character).lowercased() else { return text }
                index = text.index(after: index)
            }
        }
        var rest = text[index...].drop(while: { $0.isWhitespace || $0 == "," || $0 == ":" })
        if rest.first == "." { rest = rest.dropFirst() }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public struct Shortcut: Codable, Equatable, Hashable, Sendable {
        public var key: String
        public var command: Bool
        public var option: Bool
        public var control: Bool
        public var shift: Bool

        public init(key: String, command: Bool = false, option: Bool = false, control: Bool = false, shift: Bool = false) {
            self.key = key
            self.command = command
            self.option = option
            self.control = control
            self.shift = shift
        }

        public static let defaultHoldToTalk = Shortcut(key: "space", option: true)
        public static let defaultMute = Shortcut(key: "m", option: true, control: true)

        public var isValid: Bool {
            !key.isEmpty && !isReserved && (command || option || control || shift || Self.unmodifiedKeys.contains(key))
        }

        /// Existing Vision menu commands remain theirs; Wanda must not silently take them over.
        public var isReserved: Bool {
            let menuCommands: Set<Shortcut> = [
                Shortcut(key: "s", command: true),
                Shortcut(key: "s", command: true, shift: true),
                Shortcut(key: "m", command: true, shift: true),
                Shortcut(key: ".", command: true),
                Shortcut(key: ".", command: true, shift: true),
                Shortcut(key: "n", command: true),
                Shortcut(key: "n", command: true, shift: true),
                Shortcut(key: "o", command: true),
                Shortcut(key: ",", command: true),
            ]
            return menuCommands.contains(self)
        }

        public var display: String {
            (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "")
                + (Self.keyNames[key] ?? key.uppercased())
        }

        private static let unmodifiedKeys: Set<String> = ["space", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"]
        private static let keyNames = ["space": "Space", "return": "Return", "tab": "Tab", "escape": "Esc",
                                       "up": "↑", "down": "↓", "left": "←", "right": "→"]
    }
}
