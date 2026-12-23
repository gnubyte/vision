import Foundation

// MARK: - Token estimation
//
// Character-based (≈ 4 chars/token) — the standard heuristic when the server
// won't report prompt tokens. Good enough for budgeting; the exact figure
// arrives from `usage` the moment a real turn runs.

public enum TokenEstimate {
    /// Rough token count for one message: text + tool calls + attachment payloads.
    public static func message(_ m: LLMMessage) -> Int {
        var chars = m.content?.count ?? 0
        for call in m.toolCalls ?? [] {
            chars += call.name.count + call.arguments.raw.count
        }
        var tokens = 0
        for att in m.attachments ?? [] {
            switch att.kind {
            case .image:
                // A vision model pays per patch, not per byte: a 1400x900
                // screenshot is ~1.6K tokens although its base64 is ~1M chars.
                tokens += ImageSize.tokens(for: att.data)
            case .file:
                chars += att.data.count * 4 / 3   // base64 payload
            }
        }
        return max(0, chars / 4) + tokens
    }

    /// Rough token count for a full request: system prompt + messages.
    public static func request(systemPrompt: String, messages: [LLMMessage]) -> Int {
        var total = systemPrompt.count / 4
        for m in messages { total += message(m) }
        return total
    }
}

// MARK: - Conversation compaction

/// When a transcript grows toward the model's context limit, the older part is
/// replaced by a summary the model writes, and the most recent messages are
/// kept verbatim. The plan and prompt builders here are pure and testable;
/// the summarizing LLM call lives in the app layer.
public enum Compaction {
    /// Compact once a request reaches this fraction of the window, so the next
    /// turn (prompt + output) still fits with headroom.
    public static let triggerFraction: Double = 0.75
    /// Keep this fraction of the window of recent conversation verbatim…
    public static let keepFraction: Double = 0.25
    /// …but never more than this: on a 1M window a quarter is 250K tokens,
    /// which would barely shrink anything and keep every turn slow.
    public static let maxKeepTokens = 96_000
    /// Even for small windows, keep at least this much recent context.
    public static let minKeepTokens = 4_000
    /// A manual `/compact` keeps only a short recent tail.
    public static let manualKeepFraction: Double = 0.08
    public static let manualMaxKeepTokens = 24_000
    public static let manualMinKeepTokens = 2_000
    /// Summarizing fewer than this many messages is not worth the round trip.
    public static let minSummarizable = 4

    /// Prepend this to a compacted transcript's summary message so the model
    /// (and a human reading it back from storage) knows what it is.
    public static let summaryHeader = "[Earlier conversation, compacted]\n"

    /// Between a summary and the user's own request, which follows it word for word (see `Plan.request`).
    public static let requestHeader = "[The user's request, word for word]"

    public struct Plan: Sendable {
        /// The older messages to summarize (a complete conversation: ends before
        /// a user turn, so no tool result is left orphaned).
        public let toSummarize: [LLMMessage]
        /// The recent tail to keep verbatim: starts with a user message, or, when
        /// the cut fell inside one long turn, with one of the assistant's steps.
        public let toKeep: [LLMMessage]
        /// The request size that triggered compaction.
        public let usedTokens: Int
        /// The window limit compaction is budgeted against.
        public let limit: Int
        /// The user's own words that the kept tail is still working on, when they are in the part being folded away
        /// (one long turn). `summarize` puts them back after the summary, so the work never goes on from somebody
        /// else's account of what was asked. Nil when the kept tail has them.
        public let request: String?

        init(toSummarize: [LLMMessage], toKeep: [LLMMessage], usedTokens: Int, limit: Int, request: String? = nil) {
            self.toSummarize = toSummarize
            self.toKeep = toKeep
            self.usedTokens = usedTokens
            self.limit = limit
            self.request = request
        }
    }

