import Foundation

/// Plain-language speech derived from a reply or a tool milestone.
///
/// The full reply remains the thing to display. These helpers only choose a bounded portion that is comfortable to
/// hear, and they deliberately have no dependency on a controller, a speech synthesizer, or UI tool descriptions.
public enum WandaSpeech {
    /// The opening, self-contained part of a reply, suitable for reading aloud.
    ///
    /// Markdown decoration and code blocks are omitted, while the words of the remaining prose are retained. Complete
    /// sentences are preferred. A single overlong sentence ends at a word or clause boundary with an ellipsis rather
    /// than cutting off in the middle of a word. The result never exceeds `maxCharacters`.
    public static func spokenSummary(_ reply: String, maxCharacters: Int = 700, maxSentences: Int = 4) -> String {
        let limit = max(0, maxCharacters)
        guard limit > 0 else { return "" }
        let clean = prose(reply)
        guard !clean.isEmpty else { return "" }
        let pieces = sentences(in: clean)
        let sentenceLimit = max(1, maxSentences)
        if clean.count <= limit && pieces.count <= sentenceLimit { return clean }
        var selected: [String] = []
        var length = 0
        for sentence in pieces.prefix(sentenceLimit) {
            let addedLength = sentence.count + (selected.isEmpty ? 0 : 1)
            if length + addedLength > limit { break }
            selected.append(sentence)
            length += addedLength
        }
        if !selected.isEmpty { return selected.joined(separator: " ") }
        return continuation(of: clean, limit: limit)
    }

    /// A short, human update for a meaningful tool milestone. Returns nil for routine calls that would make a voice
    /// assistant narrate every little action. `toolPreview` is used only to recognize kinds of checks; it is never
    /// spoken. A successful outcome is included only when it is plain, non-sensitive prose.
    public static func progressSummary(toolName: String, toolPreview: String = "", success: Bool? = nil,
                                       outcomeSummary: String? = nil) -> String? {
        let name = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let milestone = Milestone(toolName: name, toolPreview: toolPreview) else { return nil }
        switch success {
        case nil:
            return milestone.start
        case false:
            return milestone.failure
        case true:
            if let outcome = outcomeSummary.flatMap(safeOutcome) {
                return outcome + " " + milestone.continuation
            }
            return milestone.success
        }
    }

    /// Value-based pacing for spoken progress. A caller keeps the budget, asks `shouldSpeak`, and replaces it with
    /// `recording` only after actually speaking. No clocks or mutable global state are hidden in this type.
    public struct ProgressBudget: Equatable, Sendable {
        public let lastUpdateAt: Date?
        public let lastMilestone: String?

        public init(lastUpdateAt: Date? = nil, lastMilestone: String? = nil) {
            self.lastUpdateAt = lastUpdateAt
            self.lastMilestone = lastMilestone
        }

        /// Ordinary updates wait for the requested interval (clamped to 12...20 seconds). A genuinely significant
        /// change may speak sooner, but still has a four-second floor. Repeating the same milestone is never useful.
        public func shouldSpeak(milestone: String, at now: Date, significantChange: Bool = false,
                                minimumInterval: TimeInterval = 16) -> Bool {
            let key = milestoneKey(milestone)
            guard !key.isEmpty else { return false }
            if let lastMilestone, milestoneKey(lastMilestone) == key { return false }
            guard let lastUpdateAt else { return true }
            let elapsed = now.timeIntervalSince(lastUpdateAt)
            guard elapsed >= 0 else { return false }
            if significantChange { return elapsed >= 4 }
            let interval = minimumInterval.isFinite ? min(20, max(12, minimumInterval)) : 16
            return elapsed >= interval
        }

        /// A new budget remembering an update, leaving this value unchanged.
        public func recording(milestone: String, at now: Date) -> ProgressBudget {
            let key = milestoneKey(milestone)
            guard !key.isEmpty else { return self }
            return ProgressBudget(lastUpdateAt: now, lastMilestone: key)
        }
    }

