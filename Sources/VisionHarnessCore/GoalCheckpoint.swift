import Foundation

// MARK: - Picking a goal back up where it stopped
//
// A `/goal` can run for hours. Stopping it by accident (⌘. in the wrong
// window), a crash, or quitting the app shouldn't throw that progress away.
// While a goal runs, the host writes a checkpoint after every round: the goal's
// text, how many rounds it has done, the steps of its plan and which are done,
// and the closing words of its last reply. The checkpoint stays on disk until
// the goal completes, so whatever ended the run — a Stop, a block, an error, a
// quit, a crash — `/goal-resume` finds it and restarts the goal with a prompt
// that tells the model what was already done.
//
// One small JSON file per chat, written in order off the calling thread. A
// checkpoint still marked `running` when it is read back means the app went
// away mid-round (quit or crash): it reads as interrupted.

/// What a goal had done when it last saved its progress.
public struct GoalCheckpoint: Codable, Hashable, Sendable {
    /// How the run that wrote it ended. `running` is what a live goal writes;
    /// read back after a relaunch it means the app quit or crashed mid-goal.
    public enum Status: String, Codable, Sendable {
        case running, stopped, blocked, failed
    }

    /// One step of the goal's plan (the agent's `todo_write` list).
    public struct Step: Codable, Hashable, Sendable {
        public var content: String
        public var done: Bool
        public var inProgress: Bool

        public init(content: String, done: Bool, inProgress: Bool = false) {
            self.content = content
            self.done = done
            self.inProgress = inProgress
        }
    }

    public var chatID: String
    public var goal: String
    /// Rounds the goal finished before it stopped (the next run starts after them).
    public var roundsDone: Int
    public var steps: [Step]
    /// The closing part of the agent's last reply: where it said it was.
    public var lastSummary: String?
    public var status: Status
    /// Why it stopped, when that is known (the block's question, the error).
    public var reason: String?
    public var startedAt: Date
    public var updatedAt: Date

    public init(chatID: String, goal: String, roundsDone: Int = 0, steps: [Step] = [],
                lastSummary: String? = nil, status: Status = .running, reason: String? = nil,
                startedAt: Date = .now, updatedAt: Date = .now) {
        self.chatID = chatID
        self.goal = goal
        self.roundsDone = roundsDone
        self.steps = steps
        self.lastSummary = lastSummary
        self.status = status
        self.reason = reason
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    /// The plan's steps from a todo list.
    public static func steps(from todos: [TodoItem]) -> [Step] {
        todos.map { Step(content: $0.content, done: $0.status == .completed, inProgress: $0.status == .inProgress) }
    }

    /// The steps back as a todo list, for the plan panel of a resumed chat.
    public var todos: [TodoItem] {
        steps.enumerated().map { index, step in
            TodoItem(id: "\(index + 1)", content: step.content,
                     status: step.done ? .completed : step.inProgress ? .inProgress : .pending)
        }
    }

    /// How many plan steps are done.
    public var stepsDone: Int { steps.filter(\.done).count }

    /// The last reply kept short: its closing lines carry the summary, and a
    /// checkpoint shouldn't grow with a long answer.
    public static func summary(of reply: String, limit: Int = 1_200) -> String? {
        let clean = GoalProtocol.stripThinking(reply).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return clean.count > limit ? "…" + String(clean.suffix(limit)) : clean
    }

    /// One line for the banner and the plan panel: "stopped after 4 rounds · 3 of 5 steps done".
    public var progressLine: String {
        let how: String
        switch status {
        case .running: how = "Interrupted"
        case .stopped: how = "Stopped"
        case .blocked: how = "Paused"
        case .failed: how = "Failed"
        }
        var parts = ["\(how) after \(roundsDone) round\(roundsDone == 1 ? "" : "s")"]
        if !steps.isEmpty { parts.append("\(stepsDone) of \(steps.count) steps done") }
        return parts.joined(separator: " · ")
    }
}

extension GoalProtocol {
    /// The kickoff for a goal picked back up from its checkpoint: the usual
    /// resume preface and kickoff, then what the earlier run had done, so the
    /// model continues from there instead of starting over.
    public static func resume(from checkpoint: GoalCheckpoint) -> String {
        resume(checkpoint.goal) + "\n\n" + progressNote(checkpoint)
    }