    /// A compaction plan when the request is over budget and the transcript can
    /// actually be split; `nil` otherwise (under the trigger, or nothing old
    /// enough to summarize).
    ///
    /// The split lands on a user-message boundary: everything before it is a
    /// finished conversation (each assistant tool-call answered by its tool
    /// result), and the kept tail begins where the user spoke again.
    ///
    /// Pass `allowAssistantBoundary: true` to also allow the cut to land on an
    /// assistant message (kept together with whatever tool results follow it,
    /// which are always contiguous — never orphaned). A subagent's entire run
    /// is one `.user` message followed by many tool round-trips, so the
    /// default (user-only) rule can never compact it at all; the app's own
    /// session compaction keeps the default so a compacted transcript still
    /// starts exactly where the display's "Compacted N messages" divider goes.
    ///
    /// `force` (a manual `/compact`) skips the trigger threshold, keeps a much
    /// shorter tail, and accepts as few as two messages to fold.
    ///
    /// When the whole budget is taken by one long turn (a user message then
    /// dozens of tool round-trips) no user boundary exists inside the keep
    /// window; rather than give up and run into the server's hard limit, the
    /// cut then falls back to an assistant boundary. The last step's results
    /// can fill the keep window by themselves (several large files read at
    /// once): the cut is then right before that step, which is kept whole.
    public static func plan(usedTokens: Int, limit: Int, transcript: [LLMMessage],
                            allowAssistantBoundary: Bool = false,
                            force: Bool = false) -> Plan? {
        guard limit > 0, !transcript.isEmpty else { return nil }
        if !force {
            let threshold = Int(Double(limit) * triggerFraction)
            guard usedTokens >= threshold else { return nil }
        }
        let keepBudget = force
            ? min(max(Int(Double(limit) * manualKeepFraction), manualMinKeepTokens), manualMaxKeepTokens)
            : min(max(Int(Double(limit) * keepFraction), minKeepTokens), maxKeepTokens)
        let minimum = force ? 2 : minSummarizable

        // Where the kept tail may begin. What the harness wrote itself (the pictures a step's tools took, a background
        // agent's report) belongs to the step before it.
        func opens(_ m: LLMMessage, assistantToo: Bool) -> Bool {
            (m.role == .user && m.imageSource == nil) || (assistantToo && m.role == .assistant)
        }

        func split(assistantToo: Bool) -> Plan? {
            var tokens = 0
            var boundary: Int? = nil
            var i = transcript.count - 1
            while i >= 0 {
                let m = transcript[i]
                tokens += TokenEstimate.message(m)
                if opens(m, assistantToo: assistantToo) { boundary = i }
                if tokens >= keepBudget { break }
                i -= 1
            }
            // A forced compaction of a short chat: keep just the last exchange. And a last step whose results alone
            // are over the budget: keep that step. (Not in the user-only pass, where the last exchange may be the
            // whole of a long turn and there would be nothing left to fold.)
            let nothingFits = boundary == nil && assistantToo
            if nothingFits || (force && (boundary ?? 0) == 0) {
                boundary = transcript.lastIndex { opens($0, assistantToo: assistantToo) }
            }
            guard let boundary, boundary > 0 else { return nil }
            let toSummarize = Array(transcript[0..<boundary])
            let toKeep = Array(transcript[boundary...])
            // Only a summary so far and nothing new to fold: not worth a call.
            let substantive = toSummarize.filter { !isSummary($0) }
            guard toSummarize.count >= minimum, !substantive.isEmpty else { return nil }
            return Plan(toSummarize: toSummarize, toKeep: toKeep, usedTokens: usedTokens, limit: limit,
                        request: request(foldedBefore: boundary, in: transcript))
        }
        return split(assistantToo: allowAssistantBoundary) ?? (allowAssistantBoundary ? nil : split(assistantToo: true))
    }

    /// Whether a message is an earlier compaction summary.
    public static func isSummary(_ m: LLMMessage) -> Bool {
        m.role == .system && (m.content ?? "").hasPrefix(summaryHeader)
    }

    // MARK: The user's request

    /// How a message the harness wrote for the model starts: never the user's own words. (The second is the app's
    /// automatic turn, such as background agents reporting in.)
    private static let automaticOpeners = ["[Automatic", "(Automatic"]
    /// How a message sent into a running turn starts (`SteeringInbox.header`, spelled out because the iPhone app is
    /// built without that file). It adds to the request, and doesn't replace it.
    static let steeringOpener = "[The user sent this while you were working."
    /// How what the app puts in front of a message starts (facts from the knowledge packs that match it, Vision's own
    /// notes for a person's chat), and what ends it.
    public static let knowledgeOpener = "[From your knowledge packs"
    public static let notesOpener = "What I keep in my own notes, for context:"
    public static let contextEnd = "\n\n---\n\n"

    /// How the request for a picture of a finished goal starts (`GoalScreenshot.request`): an errand on the side. The
    /// goal is in it, between two marks.
    static let pictureOpener = "The goal below is finished, and the user clicked"
    private static let pictureGoal = (after: "\n\nFINISHED GOAL: ", before: "\n\nBring the finished work up")

