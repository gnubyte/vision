import Foundation

// MARK: - Periscope capture
//
// With the setting on, every chat turn answered by an open model is recorded for Periscope
// (github.com/gnubyte/periscope): the conversation the model saw, its answer, and — once the person reacts — whether
// they accepted it or corrected it, and in what words. Periscope reads these files (`periscope.trace/1` JSONL, one
// turn per line), runs the moments of acceptance through the model with its hooks on, and learns a weight change
// ("strand") from them. The point at which the person accepted the answer is the training signal: an answer they
// said was right is a target, one they corrected followed by the one they then accepted is a preference pair.

/// How the person took an answer.
public enum PeriscopeVerdict: String, Codable, Sendable {
    case accepted, corrected, rejected, unrated
}

/// What the verdict rests on: the person said so (explicit), their next message read as one (followup), they went
/// on to something else without complaint (moved_on, a weak accept), or a `/goal` ended complete.
public enum PeriscopeSignal: String, Codable, Sendable {
    case explicit, followup
    case movedOn = "moved_on"
    case goalComplete = "goal_complete"
}

/// One message of the conversation the model saw.
public struct PeriscopeMessage: Codable, Equatable, Sendable {
    public struct Call: Codable, Equatable, Sendable {
        public var name: String
        public var arguments: String
    }
    public var role: String
    public var content: String
    public var name: String?
    public var toolCalls: [Call]?

    enum CodingKeys: String, CodingKey {
        case role, content, name
        case toolCalls = "tool_calls"
    }

    public init(role: String, content: String, name: String? = nil, toolCalls: [Call]? = nil) {
        self.role = role
        self.content = content
        self.name = name
        self.toolCalls = toolCalls
    }
}

/// One turn: what the model saw, what it answered, and how the person took it.
public struct PeriscopeEpisode: Codable, Equatable, Sendable {
    public var format = PeriscopeCapture.format
    public var chat: String
    public var title: String
    public var model: String
    public var route: String
    public var turn: Int
    public var time: Date
    /// The conversation up to and including this turn's user message.
    public var messages: [PeriscopeMessage]
    /// The tool calls and results this turn made on the way to its answer (kept for analysis; not a target).
    public var steps: [PeriscopeMessage]
    /// The answer the person judged.
    public var response: String
    public var verdict: PeriscopeVerdict
    public var signal: PeriscopeSignal?
    /// The person's words that accepted or corrected it.
    public var feedback: String?
    /// When the person accepted (or corrected) it.
    public var acceptedAt: Date?
    /// The earlier turn this one was asked to fix (that turn was corrected).
    public var correctionOf: Int?

    enum CodingKeys: String, CodingKey {
        case format, chat, title, model, route, turn, time, messages, steps, response, verdict, signal, feedback
        case acceptedAt = "accepted_at"
        case correctionOf = "correction_of"
    }
}

public enum PeriscopeCapture {
    public static let format = "periscope.trace/1"
    /// Where captures go unless the setting names another folder: inside Vision's data folder. Periscope looks here.
    public static var defaultFolder: URL { AppPaths.support.appendingPathComponent("periscope-captures", isDirectory: true) }
    /// The longest a message (a big tool result) is kept in a capture.
    public static let maxMessageLength = 6_000
    /// The most of the conversation one turn keeps as its context: the latest messages, up to this many characters
    /// (a long chat's every turn would otherwise carry the whole chat, and the file would grow with its square).
    public static let maxContextLength = 48_000
    public static let maxContextMessages = 40

    // MARK: Which models

    /// Families whose weights are published, so Periscope can open them and put a strand back into them.
    static let openFamilies = ["qwen", "qwq", "gemma", "llama", "mistral", "mixtral", "ministral", "codestral", "devstral",
                               "deepseek", "glm", "kimi", "minimax", "granite", "phi", "gpt-oss", "olmo", "nemotron",
                               "hermes", "yi-", "falcon", "smollm", "internlm", "baichuan", "ernie", "seed-oss", "magistral"]
    static let closedFamilies = ["claude", "gemini", "grok", "gpt-4", "gpt-5", "o1", "o3", "o4", "command-r"]