    /// What the earlier run of a goal had done, in the model's terms.
    public static func progressNote(_ checkpoint: GoalCheckpoint) -> String {
        var lines = ["WHERE YOU LEFT OFF (saved when the earlier run ended):"]
        let ended: String
        switch checkpoint.status {
        case .running: ended = "the app quit or crashed mid-round"
        case .stopped: ended = "the user stopped it"
        case .blocked: ended = "you said you were blocked" + (checkpoint.reason.map { ": \($0)" } ?? "")
        case .failed: ended = "it failed on an error" + (checkpoint.reason.map { ": \($0.prefix(300))" } ?? "")
        }
        lines.append("- \(checkpoint.roundsDone) round\(checkpoint.roundsDone == 1 ? "" : "s") done; it ended because \(ended).")
        if !checkpoint.steps.isEmpty {
            lines.append("- Your plan:")
            for step in checkpoint.steps {
                let mark = step.done ? "[x]" : step.inProgress ? "[~]" : "[ ]"
                lines.append("  \(mark) \(step.content)")
            }
            lines.append("  Steps marked [x] are done — don't redo them; verify them only if something looks off. "
                         + "Put the plan back with `todo_write` if it isn't there, and carry on with the first step not done.")
        }
        if let summary = checkpoint.lastSummary, !summary.isEmpty {
            lines.append("- The end of your last reply:\n" + summary.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "  > " + $0 }.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }
}

/// Goal checkpoints on disk: `<directory>/<chat id>.json`.
public final class GoalCheckpointStore: @unchecked Sendable {
    public let directory: URL
    /// Writes and removals happen here, in the order they were asked for. Shared by every store, so quitting can
    /// wait for all of them (`waitForWrites`).
    private static let io = DispatchQueue(label: "vision.GoalCheckpointStore.io", qos: .utility)
    private var io: DispatchQueue { Self.io }

    public init(directory: URL) {
        self.directory = directory
    }

    /// Told (on the store's queue) when a checkpoint couldn't be written, with the reason. The app puts it in its
    /// banner: a full disk otherwise stopped saving the Resume Goal checkpoint without a word, and that only showed
    /// after the next crash.
    public var onWriteError: (@Sendable (String) -> Void)? {
        get { handlerLock.withLock { _onWriteError } }
        set { handlerLock.withLock { _onWriteError = newValue } }
    }
    private let handlerLock = NSLock()
    private var _onWriteError: (@Sendable (String) -> Void)?

    private func url(_ chatID: String) -> URL {
        let safe = chatID.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("\(safe).json")
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()

    /// Save a checkpoint (replacing the chat's earlier one). Returns at once;
    /// the file is written in order on the store's own queue.
    public func save(_ checkpoint: GoalCheckpoint) {
        let target = url(checkpoint.chatID)
        let directory = self.directory
        io.async { [weak self] in
            do {
                let data = try Self.encoder.encode(checkpoint)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
            } catch {
                // The earlier checkpoint stays as it was (the write is atomic); what's lost is this round's progress.
                Log.persistence.error("goal checkpoint not saved for \(checkpoint.chatID, privacy: .public): \(error.localizedDescription, privacy: .private)")
                self?.onWriteError?(error.localizedDescription)
            }
        }
    }

    /// Forget a chat's checkpoint (its goal completed, or the chat is gone).
    public func remove(_ chatID: String) {
        let target = url(chatID)
        io.async { try? FileManager.default.removeItem(at: target) }
    }

    /// The chat's checkpoint, if it has one. Waits for pending writes.
    public func load(_ chatID: String) -> GoalCheckpoint? {
        let target = url(chatID)
        return io.sync {
            guard let data = try? Data(contentsOf: target) else { return nil }
            return try? Self.decoder.decode(GoalCheckpoint.self, from: data)
        }
    }

    /// Every checkpoint on disk, by chat id. Waits for pending writes.
    public func loadAll() -> [String: GoalCheckpoint] {
        io.sync {
            var out: [String: GoalCheckpoint] = [:]
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let checkpoint = try? Self.decoder.decode(GoalCheckpoint.self, from: data) else { continue }
                out[checkpoint.chatID] = checkpoint
            }
            return out
        }
    }

    /// Block until every write asked for so far is on disk (tests, quitting).
    public func flush() { io.sync {} }

    /// Block until every store's writes asked for so far are on disk (quitting).
    public static func waitForWrites() { io.sync {} }
}
