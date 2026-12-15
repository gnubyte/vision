import Foundation

// MARK: - Voice input and read-aloud: the parts that are only text
//
// The Mac app's voice input (⇧⌘S) hears speech through Apple's Speech framework and writes it into the prompt as it
// firms up; its read-aloud speaks replies. What happens to the words on the way is plain string work, kept here so it
// can be tested without a microphone:
//
// - `DictationTranscript` merges the recognizer's results. A recognition task reports the whole utterance so far
//   each time, revising earlier words as it hears more; server recognition stops after about a minute, so a long
//   dictation runs as several tasks one after another, and the last result of one can land after the next has
//   started. Each task's text is kept under its number and the pieces are joined in order. On-device recognition on
//   newer systems also starts its text afresh after a pause within one task; that is noticed and the earlier text
//   kept.
// - `DictationInsertion` decides the space between what was already typed and what is dictated.
// - `VoiceCommand` notices a spoken "send it" at the end of a dictation.
// - `SpeechText` turns a markdown reply into something worth hearing: no code blocks, no link addresses, no
//   asterisks.

/// The words heard so far in one dictation, across every recognition task it took.
public struct DictationTranscript: Equatable, Sendable {
    /// One recognition task's text.
    public struct Segment: Equatable, Sendable {
        public let generation: Int
        /// Text the task reported and then started over from (on-device recognition after a pause).
        public var frozen: [String]
        /// The task's latest text.
        public var current: String
        public var isFinal: Bool
    }

    public private(set) var segments: [Segment] = []

    public init() {}

    /// A result from the task numbered `generation`: the whole of its text so far.
    public mutating func apply(_ text: String, generation: Int, isFinal: Bool) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = segments.firstIndex(where: { $0.generation == generation }) {
            var segment = segments[index]
            // A finished task's text is settled; a stray late result doesn't undo it.
            guard !segment.isFinal else { return }
            if Self.startsOver(previous: segment.current, next: text) {
                segment.frozen.append(segment.current)
            }
            segment.current = text
            segment.isFinal = isFinal
            segments[index] = segment
        } else {
            let segment = Segment(generation: generation, frozen: [], current: text, isFinal: isFinal)
            let at = segments.firstIndex(where: { $0.generation > generation }) ?? segments.endIndex
            segments.insert(segment, at: at)
        }
    }

    /// Everything heard, in order, one space between the pieces.
    public var text: String {
        segments
            .flatMap { $0.frozen + [$0.current] }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public var isEmpty: Bool { text.isEmpty }

    /// Whether a task's new text starts again rather than revising what it had: much shorter, and sharing few of the
    /// old text's leading words. A revision ("I want to" → "I wanted") keeps most of its length, or rewrites only the
    /// tail and so keeps most of the words in front; a fresh start after a pause ("I want to build an app that…" →
    /// "I also") may happen to share a first word like "I" or "The", but not half the sentence.
    public static func startsOver(previous: String, next: String) -> Bool {
        let previous = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = next.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !previous.isEmpty, !next.isEmpty else { return false }
        guard next.count * 2 < previous.count else { return false }
        let words = { (text: String) in
            text.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).map { $0.lowercased() }
        }
        let old = words(previous), new = words(next)
        let shared = zip(old, new).prefix { $0 == $1 }.count
        return shared < max(1, old.count / 2)
    }
}

/// Where dictated words meet what was typed.
public enum DictationInsertion {
    /// `text` as it goes in after `preceding` (the character before the caret, nil at the start): a space first
    /// unless the caret already follows a space or a line break, or the words begin with punctuation.
    public static func spaced(_ text: String, after preceding: Character?) -> String {
        guard !text.isEmpty, let preceding, !preceding.isWhitespace else { return text }
        if let first = text.first, ".,;:!?)]}’'\"".contains(first) { return text }
        if "([{\"‘“/".contains(preceding) { return text }
        return " " + text
    }

    /// How much of `transcript` is new after `consumed` was already written in: the part past the longest common
    /// prefix (the recognizer may have revised the last word or two of what was written), backed off to the start of
    /// a word so a revised word comes out whole rather than as its tail ("two" → "too" gives "too", not "oo").
    public static func remainder(of transcript: String, after consumed: String) -> String {
        guard !consumed.isEmpty else { return transcript }
        if transcript.hasPrefix(consumed) {
            return String(transcript.dropFirst(consumed.count)).trimmingCharacters(in: .whitespaces)
        }
        var common = zip(transcript, consumed).prefix { $0 == $1 }.count
        let characters = Array(transcript)
        let inWord = { (c: Character) in c.isLetter || c.isNumber || c == "'" || c == "’" }
        while common > 0, common < characters.count, inWord(characters[common - 1]), inWord(characters[common]) {
            common -= 1
        }
        return String(transcript.dropFirst(common)).trimmingCharacters(in: .whitespaces)
    }
}