    /// Between a request and what the user wrote after it that only told the agent to go on: it can change what the
    /// request means ("just tell me how you'd do it", then "go ahead").
    static let goAheadMark = "\n\n[Then, after the agent's reply to that, the user wrote:]\n"

    /// The request the messages from `cut` on are working on, when the message that made it is before the cut: the
    /// newest one the user wrote themselves, with any that only said to go on after it. A transcript that no longer has
    /// one was compacted before, and that summary carries it.
    static func request(foldedBefore cut: Int, in transcript: [LLMMessage]) -> String? {
        let openers = automaticOpeners + [steeringOpener]
        let own = transcript.indices.filter { i in
            let m = transcript[i]
            guard m.role == .user, m.imageSource == nil else { return false }
            let said = words(of: m)
            // (A picture alone isn't in the words, but it was sent for the request before it.)
            return said.isEmpty ? m.attachments?.isEmpty == false : !openers.contains { said.hasPrefix($0) }
        }
        func onlyGoesOn(_ i: Int) -> Bool { isGoAhead(transcript[i]) || typed(in: transcript[i]).isEmpty }
        // (A "yes" after the picture of a finished goal is about the goal, not about taking the picture.)
        let made = own.last { i in
            !onlyGoesOn(i) && (i == own.last || !words(of: transcript[i]).hasPrefix(pictureOpener))
        }
        // What only said to go on since then. (In the kept tail it speaks for itself.)
        let after = own.filter { $0 > (made ?? -1) && $0 < cut && onlyGoesOn($0) }.map { i in
            let said = typed(in: transcript[i])
            if said.isEmpty { return "(an attachment, without words)" }
            let alone = transcript[i].attachments?.isEmpty != false && said == words(of: transcript[i])
            return alone ? said : said + " (with an attachment)"
        }
        if let made {
            return made < cut ? request(words(of: transcript[made]), followedBy: after) : nil
        }
        // Only go-aheads since the last compaction, or no message at all: its summary has what they were about.
        if let earlier = transcript[..<cut].last(where: isSummary).flatMap({ parts(of: $0.content ?? "").request }) {
            return request(after.isEmpty ? earlier : goalPictured(in: earlier) ?? earlier, followedBy: after)
        }
        return after.last
    }

    /// The goal a request for its picture is about, nil for any other request.
    private static func goalPictured(in request: String) -> String? {
        guard request.hasPrefix(pictureOpener), let start = request.range(of: pictureGoal.after),
              let end = request.range(of: pictureGoal.before, options: .backwards), start.upperBound < end.lowerBound else { return nil }
        return String(request[start.upperBound..<end.lowerBound])
    }

    /// `request` with the go-aheads after it, each once. One carried on from an earlier compaction may have some already.
    private static func request(_ request: String, followedBy goAheads: [String]) -> String {
        guard !goAheads.isEmpty else { return request }
        let asked = withoutGoAheads(request)
        var said = asked.count < request.count
            ? request.dropFirst(asked.count + goAheadMark.count).components(separatedBy: "\n") : []
        for words in goAheads where !said.contains(words) { said.append(words) }
        return asked + goAheadMark + said.joined(separator: "\n")
    }

    private static func withoutGoAheads(_ request: String) -> String {
        request.range(of: goAheadMark, options: .backwards).map { String(request[..<$0.lowerBound]) } ?? request
    }

