import Foundation
import VisionHarnessCore

// MARK: - Chat names that keep up with the chat
//
// A new chat gets a working title at once (its first line), then the model names it from its first reply. As the
// chat moves on, the model is asked now and then whether the name still fits — after a few turns and a while, or
// straight after a turn that changed files, finished a goal or finished its plan — and answers KEEP or a new name.
// Only a title the harness gave is ever changed: one the user typed, and the ones a queue task, an automation or a
// person's thread set for themselves, are left alone. Where the title came from is kept with the chat, so a relaunch
// doesn't forget that the user named it.

/// Where a chat's title came from.
public enum TitleSource: String, Codable, Sendable {
    /// Typed by the user (Rename…, a worktree chat's name). The harness never changes it.
    case user
    /// The harness's own: "New chat", the first-line working title, or a name the model gave. The model may rename it.
    case auto
    /// Set by what made the chat: a queue task's "🚀 …", an automation's "⏰ …", a person's thread. Left alone.
    case fixed
}

/// Settings ▸ General ▸ Name chats.
public enum ChatNamingMode: String, CaseIterable, Sendable {
    /// The first line of the first message stays the title.
    case off
    /// The model names the chat once, from its first reply.
    case firstReply
    /// The model names the chat from its first reply, then renames it when the work has clearly moved on.
    case keepUp

    public var label: String {
        switch self {
        case .off: "Off"
        case .firstReply: "From the first reply"
        case .keepUp: "Keep up with the chat"
        }
    }

    public var detail: String {
        switch self {
        case .off: "A new chat keeps the first line of its first message as its title."
        case .firstReply: "The chat's own model names it once, from its first reply."
        case .keepUp: "The chat's own model names it from its first reply and renames it when the work moves on. Titles you type are never changed."
        }
    }
}

enum ChatNaming {
    /// What a chat has done since the model last named it or looked at its name.
    struct Activity: Equatable, Sendable {
        /// Turns that finished.
        var turns = 0
        /// Names of the files those turns changed (newest last, a dozen at most).
        var files: [String] = []
        /// A `/goal` finished complete.
        var goalCompleted = false
        /// The turn's step list went from unfinished to all done.
        var planCompleted = false
        /// The goal the chat worked on, if any.
        var goal: String?

        mutating func add(files names: [String]) {
            for name in names where !name.isEmpty {
                files.removeAll { $0 == name }
                files.append(name)
            }
            if files.count > 12 { files = Array(files.suffix(12)) }
        }
    }

    /// How often a title that only drifts is looked at again.
    struct Rule: Equatable, Sendable {
        /// Turns between looks.
        var turnsBetween = 3
        /// And at least this long since the last look.
        var minimumInterval: TimeInterval = 10 * 60

        static let standard = Rule()
    }

    enum Decision: Equatable, Sendable {
        /// Leave the title alone.
        case none
        /// Name the chat for the first time (the working title is still up).
        case name
        /// Ask whether the name still fits.
        case rename
    }

    /// Whether to ask the model about a chat's title after a turn: only a harness-made title, never with the setting
    /// off; the first name once there is a reply; after that (keeping up only) once the chat has done something that
    /// changes what it is about, or every few turns and no more often than the rule's interval.
    static func decide(mode: ChatNamingMode, source: TitleSource, lastChecked: Date?, activity: Activity,
                       now: Date = .now, rule: Rule = .standard) -> Decision {
        guard mode != .off, source == .auto else { return .none }
        guard let lastChecked else { return activity.turns > 0 ? .name : .none }
        guard mode == .keepUp, activity.turns > 0 else { return .none }
        if !activity.files.isEmpty || activity.goalCompleted || activity.planCompleted { return .rename }
        if activity.turns >= rule.turnsBetween, now.timeIntervalSince(lastChecked) >= rule.minimumInterval { return .rename }
        return .none
    }

    /// Where the title of a chat stored before titles' sources were kept came from, guessed in the safe direction:
    /// the harness's placeholders and a title that is the start of the first message are the harness's; a queue
    /// task's, an automation's and a person's thread are theirs; anything else may have been typed, so it is the
    /// user's.
    static func inferredSource(title: String, firstPrompt: String?, isAgent: Bool, hasPerson: Bool) -> TitleSource {
        if hasPerson || title.hasPrefix("🚀") || title.hasPrefix("⏰") { return .fixed }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "New chat" || (isAgent && trimmed == "Agent") { return .auto }
        if let firstPrompt {
            let firstLine = firstPrompt.split(separator: "\n").first.map(String.init) ?? firstPrompt
            if firstLine.hasPrefix(trimmed) || String(firstLine.prefix(48)) == title { return .auto }
        }
        return .user
    }

