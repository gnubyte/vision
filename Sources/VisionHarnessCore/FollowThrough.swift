import Foundation

// MARK: - A reply that stops short of what it said it would do
//
// The commonest way a capable-but-small model drops a task is not a wrong answer: it is a reply like "Now let me
// take a screenshot to check." with no tool call in it. The engine takes a reply without calls as the end of the
// run, so the work stops there, mid-task, and the user has to say "continue". The same happens when the model writes
// its tool call as text the client couldn't read, and when the reply runs into the output-token limit.
//
// The prompt says so (see `WorkingRules`); this is the backstop. A reply that stops short in one of those ways gets
// an automatic follow-up asking for the call (or, if the work really is done, the result) instead of ending the run.
// It is deliberately narrow: only the reply's closing words count, a question to the user or anything that hands the
// turn back ("let me know", "if you'd like", "once you…") never does, and the engine asks at most `maxInARow` times in
// a row (`maxCutOffInARow` for an answer that is only long). There is no total for a run: a tool call starts the count
// again, since each stop it was asked past led to more work. When the count is used up the run ends and says what it
// stopped short of (`RunResult.unfinished`). Nothing runs on the model's behalf: the follow-up only hands the turn back
// to it, and any call it then makes goes through the usual permission checks. (Qwen's live harness, a voice assistant,
// declines to repair spoken promises at all — there a promise is not the user's authorization. Here the user has
// already given the task.)

public enum FollowThrough {
    /// How a reply without tool calls stopped short.
    public enum Gap: Equatable, Sendable {
        /// Its closing words announce a next step ("Let me check the logs."), and nothing was called.
        case announced(String)
        /// It carries a tool call written as text that the client could not read.
        case unreadableToolCall
        /// It ran into the output-token limit.
        case cutOff
        /// Nothing came back in the middle of the work, however often the model was asked. (Never found by `gap`: only
        /// the engine knows that there was work.)
        case silent
    }

    /// Follow-ups in a row (no tool call in between) before the run is allowed to end anyway. A blank reply in the
    /// middle of the work is asked again as often.
    public static let maxInARow = 2
    /// The same for a reply that ran into the output limit with something written: each one adds to the answer, so a
    /// long one on a server with a small limit is let through — but not for ever, or a model that only repeats itself
    /// would never stop. (One cut off before it wrote anything has `maxInARow`.)
    public static let maxCutOffInARow = 10

    /// Tags the automatic message (`LLMMessage.imageSource`), so it is never taken for the user's own words.
    public static let source = "follow-through"

    /// Why a reply that called no tools hasn't finished, or nil when it reads as a finished reply. An announced next
    /// step counts only once the model has been working with tools in this run, or when the reply ends on a colon
    /// (a call that never came) — a conversational "I'll write that up" in a plain chat is left alone.
    public static func gap(in reply: String, finishReason: String?, workedWithTools: Bool) -> Gap? {
        if hitOutputLimit(finishReason) { return .cutOff }
        if hasToolCallMarkup(reply) { return .unreadableToolCall }
        guard let sentence = announcement(in: reply) else { return nil }
        if workedWithTools { return .announced(sentence) }
        let closing = closingLine(of: reply) ?? ""
        return closing.hasSuffix(":") ? .announced(sentence) : nil
    }

    /// Whether a reply ended because it used up its output tokens.
    static func hitOutputLimit(_ finishReason: String?) -> Bool {
        guard let finishReason else { return false }
        return ["length", "max_tokens"].contains(finishReason.lowercased())
    }

    /// The automatic message for a gap.
    public static func nudge(for gap: Gap) -> String {
        switch gap {
        case .announced(let sentence):
            return "[Automatic message, not from the user: your last reply ended with \u{201C}\(sentence)\u{201D} but made no tool call, so nothing happened. If there is more to do, make the call now, in this reply. If the task is already finished, say so and give the result.]"
        case .unreadableToolCall:
            return "[Automatic message, not from the user: your last reply has a tool call written as text that could not be read, so nothing ran. Make the call again with the tool-calling format, arguments as one valid JSON object.]"
        case .cutOff:
            return "[Automatic message, not from the user: your last reply was cut off by the output-token limit. Carry on from where it stopped without repeating what you already wrote. If you were writing a tool call, send a smaller one (a big file in several parts). If you were repeating yourself, stop and take another approach.]"
        case .silent:
            return "[Automatic message, not from the user: your last reply was empty. If the work is done, say in a sentence or two what you did and what the result is. If it isn't, carry on with the next step.]"
        }
    }