    /// Whether a chat on this model counts as an open model: a private server (the Spark, a local or LAN server),
    /// or a model whose family publishes its weights — never a closed hosted one.
    public static func isOpenModel(model: String, privateRoute: Bool) -> Bool {
        let id = model.lowercased()
        if closedFamilies.contains(where: { id.hasPrefix($0) || id.contains("/" + $0) }), !id.contains("gpt-oss") { return false }
        return privateRoute || openFamilies.contains(where: id.contains)
    }

    // MARK: Reading the person's reaction

    static let acceptWords = ["thanks", "thank you", "thx", "ty", "perfect", "great", "awesome", "nice", "excellent",
                              "brilliant", "beautiful", "exactly", "looks good", "look good", "lgtm", "that works", "it works",
                              "works now", "works great", "works!", "that's it", "thats it", "that's right", "that is right",
                              "correct", "yes", "yep", "yeah", "good job", "great job", "well done", "nailed it", "love it",
                              "ship it", "sweet", "cool", "ok great", "okay great", "much better", "this is great", "👍",
                              "✅", "🙏", "🔥", "💯"]
    static let correctWords = ["no", "nope", "wrong", "incorrect", "that's not", "that is not", "thats not", "not what i",
                               "not quite", "doesn't work", "does not work", "didn't work", "did not work", "still broken",
                               "still fails", "still failing", "still not", "still doesn't", "still wrong", "broke",
                               "broken", "you missed", "you forgot", "you didn't", "you did not", "why did you", "undo",
                               "revert", "roll back", "rollback", "try again", "fix it", "fix this", "that's wrong",
                               "thats wrong", "not right", "instead", "actually,", "hmm, no", "👎", "❌"]

    /// How a message the person sends after an answer reads: accepted (with its words), corrected, or neither
    /// (they moved on). Only the start of the message counts — "thanks, now add tests" accepts, "add tests instead
    /// of mocks" further on doesn't correct.
    public static func classify(_ text: String) -> (PeriscopeVerdict, PeriscopeSignal) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let head = String(t.prefix(60))
        func starts(with words: [String]) -> Bool {
            words.contains { w in
                guard head.hasPrefix(w) else { return false }
                // A whole word: "no" must not match "now", "yes" not "yesterday".
                let rest = head.dropFirst(w.count)
                guard let next = rest.first else { return true }
                return !(next.isLetter || next.isNumber) || w.unicodeScalars.contains { !CharacterSet.alphanumerics.contains($0) }
            }
        }
        if starts(with: correctWords) { return (.corrected, .followup) }
        if starts(with: acceptWords) { return (.accepted, .followup) }
        return (.accepted, .movedOn)
    }

    // MARK: From a transcript

    /// The conversation as Periscope messages: user and assistant text, tool calls written out, tool results cut to
    /// `maxMessageLength`. Automatic messages the harness adds (step-limit, empty-reply nudges) are left out.
    public static func messages(from transcript: [LLMMessage]) -> [PeriscopeMessage] {
        transcript.compactMap { m in
            if m.role == .user, m.imageSource != nil, m.imageSource != "user" { return nil }
            let text = clip(m.content ?? "")
            switch m.role {
            case .user: return PeriscopeMessage(role: "user", content: text)
            case .assistant:
                let calls = (m.toolCalls ?? []).map { PeriscopeMessage.Call(name: $0.name, arguments: clip($0.arguments.raw, 1_500)) }
                guard !text.isEmpty || !calls.isEmpty else { return nil }
                return PeriscopeMessage(role: "assistant", content: text, toolCalls: calls.isEmpty ? nil : calls)
            case .tool: return PeriscopeMessage(role: "tool", content: text, name: m.name)
            default: return nil
            }
        }
    }

    static func clip(_ s: String, _ limit: Int = maxMessageLength) -> String {
        guard s.count > limit else { return s }
        return String(s.prefix(limit / 2)) + "\n…[\((s.count - limit).formatted()) characters cut]…\n" + String(s.suffix(limit / 2))
    }

    /// Split a finished turn's transcript into what the model saw (up to the last user message) and the steps it
    /// took after it.
    public static func split(_ transcript: [LLMMessage]) -> (context: [PeriscopeMessage], steps: [PeriscopeMessage]) {
        let all = messages(from: transcript)
        guard let lastUser = all.lastIndex(where: { $0.role == "user" }) else { return (all, []) }
        let after = Array(all[(lastUser + 1)...])
        // The final answer itself is the response, not a step.
        let steps = after.last?.role == "assistant" && after.last?.toolCalls == nil ? Array(after.dropLast()) : after
        // The latest stretch of the conversation, within the budget (the turn's own question always kept).
        var context: [PeriscopeMessage] = []
        var size = 0
        for m in all[...lastUser].reversed() {
            let cost = m.content.count + (m.toolCalls ?? []).reduce(0) { $0 + $1.arguments.count }
            if !context.isEmpty, size + cost > maxContextLength || context.count >= maxContextMessages { break }
            context.insert(m, at: 0)
            size += cost
        }
        return (context, steps)
    }

    // MARK: Files

    public static func encode(_ episodes: [PeriscopeEpisode]) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return episodes.compactMap { try? encoder.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }
            .joined(separator: "\n") + (episodes.isEmpty ? "" : "\n")
    }

    public static func decode(_ text: String) -> [PeriscopeEpisode] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { try? decoder.decode(PeriscopeEpisode.self, from: Data($0.utf8)) }
    }
}