    /// What the model answered.
    enum Answer: Equatable, Sendable {
        /// The current title still fits.
        case keep
        case title(String)
        /// Nothing usable: several lines, too long, too short, an apology.
        case unusable
    }

    /// Read the model's answer: quotes, a "Title:" lead-in and end punctuation go; KEEP (or the current title again)
    /// keeps it; several lines, too few or too many letters or words are ignored rather than cut into nonsense.
    static func read(_ raw: String, current: String) -> Answer {
        var text = raw
        // A model that thinks out loud anyway: its closed reasoning goes.
        while let open = text.range(of: "<think>"), let close = text.range(of: "</think>", range: open.upperBound..<text.endIndex) {
            text.removeSubrange(open.lowerBound..<close.upperBound)
        }
        for quote in ["\"", "“", "”", "`", "**"] { text = text.replacingOccurrences(of: quote, with: "") }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for lead in ["New title:", "Title:"] where text.lowercased().hasPrefix(lead.lowercased()) {
            text = String(text.dropFirst(lead.count))
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".…-—*#:'‘’"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.caseInsensitiveCompare("KEEP") == .orderedSame { return .keep }
        guard !text.contains("\n"), text.count >= 3, text.count <= 60 else { return .unusable }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count <= 8 else { return .unusable }
        let lower = text.lowercased()
        let refusals = ["sorry", "i can't", "i cannot", "as an ai", "here is", "here's"]
        if lower == "new chat" || refusals.contains(where: { lower.hasPrefix($0) }) { return .unusable }
        if text.caseInsensitiveCompare(current.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame { return .keep }
        return .title(text)
    }

    /// What the model is told about the chat.
    struct Context: Equatable, Sendable {
        var currentTitle: String
        /// The last few things the user asked, oldest first.
        var prompts: [String]
        /// The latest reply.
        var reply: String
        /// Names of files the recent work changed.
        var files: [String]
        var goal: String?
    }

    /// The naming request: the chat's own model, no tools, no thinking, a couple of dozen tokens. `canKeep` is false
    /// for a first name and for Rename with AI, which always want a title back.
    static func request(_ context: Context, canKeep: Bool, model: String) -> LLMRequest {
        let rules = "Plain words, no quotes, no punctuation at the end, no \"Chat about\". Name the work, not the greeting."
        let system = canKeep
            ? """
              You keep chat session titles up to date. Given a chat's current title and what has happened in it \
              recently, answer KEEP if the title still describes the work, or a new 3-6 word title if the focus of \
              the work has clearly changed. Prefer KEEP unless the focus has clearly changed. \(rules) \
              Answer with KEEP or the new title alone.
              """
            : "You name chat sessions. Reply with a 3-6 word title for the conversation: \(rules)"
        var parts: [String] = []
        if canKeep { parts.append("Current title: \(clip(context.currentTitle, 80))") }
        let prompts = context.prompts.suffix(3).map { clip($0, 400) }.filter { !$0.isEmpty }
        if !prompts.isEmpty {
            parts.append((prompts.count == 1 ? "User's message:\n" : "User's recent messages:\n")
                         + prompts.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !context.reply.isEmpty { parts.append("Assistant's latest reply:\n\(clip(context.reply, 1_000))") }
        if !context.files.isEmpty { parts.append("Files changed: \(context.files.suffix(12).joined(separator: ", "))") }
        if let goal = context.goal, !goal.isEmpty { parts.append("Goal: \(clip(goal, 300))") }
        parts.append(canKeep ? "Answer:" : "Title:")
        return LLMRequest(systemPrompt: system, messages: [.user(parts.joined(separator: "\n\n"))],
                          tools: [], model: model, maxTokens: 24, thinking: .off)
    }

    /// The start of `text`, on one trimmed run, marked when cut.
    static func clip(_ text: String, _ limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= limit ? trimmed : String(trimmed.prefix(limit)) + "…"
    }
}