    // MARK: Reading the reply

    /// The reply's closing sentence(s) when they announce a next step that should have been a tool call, or nil.
    public static func announcement(in reply: String) -> String? {
        guard let line = closingLine(of: reply) else { return nil }
        let sentences = Self.sentences(in: line)
        guard let last = sentences.last else { return nil }
        // The last sentence, or the last two when the announcement comes just before a closing remark
        // ("Now let me take a screenshot. That will show the current state.").
        let tail = sentences.suffix(2)
        let text = normalized(tail.joined(separator: " "))
        if normalized(last).hasSuffix("?") { return nil }
        if handsBack.contains(where: { text.contains($0) }) { return nil }
        var plain = " " + text
        for phrase in notConditional { plain = plain.replacingOccurrences(of: phrase, with: " ") }
        if conditional.contains(where: { plain.contains($0) }) { return nil }
        guard let index = tail.lastIndex(where: { announces(normalized($0)) }) else { return nil }
        let sentence = tail[index...].joined(separator: " ")
        return sentence.count > 160 ? String(sentence.prefix(157)) + "…" : sentence
    }

    /// Whether the next move is the user's: the reply ends on a question to them, or on something it waits for. (The
    /// usual courtesy after finished work, "let me know if you'd like any changes", is neither.) `announcement` leaves
    /// more replies alone than this: there a promise is in doubt, here the work is over unless the reply says it isn't.
    public static func handsTurnBack(_ reply: String) -> Bool {
        let text = withoutCode(withoutThinking(reply))
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t*_#>-•")) }
            .filter { !$0.isEmpty }
        // The question may stand above the choices it offers.
        for line in lines.suffix(5) {
            for sentence in sentences(in: line) {
                let said = normalized(sentence)
                if courtesies.contains(where: { said.contains($0) }) { continue }
                if said.hasSuffix("?") || waitsForUser.contains(where: { said.contains($0) }) { return true }
            }
        }
        return false
    }

    /// Whether the reply carries tool-call markup outside code (where it would only be talking about the format).
    public static func hasToolCallMarkup(_ reply: String) -> Bool {
        let prose = withoutCode(withoutThinking(reply))
        if markupOpeners.contains(where: { prose.contains($0) }) { return true }
        // A bare JSON call — the whole reply is {"name": …, "arguments": …}.
        let trimmed = prose.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("{") && trimmed.hasSuffix("}") && trimmed.contains("\"name\"")
            && (trimmed.contains("\"arguments\"") || trimmed.contains("\"parameters\""))
    }

    // MARK: Pieces

    private static let LT = String(UnicodeScalar(60))   // <
    private static let GT = String(UnicodeScalar(62))   // >

    /// How tool calls start when a model writes them as text: Hermes/Qwen, Qwen3-Coder, Cline, Mistral, Kimi,
    /// DeepSeek and Llama conventions. Built at runtime, like `XMLToolCalls`' tags.
    private static let markupOpeners: [String] = [
        LT + "tool_call" + GT, LT + "function=", LT + "tool_name" + GT, "[TOOL_CALLS]",
        LT + "|tool_call_begin|" + GT, LT + "|tool_calls_section_begin|" + GT,
        LT + "\u{FF5C}tool\u{2581}call\u{2581}begin\u{FF5C}" + GT, LT + "|python_tag|" + GT,
    ]

    /// Phrases that hand the turn back to the user: the reply is waiting for them, not stopping short.
    private static let handsBack = [
        "let me know", "if you", "would you", "do you", "should i", "shall i", "want me to", "you'd like",
        "you want", "your call", "feel free", "happy to", "glad to", "i'll wait", "i will wait", "wait for you",
        "waiting for you", "i'll be here", "i will be here", "i'll leave", "i will leave", "i'll stop", "stop here",
        "i won't", "i will not", "i'll need you", "i'll need your", "need your", "need you to", "need to know",
        "your confirmation", "you confirm", "your approval", "you approve", "go-ahead", "go ahead", "say the word",
        "remember", "in mind", "noted",
    ]