/// One chat's capture: its turns in order, judged as the person reacts, written to `<folder>/<chat id>.jsonl` after
/// every change (the whole file, so a verdict reached later lands on its line).
public final class PeriscopeChatCapture: @unchecked Sendable {
    public let chatID: String
    public let file: URL
    /// The app runs every change here, in order, off the main thread (each rewrites the file).
    public let queue: DispatchQueue
    private let lock = NSLock()
    public private(set) var episodes: [PeriscopeEpisode]

    public init(chatID: String, folder: URL) {
        self.chatID = chatID
        self.file = folder.appendingPathComponent("\(chatID).jsonl")
        self.queue = DispatchQueue(label: "periscope.capture.\(chatID)", qos: .utility)
        self.episodes = (try? String(contentsOf: file, encoding: .utf8)).map(PeriscopeCapture.decode) ?? []
    }

    /// A turn ended: record it, unjudged. A turn asked to fix the one before (the person corrected it) says so.
    @discardableResult
    public func record(title: String, model: String, route: String, transcript: [LLMMessage], response: String,
                       now: Date = Date()) -> PeriscopeEpisode? {
        let answer = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return nil }
        let (context, steps) = PeriscopeCapture.split(transcript)
        lock.lock(); defer { lock.unlock() }
        let previous = episodes.last
        let episode = PeriscopeEpisode(chat: chatID, title: title, model: model, route: route,
                                       turn: (previous?.turn ?? 0) + 1, time: now, messages: context, steps: steps,
                                       response: answer, verdict: .unrated, signal: nil, feedback: nil, acceptedAt: nil,
                                       correctionOf: previous?.verdict == .corrected ? previous?.turn : nil)
        episodes.append(episode)
        write()
        return episode
    }

    /// The person wrote again: their message judges the last unjudged turn.
    public func heard(_ text: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let i = episodes.indices.last, episodes[i].verdict == .unrated else { return }
        let (verdict, signal) = PeriscopeCapture.classify(text)
        episodes[i].verdict = verdict
        episodes[i].signal = signal
        episodes[i].feedback = String(text.prefix(1_000))
        episodes[i].acceptedAt = now
        write()
    }

    /// The person said so themselves (the reply's menu, `/periscope accept|reject`): judges the last turn, or the one
    /// whose answer is `response`, even one already judged.
    @discardableResult
    public func mark(_ verdict: PeriscopeVerdict, note: String? = nil, response: String? = nil, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let target = response.map { r in episodes.lastIndex { $0.response == r.trimmingCharacters(in: .whitespacesAndNewlines) } }
            ?? episodes.indices.last
        guard let i = target ?? nil else { return false }
        episodes[i].verdict = verdict
        episodes[i].signal = .explicit
        if let note, !note.isEmpty { episodes[i].feedback = note }
        episodes[i].acceptedAt = now
        write()
        return true
    }

    /// A `/goal` ended complete: its last turn is accepted, unless the person already said otherwise.
    public func goalCompleted(now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let i = episodes.indices.last, episodes[i].verdict == .unrated else { return }
        episodes[i].verdict = .accepted
        episodes[i].signal = .goalComplete
        episodes[i].acceptedAt = now
        write()
    }

    private func write() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? PeriscopeCapture.encode(episodes).write(to: file, atomically: true, encoding: .utf8)
    }
}