    // MARK: Reply prose

    private static func prose(_ text: String) -> String {
        var lines: [String] = []
        var fence: Character?
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let marker = fenceMarker(line) {
                if fence == nil { fence = marker } else if fence == marker { fence = nil }
                continue
            }
            guard fence == nil else { continue }
            if line.hasPrefix(">") {
                line = String(line.drop(while: { $0 == ">" })).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty, !isStructuredLine(line) else { continue }
            line = strippingMarkdown(line)
            if !line.isEmpty { lines.append(line) }
        }
        return normalizeWhitespace(lines.joined(separator: " "))
    }

    private static func fenceMarker(_ line: String) -> Character? {
        if line.hasPrefix("```") { return "`" }
        if line.hasPrefix("~~~") { return "~" }
        return nil
    }

    private static func isStructuredLine(_ line: String) -> Bool {
        if line.range(of: #"^\|?[\s:\-|]+\|?$"#, options: .regularExpression) != nil,
           line.contains("|") || line.contains("-") { return true }
        if line.hasPrefix("{") || line.hasPrefix("}") || line.hasPrefix("]") { return true }
        if line.hasPrefix("[") && line.hasSuffix("]") && !line.contains("](") { return true }
        if line.range(of: #"^\"[^\"]+\"\s*:"#, options: .regularExpression) != nil { return true }
        let codeStart = #"^(?:import\s+\w|func\s+\w|let\s+\w|var\s+\w|return\s+\w|if\s*\(|else\s*\{|for\s*\(|while\s*\(|struct\s+\w|class\s+\w|enum\s+\w|def\s+\w|const\s+\w|#include\b)"#
        if line.range(of: codeStart, options: .regularExpression) != nil { return true }
        return line.hasSuffix(";") && (line.contains("=") || line.contains("("))
    }

    private static func strippingMarkdown(_ line: String) -> String {
        var text = line
        text = text.replacingOccurrences(of: #"!\[([^\]]*)\]\([^\)]*\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^\)]*\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<https?://[^>]+>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^(?:[-*+]|\d+[.)])\s+"#, with: "", options: .regularExpression)
        for marker in ["**", "__", "~~", "`"] {
            text = text.replacingOccurrences(of: marker, with: "")
        }
        return normalizeWhitespace(text)
    }

    private static func sentences(in text: String) -> [String] {
        var result: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { substring, _, _, _ in
            guard let substring else { return }
            let sentence = substring.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { result.append(sentence) }
        }
        return result.isEmpty && !text.isEmpty ? [text] : result
    }

    private static func continuation(of text: String, limit: Int) -> String {
        if text.count <= limit { return text }
        guard limit > 1 else { return "…" }
        let bodyLimit = limit - 1
        let prefix = text.prefix(bodyLimit)
        let minimum = max(1, bodyLimit / 2)
        var boundary: String.Index?
        for index in prefix.indices.reversed() {
            let distance = prefix.distance(from: prefix.startIndex, to: index)
            guard distance >= minimum else { break }
            if prefix[index].isWhitespace || ";,:—–".contains(prefix[index]) {
                boundary = index
                break
            }
        }
        var body: String
        if let boundary {
            body = String(prefix[..<boundary])
            body = body.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r,;:—–"))
        } else {
            body = String(prefix)
        }
        if body.isEmpty { body = String(prefix) }
        return body + "…"
    }

    // MARK: Tool milestones

    private enum Milestone {
        case windows
        case screen
        case focus
        case navigation
        case tests
        case build
        case command
        case fileChange
        case source
        case assistance

        init?(toolName: String, toolPreview: String) {
            switch toolName {
            case "list_windows": self = .windows
            case "screenshot", "screen_watch": self = .screen
            case "focus_app": self = .focus
            case "browser_navigate", "device_open_url": self = .navigation
            case "edit", "write_file": self = .fileChange
            case "web_fetch": self = .source
            case "agent", "delegate": self = .assistance
            case "run_shell_command", "process_start":
                let preview = toolPreview.lowercased()
                if preview.range(of: #"(?:^|[\s/])(?:swift\s+test|pytest|xctest|jest|vitest|npm\s+test|pnpm\s+test|yarn\s+test)(?:$|\s)"#,
                                 options: .regularExpression) != nil || preview.contains(" test") {
                    self = .tests
                } else if preview.range(of: #"\b(?:build|xcodebuild|compile)\b"#, options: .regularExpression) != nil {
                    self = .build
                } else {
                    self = .command
                }
            default: return nil
            }
        }

        var start: String {
            switch self {
            case .windows: "I’m checking the open windows."
            case .screen: "I’m looking at the screen."
            case .focus: "I’m bringing the window into focus."
            case .navigation: "I’m opening the page."
            case .tests: "I’m running the tests."
            case .build: "I’m building the project."
            case .command: "I’m running the next check."
            case .fileChange: "I’m making the changes."
            case .source: "I’m checking the source."
            case .assistance: "I’m getting help with the next part."
            }
        }

        var success: String {
            switch self {
            case .windows: "I’ve checked the open windows. Moving to the next step."
            case .screen: "I’ve checked the screen. Moving to the next step."
            case .focus: "The window is in focus. Moving to the next step."
            case .navigation: "The page is open. Moving to the next step."
            case .tests: "The tests passed. Moving to the next step."
            case .build: "The build succeeded. Moving to the next step."
            case .command: "That check is complete. Moving to the next step."
            case .fileChange: "The changes are in place. Moving to the next step."
            case .source: "I’ve checked the source. Moving to the next step."
            case .assistance: "That part is complete. Moving to the next step."
            }
        }

        var failure: String {
            switch self {
            case .windows: "I couldn’t check the open windows. I’ll try another approach."
            case .screen: "I couldn’t see the screen. I’ll try another approach."
            case .focus: "I couldn’t bring the window into focus. I’ll try another approach."
            case .navigation: "I couldn’t open the page. I’ll try another approach."
            case .tests: "The tests didn’t pass. I’m checking what went wrong."
            case .build: "The build didn’t succeed. I’m checking what went wrong."
            case .command: "That check didn’t complete. I’m checking what went wrong."
            case .fileChange: "I couldn’t make the changes. I’m checking what went wrong."
            case .source: "I couldn’t check the source. I’ll try another approach."
            case .assistance: "That part didn’t complete. I’m checking what went wrong."
            }
        }

        var continuation: String { "Moving to the next step." }
    }

    private static func safeOutcome(_ raw: String) -> String? {
        guard !containsSensitiveData(raw), !looksTechnical(raw) else { return nil }
        let outcome = spokenSummary(raw, maxCharacters: 110, maxSentences: 1)
        guard !outcome.isEmpty else { return nil }
        if ".!?…".contains(outcome.last!) { return outcome }
        return outcome + "."
    }

    private static func containsSensitiveData(_ text: String) -> Bool {
        let patterns = [
            #"\b(?:password|passwd|pwd|secret|api[ _-]?key|access[ _-]?key|authorization|bearer|credential|private[ _-]?key|token)\b"#,
            #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
            #"\b(?:sk-(?:proj-)?|gh[pousr]_|xox[abprs]-)[A-Za-z0-9_-]{8,}\b"#,
            #"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#,
            #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#,
            #"\b[A-Za-z_][A-Za-z0-9_]*\s*=\s*[^\s]{4,}"#,
            #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#,
        ]
        return patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func looksTechnical(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.contains("```") { return true }
        let patterns = [
            #"\"[^\"]+\"\s*:"#,
            #"[\{\}]\s*$"#,
            #"\b(?:exit\s+code|stdout|stderr|stack\s+trace|traceback)\b|https?://"#,
        ]
        return patterns.contains { trimmed.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func milestoneKey(_ text: String) -> String {
        normalizeWhitespace(text).lowercased()
    }
}