    /// What the user wrote in a message, without what the harness put before it and after it (a background agent's
    /// report, a hint to the agent).
    private static func words(of message: LLMMessage) -> String {
        var words = message.content ?? ""
        for opener in [notesOpener, knowledgeOpener] where words.hasPrefix(opener) {
            if let end = words.range(of: contextEnd) { words = String(words[end.upperBound...]) }
        }
        for opener in ["\n\n[Automatic message", "\n\n[Harness note"] {
            if let note = words.range(of: opener) { words = String(words[..<note.lowerBound]) }
        }
        return words.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The words without the line that stands in for a picture: one the model can't take, or one that went to make room.
    private static func typed(in message: LLMMessage) -> String {
        let said = words(of: message)
        let note = #"(^|\n\n)\[(Attached picture [^\n]* was not sent: |[0-9]+ earlier pictures? [^\n]* rolled off: )"#
        guard let start = said.range(of: note, options: .regularExpression)?.lowerBound else { return said }
        return said[..<start].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether a message only tells the agent to go on ("continue", as the app itself suggests after a pause): the
    /// request is what the user had asked before it.
    static func isGoAhead(_ message: LLMMessage) -> Bool {
        let said = typed(in: message)
        guard said.count <= 40 else { return false }
        let plain = said.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        return goAheads.contains(plain)
    }

    /// The same for a message's words as the user typed them.
    public static func isGoAhead(_ text: String) -> Bool { isGoAhead(.user(text)) }

    private static let goAheads: Set<String> = [
        "continue", "please continue", "continue please", "go on", "please go on", "keep going", "please keep going",
        "carry on", "please carry on", "resume", "proceed", "please proceed", "go", "go ahead", "please go ahead", "next",
        "try again", "retry", "yes", "yes please", "yep", "yeah", "y", "sure", "ok", "okay", "ok go", "ok continue",
        "okay continue", "yes continue", "yes go ahead", "do it",
    ]

    /// A compaction summary taken apart: the model's note, and the request carried under it.
    static func parts(of summary: String) -> (note: String, request: String?) {
        guard let mark = summary.range(of: "\n\n" + requestHeader + "\n") else { return (summary, nil) }
        let request = String(summary[mark.upperBound...])
        return (String(summary[..<mark.lowerBound]), request.isEmpty ? nil : request)
    }

    /// The most characters a request carried word for word may take: 8% of the window, and never more than 24,000.
    static func requestLimit(window: Int) -> Int { min(24_000, Int(Double(window) * 4 * 0.08)) }

    // MARK: Summarizing

    /// A message the user sent has this many times the share of any other in the summarizing request: it is what the
    /// work is for, and there are few of them among a long run's hundreds of tool results.
    static let userShare = 4

    /// The prompt that turns `messages` into a continuity summary.
    ///
    /// Each message is capped at a share of `budgetTokens` (in characters) so
    /// the summarizing request itself fits comfortably inside the window even
    /// when it is asking about a transcript that nearly filled it.
    ///
    /// `request` is what `summarize` will put after the summary word for word
    /// (`Plan.request`). An earlier summary's own copy of it is left out here;
    /// one that a newer request has replaced is shown as something the user
    /// said, since nothing else will carry it.
    public static func summaryPrompt(for messages: [LLMMessage], budgetTokens: Int,
                                     focus: String? = nil, request: String? = nil) -> String {
        // Earlier summaries are carried forward whole (they are already
        // dense); everything else shares what is left of the budget.
        let earlier = messages.filter(isSummary).map {
            parts(of: String(($0.content ?? "").dropFirst(summaryHeader.count)))
        }
        let previous = earlier.map { $0.note }
        let carried = request.map(withoutGoAheads)
        let replaced = earlier.compactMap { $0.request }.filter { withoutGoAheads($0) != carried }
        let rest = messages.filter { !isSummary($0) }
        let previousChars = previous.reduce(0) { $0 + $1.count }
        func share(_ m: LLMMessage) -> Int { m.role == .user && m.imageSource == nil ? userShare : 1 }
        let shares = rest.reduce(replaced.count * userShare) { $0 + share($1) }
        let perShare = (budgetTokens * 4 - previousChars) / max(1, shares)
        var body = ""
        for words in replaced { body += "User: \(clip(words, max(300, perShare * userShare)))\n" }
        for m in rest {
            let perMessage = max(300, perShare * share(m))
            switch m.role {
            case .system:
                body += "System: \(clip(m.content ?? "", perMessage / 4))\n"
            case .user:
                body += "User: \(clip(m.content ?? "", perMessage))\n"
            case .assistant:
                body += "Assistant: \(clip(m.content ?? "", perMessage))"
                for call in m.toolCalls ?? [] {
                    body += " [tool call: \(call.name) \(clip(call.arguments.raw, perMessage / 3))]"
                }
                body += "\n"
            case .tool:
                body += "Tool result (\(m.name ?? "unknown")): \(clip(m.content ?? "", perMessage / 2))\n"
            }
        }
        let prior = previous.isEmpty ? "" : """

        The conversation was already compacted before. Merge this earlier summary in — keep every fact from it that still matters:
        <earlier-summary>
        \(previous.joined(separator: "\n\n"))
        </earlier-summary>

        """
        let focusLine = (focus?.isEmpty == false) ? "\nThe user asked this summary to focus on: \(focus!)\n" : ""
        return """
        The earlier part of this agent conversation is being compacted to fit the context window. \
        Write a continuity note the agent can pick up from and keep working without asking the user to repeat anything. \
        Use at most ~800 words, with these sections:

        - Task: what the user asked for and the current goal (quote the user's key requirements verbatim)
        - Decisions: important choices, constraints, and why
        - Work done: files created/edited (with paths), commands run, key results — for each result, whether a tool \
        output confirmed it (verified) or it was only attempted or said (unverified)
        - Open items: unfinished steps, unresolved errors, pending questions
        - State: exactly where the conversation stands now and the very next step. Unless the conversation shows the \
        task finished and verified, say plainly that it is still in progress
        - Key facts: 0-6 bullets of anything worth remembering across chats — durable facts about the \
        user, people they work with, project conventions, accounts/tools in play, or preferences the \
        user stated. Write each as one standalone sentence. Write "None" if there are none.
        \(focusLine)\(prior)
        Be factual and specific (paths, commands, versions, error messages). Omit small talk. \
        Output only the note.

        <conversation>
        \(body)
        </conversation>
        """
    }

    /// The "Key facts" section of a compaction summary, as standalone lines.
    /// The harness folds these into its own persistent memory, so what one
    /// long conversation learned about the user or the project outlives it.
    public static func keyFacts(from summary: String) -> [String] {
        // Find the "Key facts" heading (case-insensitive, any markdown: bold,
        // ## heading, trailing colon), take its lines until the next heading.
        // (In the model's note only: the user's request under it is no summary.)
        let lines = parts(of: summary).note.components(separatedBy: "\n")
        var index: Int?
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "*", with: "")
                .replacingOccurrences(of: "#", with: "")
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespaces)
            if t.lowercased() == "key facts" { index = i; break }
        }
        guard let start = index else { return [] }
        var facts: [String] = []
        for line in lines[(start + 1)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { break }
            let bare = trimmed
            // A new markdown heading or "Word:" line ends the section.
            let stripped = bare.replacingOccurrences(of: "*", with: "")
                .replacingOccurrences(of: "#", with: "")
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !bare.hasPrefix("-") && !bare.hasPrefix("•") && !bare.hasPrefix("*") &&
                stripped.count < 30 && !stripped.contains(" ") { break }
            var fact = bare
            for prefix in ["- ", "• ", "* "] where fact.hasPrefix(prefix) { fact = String(fact.dropFirst(prefix.count)) }
            fact = fact.trimmingCharacters(in: .whitespaces)
            if fact.isEmpty || fact.lowercased() == "none" { continue }
            facts.append(fact)
        }
        return Array(facts.prefix(8))
    }

    /// Where `clip` left something out.
    static let gapMark = " …[middle left out]… "

    /// `s` in at most `maxChars` characters: its start and its end, with the gap marked. A long message opens with what
    /// is asked, and a command's output ends with what went wrong. (What is already that short comes back as it is, so
    /// a request carried through many compactions is cut once.)
    static func clip(_ s: String, _ maxChars: Int) -> String {
        guard s.count > maxChars else { return s }
        let room = max(0, maxChars - gapMark.count)
        let head = room * 3 / 5
        return String(s.prefix(head)) + gapMark + String(s.suffix(room - head))
    }

    /// Ask any `LLMClient` for a continuity summary of a compaction plan's
    /// older half. Generic over the protocol (no app-layer transport needed),
    /// so this is what both the main session and subagents compact with.
    ///
    /// The request is budgeted at a fraction of the plan's window so the
    /// summarization call itself — clipped transcript in, summary out — stays
    /// well clear of the very limit it exists to protect. Returns `nil` on any
    /// failure (network, empty result) so the caller can keep the transcript
    /// as-is rather than lose it.
    ///
    /// When the cut fell inside a turn, the user's request follows the summary
    /// word for word, under `requestHeader` (a very long one with its middle
    /// left out).
    ///
    /// Thinking is switched off for the summary call: it is a writing task,
    /// and a reasoning model at max effort would otherwise spend minutes (and
    /// the whole output budget) thinking before writing a word.
    public static func summarize(client: any LLMClient, plan: Plan,
                                 budgetFraction: Double = 0.4,
                                 maxOutputTokens: Int = 4096,
                                 model: String = "",
                                 focus: String? = nil) async -> String? {
        // Big windows don't need a huge summary input: cap it so the call stays quick.
        let budget = min(Int(Double(plan.limit) * budgetFraction), 200_000)
        let prompt = summaryPrompt(for: plan.toSummarize, budgetTokens: budget, focus: focus, request: plan.request)
        let request = LLMRequest(systemPrompt: "You write concise, factual continuity notes for a coding agent.",
                                 messages: [.user(prompt)], tools: [],
                                 model: model, temperature: nil, maxTokens: maxOutputTokens,
                                 thinking: .off)
        var text = ""
        var finished = false
        do {
            for try await event in client.stream(request) {
                if case .text(let delta) = event { text += delta }
                if case .done = event { finished = true }
            }
        } catch {
            return nil
        }
        // Stopped mid-summary: a cut-off summary must never replace history.
        guard finished, !Task.isCancelled else { return nil }
        let trimmed = stripThinking(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let words = plan.request else { return trimmed }
        return trimmed + "\n\n" + requestHeader + "\n" + clip(words, requestLimit(window: plan.limit))
    }

    /// Drop an inline `<think>…</think>` block (servers without a reasoning
    /// parser leave it in the content).
    public static func stripThinking(_ text: String) -> String {
        guard let close = text.range(of: "</think>") else { return text }
        return String(text[close.upperBound...])
    }
}