/// A spoken instruction at the end of a dictation.
public enum VoiceCommand {
    /// Endings that send whatever comes before them. Bare "send" counts only after a sentence ends (or alone), so a
    /// prompt that merely ends with the word ("an email to send") isn't mistaken for one.
    static let sendPhrases = [
        "send it now", "send it", "send that", "send the message", "send message", "send now",
        "please send", "okay send", "ok send", "and send",
    ]

    /// When `text` ends with a send command: the text before it, trimmed (possibly empty). Nil otherwise.
    public static func strippingSend(from text: String) -> String? {
        let trailing = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?;:…"))
        let body = text.trimmingCharacters(in: trailing)
        let lower = body.lowercased()
        for phrase in sendPhrases where lower.hasSuffix(phrase) {
            let start = lower.index(lower.endIndex, offsetBy: -phrase.count)
            if start == lower.startIndex || !lower[lower.index(before: start)].isLetter {
                return Self.before(start, in: body)
            }
        }
        guard lower.hasSuffix("send") else { return nil }
        let start = lower.index(lower.endIndex, offsetBy: -4)
        if start == lower.startIndex { return "" }
        let earlier = lower[..<start].trimmingCharacters(in: .whitespaces)
        guard let last = earlier.last, ".!?,;:".contains(last) else { return nil }
        return Self.before(start, in: body)
    }

    private static func before(_ index: String.Index, in body: String) -> String {
        // `body` and its lowercased copy line up character for character for the phrases matched here.
        let offset = body.lowercased().distance(from: body.lowercased().startIndex, to: index)
        let prefix = String(body.prefix(offset))
        return prefix.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:")))
    }
}

/// A markdown reply turned into text worth reading aloud.
public enum SpeechText {
    /// What a code block becomes when spoken.
    public static let codeBlockNote = "(code block)"

    public static func plain(fromMarkdown markdown: String) -> String {
        var lines: [String] = []
        var inFence = false
        for raw in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if !inFence { lines.append(codeBlockNote) }
                inFence.toggle()
                continue
            }
            if inFence { continue }
            if let line = speakable(line: trimmed) { lines.append(line) }
        }
        // Blank runs fold to one; a heading or list item already ends its sentence.
        var out: [String] = []
        for line in lines {
            if line.isEmpty, out.last?.isEmpty ?? true { continue }
            out.append(line)
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One line, or nil to leave it out (rules, table separators).
    static func speakable(line: String) -> String? {
        var line = line
        if line.isEmpty { return "" }
        // Horizontal rules and table separator rows.
        if line.allSatisfy({ "-*_ ".contains($0) }), line.filter({ $0 != " " }).count >= 3 { return nil }
        if line.hasPrefix("|"), line.allSatisfy({ "|-: ".contains($0) }) { return nil }
        var endsSentence = false
        // Headings.
        if line.hasPrefix("#") {
            line = String(line.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            endsSentence = true
        }
        // Quotes, then list markers and task boxes.
        while line.hasPrefix(">") { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
        line = replacing(#"^([-*+]|\d{1,3}[.)])\s+"#, in: line, with: "")
        line = replacing(#"^\[[ xX]\]\s+"#, in: line, with: "")
        // Table rows: the cells, read as a list.
        if line.hasPrefix("|") {
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            line = cells.joined(separator: ", ")
            endsSentence = true
        }
        line = inline(line)
        if endsSentence, let last = line.last, !".!?:;".contains(last) { line += "." }
        return line
    }

    /// Inline markdown: images and links by their words, code by its text, emphasis and HTML tags dropped, bare
    /// addresses as "link".
    static func inline(_ text: String) -> String {
        var s = text
        s = replacing(#"!\[([^\]]*)\]\([^)]*\)"#, in: s, with: "$1")
        s = replacing(#"\[([^\]]+)\]\([^)]*\)"#, in: s, with: "$1")
        s = replacing(#"<(https?://[^>]+)>"#, in: s, with: "link")
        s = replacing(#"https?://[^\s)]*[^\s).,;:!?]"#, in: s, with: "link")
        s = replacing(#"`([^`]*)`"#, in: s, with: "$1")
        s = replacing(#"</?[A-Za-z][^>]*>"#, in: s, with: "")
        s = replacing(#"(\*\*|__)(.+?)\1"#, in: s, with: "$2")
        s = replacing(#"~~(.+?)~~"#, in: s, with: "$1")
        s = replacing(#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#, in: s, with: "$1")
        s = replacing(#"(?<![\w_])_(?!\s)(.+?)(?<!\s)_(?![\w_])"#, in: s, with: "$1")
        s = replacing(#"[ \t]{2,}"#, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespaces)
    }

    private static func replacing(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
