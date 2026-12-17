import Foundation

// MARK: - Status replies: answering a message sent while the agent is busy

/// A message sent into a run that is busy — a long build, a test suite, a subagent — waits for the agent's next step
/// before the model reads it, and that can be minutes away. A status reply answers it now: a quick, tool-less call to
/// the chat's own model that sees what the run has done so far and answers the question ("how's it going?", "what
/// are you running?", "did the tests pass?").
///
/// The answer says what to do with the message too: a question about the work is answered and goes no further
/// (`relay == false`, so the agent isn't interrupted to answer it again); anything that asks the agent to change or
/// add something is acknowledged and still goes to the agent at its next step.
public enum StatusReply {
    /// What the run has done, as the status reply sees it.
    public struct Context: Sendable, Equatable {
        /// What the user asked for this turn (the prompt the run is working on).
        public var task: String
        /// How long the run has been going.
        public var elapsed: TimeInterval
        /// The agent's to-do list, if it keeps one: each item with its status mark.
        public var todos: [String]
        /// The run's recent steps, oldest first: "Ran `swift test` — 3 failures", "Said: …".
        public var steps: [String]
        /// The call running now, and for how long.
        public var running: (line: String, seconds: Int)?
        /// The user's message.
        public var message: String
        /// Whether the message can still reach the agent (false: a queue run, which takes no messages).
        public var canRelay: Bool

        public init(task: String, elapsed: TimeInterval, todos: [String] = [], steps: [String] = [],
                    running: (line: String, seconds: Int)? = nil, message: String, canRelay: Bool = true) {
            self.task = task
            self.elapsed = elapsed
            self.todos = todos
            self.steps = steps
            self.running = running
            self.message = message
            self.canRelay = canRelay
        }

        public static func == (a: Context, b: Context) -> Bool {
            a.task == b.task && a.elapsed == b.elapsed && a.todos == b.todos && a.steps == b.steps
                && a.running?.line == b.running?.line && a.running?.seconds == b.running?.seconds
                && a.message == b.message && a.canRelay == b.canRelay
        }
    }

    /// The answer, read.
    public struct Answer: Sendable, Equatable {
        /// The message still needs the agent (it asks for a change); false: answered here, done.
        public var relay: Bool
        /// What to show the user.
        public var text: String
    }

    /// The most recent steps the model sees.
    static let maxSteps = 24

    /// The request: the chat's own model, no tools, no thinking, a short answer.
    public static func request(_ context: Context, model: String) -> LLMRequest {
        let relayRule = context.canRelay
            ? """
              Then decide what happens to the message. If it only asks about the work (progress, what is running, \
              what was found, how long, whether something passed), your answer is enough: start your reply with \
              ANSWERED on a line of its own. If it asks the agent to change, add, stop or redo anything, it must \
              still go to the agent: start with RELAY on a line of its own, then say in one short sentence that the \
              agent will pick it up at its next step, answering any question in it first.
              """
            : """
              The agent can't take messages during this run. If the message only asks about the work, start your \
              reply with ANSWERED on a line of its own. If it asks for a change, start with RELAY on a line of its \
              own and say in one sentence that it will have to wait until this run finishes (their message goes \
              back in their box).
              """
        let system = """
            You give status updates on a coding agent that is busy working for the user. The user sent a message \
            while it works. Answer from the activity below only: be specific (files, commands, results, what is \
            running now and for how long), plain and brief — two or three sentences, no headings, no lists unless \
            asked. Speak of the agent in the first person ("I'm running the tests"). Never claim something passed \
            or finished unless the activity shows it. \(relayRule)
            """
        var parts: [String] = []
        parts.append("The task:\n\(clip(context.task, 1_200))")
        parts.append("Working for \(duration(context.elapsed)).")
        if !context.todos.isEmpty {
            parts.append("To-do list:\n" + context.todos.map { "- \(clip($0, 200))" }.joined(separator: "\n"))
        }
        let steps = context.steps.suffix(maxSteps)
        if !steps.isEmpty {
            let skipped = context.steps.count - steps.count
            parts.append("Recent activity (oldest first\(skipped > 0 ? ", \(skipped) earlier steps left out" : "")):\n"
                         + steps.map { "- \(clip($0, 300))" }.joined(separator: "\n"))
        }
        if let running = context.running {
            parts.append("Running now: \(clip(running.line, 300)) (for \(duration(TimeInterval(running.seconds)))).")
        }
        parts.append("The user's message:\n\(clip(context.message, 1_500))")
        return LLMRequest(systemPrompt: system, messages: [.user(parts.joined(separator: "\n\n"))],
                          tools: [], model: model, maxTokens: 320, thinking: .off)
    }

    /// Read the model's answer. A reply with no verdict line relays (the safe way: the agent still gets the message).
    /// Nil when there is nothing to show.
    public static func read(_ raw: String) -> Answer? {
        var text = stripThinking(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        var relay = true
        // The verdict: the first word, alone on its line or followed by the answer ("ANSWERED: I'm …").
        let head = text.prefix(16).uppercased()
        for (word, relays) in [("ANSWERED", false), ("RELAY", true)] where head.hasPrefix(word) {
            relay = relays
            text = String(text.dropFirst(word.count))
            text = String(text.drop { $0 == ":" || $0 == "-" || $0 == "—" || $0.isWhitespace })
            break
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return Answer(relay: relay, text: text)
    }

    /// A model that thinks out loud in `<think>` tags: only what follows them.
    static func stripThinking(_ text: String) -> String {
        guard let end = text.range(of: "</think>", options: .backwards) else { return text }
        return String(text[end.upperBound...])
    }

    /// "40s", "3 min", "1 h 05 min".
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        if s < 3_600 { return "\(s / 60) min" }
        return String(format: "%d h %02d min", s / 3_600, (s % 3_600) / 60)
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }

    /// The note the agent gets with a message the user already had an answer to, so it doesn't answer again.
    public static func relayNote(_ answer: String) -> String {
        "(While you were busy, the user was told: \"\(clip(answer, 400))\" — act on the message; don't repeat that.)"
    }
}

extension SteeringInbox {
    /// Whether this message is still waiting for the agent's next step.
    public func isWaiting(_ id: String) -> Bool {
        withLock { waitingMessages.contains { $0.id == id } }
    }

    /// Take a message back before the agent reads it (a status reply answered it). False when the agent already has.
    @discardableResult
    public func withdraw(_ id: String) -> Bool {
        withLock {
            guard let index = waitingMessages.firstIndex(where: { $0.id == id }) else { return false }
            waitingMessages.remove(at: index)
            return true
        }
    }

    /// Add a note to a waiting message (what the user was already told). False when the agent already has it.
    @discardableResult
    public func annotate(_ id: String, with note: String) -> Bool {
        withLock {
            guard let index = waitingMessages.firstIndex(where: { $0.id == id }) else { return false }
            let old = waitingMessages[index]
            waitingMessages[index] = SteerMessage(id: old.id, text: old.text + "\n\n" + note,
                                                  attachments: old.attachments, at: old.at)
            return true
        }
    }
}