// MARK: - Image size

/// Dimensions of an encoded image, read from its header (no decoding), and the
/// vision-token cost that implies.
public enum ImageSize {
    /// Pixels per side of one vision patch after merging (Qwen-VL family: 28).
    public static let patch = 28

    public static func dimensions(of data: Data) -> (width: Int, height: Int)? {
        let b = [UInt8](data.prefix(64 * 1024))
        // PNG: 8-byte signature, IHDR width/height at 16..23 (big endian).
        if b.count >= 24, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 {
            let w = Int(b[16]) << 24 | Int(b[17]) << 16 | Int(b[18]) << 8 | Int(b[19])
            let h = Int(b[20]) << 24 | Int(b[21]) << 16 | Int(b[22]) << 8 | Int(b[23])
            return w > 0 && h > 0 ? (w, h) : nil
        }
        // GIF: "GIF8", little-endian width/height at 6..9.
        if b.count >= 10, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 {
            let w = Int(b[6]) | Int(b[7]) << 8
            let h = Int(b[8]) | Int(b[9]) << 8
            return w > 0 && h > 0 ? (w, h) : nil
        }
        // JPEG: walk segments to the first start-of-frame marker.
        if b.count >= 4, b[0] == 0xFF, b[1] == 0xD8 {
            var i = 2
            while i + 9 < b.count {
                guard b[i] == 0xFF else { i += 1; continue }
                let marker = b[i + 1]
                if marker == 0xFF { i += 1; continue }
                if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { i += 2; continue }
                let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
                if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC {
                    let h = Int(b[i + 5]) << 8 | Int(b[i + 6])
                    let w = Int(b[i + 7]) << 8 | Int(b[i + 8])
                    return w > 0 && h > 0 ? (w, h) : nil
                }
                i += 2 + max(2, length)
            }
            return nil
        }
        // WebP: RIFF....WEBP then VP8X / VP8L / VP8 chunk.
        if b.count >= 30, b[0] == 0x52, b[1] == 0x49, b[8] == 0x57, b[9] == 0x45 {
            let fourCC = String(decoding: b[12..<16], as: UTF8.self)
            if fourCC == "VP8X" {
                let w = 1 + (Int(b[24]) | Int(b[25]) << 8 | Int(b[26]) << 16)
                let h = 1 + (Int(b[27]) | Int(b[28]) << 8 | Int(b[29]) << 16)
                return (w, h)
            }
            if fourCC == "VP8L" {
                let bits = UInt32(b[21]) | UInt32(b[22]) << 8 | UInt32(b[23]) << 16 | UInt32(b[24]) << 24
                return (Int(bits & 0x3FFF) + 1, Int((bits >> 14) & 0x3FFF) + 1)
            }
            if fourCC == "VP8 ", b.count >= 30 {
                return (Int(b[26]) | Int(b[27]) << 8) & 0x3FFF > 0
                    ? ((Int(b[26]) | Int(b[27]) << 8) & 0x3FFF, (Int(b[28]) | Int(b[29]) << 8) & 0x3FFF) : nil
            }
        }
        return nil
    }

    /// Estimated vision tokens for an encoded image (1,500 when the header
    /// can't be read).
    public static func tokens(for data: Data) -> Int {
        guard let (w, h) = dimensions(of: data) else { return 1_500 }
        let cost = ((w + patch - 1) / patch) * ((h + patch - 1) / patch)
        return min(8_192, max(64, cost))
    }
}
