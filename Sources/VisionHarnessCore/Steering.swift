import Foundation

// MARK: - Steering: messages sent to a run that is already working

/// A message the user sent to a run that was already working ("steering"): it goes to the model at the run's next
/// step instead of waiting for the run to finish.
public struct SteerMessage: Identifiable, Hashable, Sendable {
    /// Lets the UI match the delivery to the bubble it showed when the message was sent.
    public let id: String
    public let text: String
    public let attachments: [MessageAttachment]
    public let at: Date

    public init(id: String = SteerMessage.newID(), text: String, attachments: [MessageAttachment] = [],
                at: Date = Date()) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.at = at
    }

    /// A short random id (twelve hex digits).
    public static func newID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
    }
}

/// Messages sent mid-run. The person types while the agent works; the engine takes what is waiting before each model
/// call (and before it would end the run), so the model reads it at once and adjusts — like a colleague you can
/// interrupt with "actually, use the other table" without stopping them.
///
/// Thread-safe: the UI posts from the main actor, the engine drains from the run's task. A message is delivered once.
/// What is still waiting when a run ends (it arrived after the last check) is the caller's to send as the next turn —
/// `takeRemaining()`.
public final class SteeringInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [SteerMessage] = []
    private var delivered: (@Sendable (SteerMessage) -> Void)?

    public init() {}

    /// For the extensions in other files (`StatusReply`): the lock, and the list it guards, which is read and
    /// written only inside `withLock` (`waitingMessages` takes the lock itself, so it can't be used in there).
    func withLock<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var unlockedWaiting: [SteerMessage] {
        get { waiting }
        set { waiting = newValue }
    }

    /// Called (on the engine's task) for each message the model is about to read.
    public func onDelivered(_ handler: (@Sendable (SteerMessage) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        delivered = handler
    }

    public var hasWaiting: Bool {
        lock.lock(); defer { lock.unlock() }
        return !waiting.isEmpty
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return waiting.count
    }

    /// What is waiting now, oldest first, left in place (the app keeps a copy on disk until the model reads it).
    public var waitingMessages: [SteerMessage] {
        lock.lock(); defer { lock.unlock() }
        return waiting
    }

    /// Queue a message for the run's next step; the returned message's id lets the UI match the delivery to its bubble.
    @discardableResult
    public func post(_ text: String, attachments: [MessageAttachment] = []) -> SteerMessage {
        let message = SteerMessage(text: text.trimmingCharacters(in: .whitespacesAndNewlines), attachments: attachments)
        lock.lock()
        waiting.append(message)
        lock.unlock()
        return message
    }

    /// Everything waiting, oldest first, each reported as delivered. The engine calls this.
    func deliver() -> [SteerMessage] {
        lock.lock()
        let taken = waiting
        waiting.removeAll()
        let handler = delivered
        lock.unlock()
        if let handler { taken.forEach(handler) }
        return taken
    }

    /// What never reached the model (the run ended first): the caller sends it as the next turn.
    public func takeRemaining() -> [SteerMessage] {
        lock.lock(); defer { lock.unlock() }
        let taken = waiting
        waiting.removeAll()
        return taken
    }

    // MARK: How it reads to the model

    /// The first line of a steering message as the model reads it; `unwrap` takes it off for display.
    public static let header = "[The user sent this while you were working. It arrived after your last step.]"

    /// What follows the user's words: how to take a message that lands mid-task. Short, so a small model keeps it.
    public static let guidance =
        "[Read it now and adjust before your next action. If it changes what they want, change course and say so in one sentence. "
        + "If it adds something, fold it into your plan (update the todo list if you keep one). If it is a question, answer it briefly "
        + "and carry on. Do not start over or redo finished work unless it asks you to.]"

    /// The user message the model gets for one or more steering messages sent together.
    public static func wrap(_ texts: [String]) -> String {
        header + "\n\n" + texts.filter { !$0.isEmpty }.joined(separator: "\n\n") + "\n\n" + guidance
    }

    /// The user's own words from a message `wrap` made, or nil for any other message.
    public static func unwrap(_ content: String?) -> String? {
        guard let content, content.hasPrefix(header) else { return nil }
        var body = String(content.dropFirst(header.count))
        if let end = body.range(of: guidance, options: .backwards) {
            body = String(body[..<end.lowerBound])
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