    /// Phrases that say the work waits for the user (`handsTurnBack`).
    private static let waitsForUser = [
        "let me know which", "let me know what", "let me know how", "let me know when", "let me know whether", "let me know once",
        "tell me which", "tell me what", "tell me how", "tell me when", "tell me whether", "should i", "shall i",
        "i'll wait", "i will wait", "wait for you", "waiting for you", "waiting on you", "i need you to", "i'll need you",
        "i need your", "i'll need your", "need to know", "your confirmation", "you confirm", "your approval", "you approve",
        "your go-ahead", "say the word", "before i continue", "before i go on", "before i proceed", "once you ",
        "when you're ready", "when you are ready",
    ]
    /// What a finished reply often closes with.
    private static let courtesies = ["anything else", "let me know if", "feel free", "happy to help", "glad to help"]

    /// A future that waits on something else ("I'll pick up the results when it's done", "Once the build finishes
    /// I'll run the tests"): the run may rightly end there — a background agent reports in by itself.
    private static let conditional = [" when ", " once ", " until ", " as soon as ", " whenever "]
    /// "once" that isn't a condition.
    private static let notConditional = [" once more", " once again"]

    /// Words that start an announcement anywhere in a sentence.
    private static let anywhere = ["let me ", "i'll ", "i will ", "i'm going to ", "i am going to ", "i'm gonna ",
                                   "i shall "]
    /// Words that announce only at the start of a sentence.
    private static let atStart = ["let's ", "lets ", "time to ", "i need to ", "i should now ", "i should next ",
                                  "proceeding to ", "moving on to ", "next step"]
    /// Openers skipped before `atStart` is checked ("Great, now let's…").
    private static let leadIns = ["now", "next", "first", "then", "ok", "okay", "alright", "all right", "great",
                                  "good", "perfect", "excellent", "right", "so", "and", "finally", "lastly", "nice",
                                  "got it", "understood", "sure"]

    static func announces(_ sentence: String) -> Bool {
        let padded = " " + sentence
        if anywhere.contains(where: { padded.contains(" " + $0) }) { return true }
        var rest = Substring(sentence)
        for _ in 0...3 {
            if atStart.contains(where: { rest.hasPrefix($0) }) { return true }
            guard let lead = leadIns.first(where: { lead in
                rest.hasPrefix(lead) && rest.dropFirst(lead.count).first.map { " ,!.".contains($0) } == true
            }) else { return false }
            rest = rest.dropFirst(lead.count).drop { " ,!.".contains($0) }
        }
        return false
    }

    /// The last line of prose: outside thinking, markdown decoration trimmed. Nil when the reply ends in code.
    static func closingLine(of reply: String) -> String? {
        let text = withoutThinking(reply).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasSuffix("```"), !text.hasSuffix("~~~") else { return nil }
        guard let raw = text.components(separatedBy: .newlines).last(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        var line = raw.trimmingCharacters(in: .whitespaces)
        for marker in ["- ", "* ", "> ", "• "] where line.hasPrefix(marker) { line.removeFirst(marker.count) }
        line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        while line.hasPrefix("#") { line.removeFirst() }
        line = line.trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    /// A line split after ". ", "! " and "? ", keeping the punctuation.
    static func sentences(in line: String) -> [String] {
        var out: [String] = []
        var current = ""
        var previous: Character?
        for character in line {
            if character == " ", let p = previous, ".!?".contains(p), !current.isEmpty {
                out.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { out.append(rest) }
        return out
    }

    /// Lowercased, typographic apostrophes made plain.
    private static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
    }

    /// The reply without `<think>…</think>` (and without an unclosed thinking block's opening part).
    static func withoutThinking(_ text: String) -> String {
        let open = LT + "think" + GT, close = LT + "/think" + GT
        var out = text
        while let end = out.range(of: close) {
            let start = out.range(of: open, range: out.startIndex..<end.lowerBound)?.lowerBound ?? out.startIndex
            out.removeSubrange(start..<end.upperBound)
        }
        return out
    }

    /// The text without fenced code blocks and `inline code`.
    static func withoutCode(_ text: String) -> String {
        var kept: [String] = []
        var inFence = false
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { inFence.toggle(); continue }
            if !inFence { kept.append(line) }
        }
        // Inline code: drop what sits between pairs of backticks.
        var out = ""
        var inCode = false
        for character in kept.joined(separator: "\n") {
            if character == "`" { inCode.toggle(); continue }
            if !inCode { out.append(character) }
        }
        return out
    }
}
