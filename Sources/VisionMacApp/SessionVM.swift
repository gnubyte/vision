import Foundation
import Observation
import VisionHarnessCore

/// A chat message in the transcript.
public struct MessageBody: Hashable, Sendable {
    public enum Role: String, Hashable, Sendable { case user, assistant, notice, error }
    /// A message sent into a turn that was already running (see `SteeringInbox`): waiting for the agent's next
    /// step, then read — or answered on the spot by a status reply (`StatusReply`) and never sent to the agent.
    public enum Steer: String, Hashable, Sendable { case waiting, read, answered }
    public var role: Role
    public var text: String
    /// Set on a user message sent while the agent worked; nil on every other message.
    public var steer: Steer?
    /// On a turn's last answer: its tokens, decode speed and timing (the footer under the reply).
    public var stats: GenerationStats?
    /// What a user message carried — pictures and files, kept on disk (`AttachmentStore`) — for the thumbnails under
    /// its bubble. Empty on every other message.
    public var attachments: [AttachmentReference]

    public init(role: Role, text: String, steer: Steer? = nil, stats: GenerationStats? = nil,
                attachments: [AttachmentReference] = []) {
        self.role = role
        self.text = text
        self.steer = steer
        self.stats = stats
        self.attachments = attachments
    }
}

/// One tool call, from "started" through to its result.
public struct ToolActivity: Hashable, Sendable {
    public var name: String
    /// The interesting argument — a path, a command, a pattern.
    public var preview: String
    /// One-line headline of the result.
    public var summary: String?
    /// The full result, revealed on demand.
    public var output: String?
    /// nil while the call is still running.
    public var isOk: Bool?
    /// What the tool captured (screenshots, frames), as encoded images. Kept
    /// in memory for the live session only — logs store just the text.
    public var images: [Data]
    /// The clips it made, kept on disk: the card plays them.
    public var clips: [AttachmentReference] = []
    /// The files the call created, changed or deleted (set when it finishes).
    public var edits: [FileEdit]

    public var isFinished: Bool { isOk != nil }

    public init(name: String, preview: String, summary: String? = nil,
                output: String? = nil, isOk: Bool? = nil, images: [Data] = [], edits: [FileEdit] = []) {
        self.name = name
        self.preview = preview
        self.summary = summary
        self.output = output
        self.isOk = isOk
        self.images = images
        self.edits = edits
    }

    /// A finished call as the log has it. Its pictures weren't kept; a clip it made was, and still plays.
    static func logged(name: String?, preview: String?, summary: String?, output: String?, isOk: Bool,
                       edits: [FileEdit]) -> ToolActivity {
        var activity = ToolActivity(name: name ?? "tool", preview: preview ?? "", summary: summary, output: output,
                                    isOk: isOk, edits: edits)
        if name == RecordVideoTool.name, let clip = RecordVideoTool.keptClip(in: output) { activity.clips = [clip] }
        return activity
    }
}

/// A record that the older part of a conversation was summarized to fit the
/// model's context window. Rendered as a divider in the transcript.
public struct CompactionNote: Hashable, Sendable {
    /// How many earlier messages were folded into this summary.
    public var removed: Int
    /// The summary the model now carries in place of those messages.
    public var summary: String
    public var at: Date

    public init(removed: Int, summary: String, at: Date = .now) {
        self.removed = removed
        self.summary = summary
        self.at = at
    }
}

/// Pictures of the work: how it looked after a turn or a round of a goal, or when the user asked to see it (see
/// `GoalScreenshot`). They are kept on disk (`WorkFiles`), large enough for the popup, so the chat still has them after a
/// relaunch. A clip is one of them: a reference to a video file (`AttachmentReference.isClip`).
public struct WorkShots: Codable, Hashable, Sendable {
    /// What was asked for: the goal, or the message.
    public var goal: String
    /// What they are of: a page's address, a window, a file. (Nil on cards from before 0.26.)
    public var subject: String?
    public var pictures: [AttachmentReference]

    public init(goal: String, subject: String? = nil, pictures: [AttachmentReference]) {
        self.goal = goal
        self.subject = subject
        self.pictures = pictures
    }

    /// What they are of, for the end of "Screenshot of …".
    public var what: String { subject ?? "the finished work" }

    /// The pictures as they are kept in the chat's log (the goal is the row's text, the subject its summary).
    public var stored: String? {
        (try? JSONEncoder().encode(pictures)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Read back from a log row; nil when it holds no pictures.
    public init?(goal: String?, subject: String? = nil, stored: String?) {
        guard let stored, let pictures = try? JSONDecoder().decode([AttachmentReference].self, from: Data(stored.utf8)),
              !pictures.isEmpty else { return nil }
        self.init(goal: goal ?? "", subject: subject, pictures: pictures)
    }
}

/// One row of the transcript.
///
/// Messages, tool calls, todo snapshots, pictures of the work and compaction markers share one
/// ordered list so a tool call renders exactly where it happened — between the
/// assistant text that preceded it and the text that followed.
public struct ChatEntry: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case message(MessageBody)
        case tool(ToolActivity)
        case todos([TodoItem])
        /// Steps of the to-do list ticked off, at the point where they were.
        case ticks(PlanTicks)
        case compaction(CompactionNote)
        case shots(WorkShots)
    }

    public let id: String
    public var at: Date
    public var kind: Kind

    public init(id: String = UUID().uuidString, at: Date = .now, kind: Kind) {
        self.id = id
        self.at = at
        self.kind = kind
    }

    public var message: MessageBody? {
        if case .message(let body) = kind { return body }
        return nil
    }

    public var tool: ToolActivity? {
        if case .tool(let activity) = kind { return activity }
        return nil
    }

    public var todos: [TodoItem]? {
        if case .todos(let items) = kind { return items }
        return nil
    }

    public var ticks: PlanTicks? {
        if case .ticks(let ticks) = kind { return ticks }
        return nil
    }

    public var compaction: CompactionNote? {
        if case .compaction(let note) = kind { return note }
        return nil
    }

    public var shots: WorkShots? {
        if case .shots(let shots) = kind { return shots }
        return nil
    }
}

/// A pending permission question surfaced by the engine.
public struct GateVM: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let detail: String
    public init(id: String, name: String, detail: String) {
        self.id = id
        self.name = name
        self.detail = detail
    }
}

/// Observable state for one agent session, driven by `AppTransport`.
@MainActor
@Observable
public final class SessionVM: Identifiable {
    public let id: String
    public var title: String
    public var cwd: String?
    public var updatedAt: Date
    /// When the chat began; nil for a chat from an older file whose rows carry no time.
    public var startedAt: Date?
    /// Pinned when the session is created, like the preset a chat runs under.
    public var preset: PermissionPreset

    /// Folders added to just this chat. The agent works across them alongside
    /// `cwd`: their instruction files load and they're inside the permission
    /// boundary, in this chat only.
    public var additionalFolders: [String] = []
    /// Set when this chat works in its own git worktree (`cwd` is its folder).
    public var worktree: WorktreeRef?
    /// What the worktree holds, refreshed after each turn.
    public var worktreeStatus: WorktreeStatus?
    /// The worktree being made for this chat's first message, or why it couldn't be (see
    /// `AppTransport.sendInNewWorktree`). Not persisted.
    var worktreeSetup: WorktreeSetup?
    /// The user chose to run this chat in the main checkout although its project uses worktrees.
    public var worktreeOptOut = false
    /// An Agent mode thread rather than an ordinary chat.
    public var isAgent = false
    /// Which history this chat belongs to. Chat mode and code mode keep
    /// separate histories in the sidebar (chat is the ChatGPT-like
    /// conversation list; code is project work). Agent threads are their own.
    public enum HistoryBucket: String, Sendable { case chat, code }
    public var historyBucket: HistoryBucket = .chat
    /// Where the title came from; nil for a chat stored before that was kept, worked out when it first matters
    /// (`AppTransport.titleSource(of:)`).
    @ObservationIgnored public var titleSource: TitleSource?
    /// When the model last named the chat, or looked at its name and kept it. Nil: never.
    @ObservationIgnored public var titleCheckedAt: Date?
    /// What the chat has done since then, for deciding when to look at its name again. Not kept across launches.
    @ObservationIgnored var namingActivity = ChatNaming.Activity()
    /// The Guardian person this thread talks to (Agent mode).
    public var person: GuardianPerson?
    /// The conversation on Guardian's side, for routes that keep it there.
    public var guardianChatID: String?

    public var entries: [ChatEntry] = []
    /// Tool calls whose card the user opened in the transcript: they stay out of the runs that fold into one line
    /// (`TranscriptLayout.items`). Not observed: the next fold comes with a change to `entries` anyway.
    @ObservationIgnored public var openToolCards: Set<String> = []
    /// Which of `entries` the transcript shows (`TranscriptWindow`): the newest page, and any earlier pages the person
    /// scrolled up into. Kept here so it lasts through the transcript's redraws; only the transcript reads it.
    var transcriptWindow = TranscriptWindow()
    /// False while the stored timeline hasn't been read into `entries` (a chat
    /// from a previous launch, or an archived queue chat whose timeline was
    /// released). `AppTransport.hydrate` loads it; nothing may resync a chat
    /// to disk until it is loaded.
    public var loaded = true
    public var pendingGates: [GateVM] = []
    public var todos: [TodoItem] = []
    /// The latest turn worked on `todos`: it wrote or changed the list, or carried on with what the list was made for.
    /// False for a list left over from an earlier request.
    public var planIsCurrent = false {
        didSet { if planIsCurrent { planAside = nil } }
    }
    /// The work `todos` is for is still going on: its turn runs, or background agents it started do.
    public var planIsLive: Bool { planIsCurrent && !todos.isEmpty && (running || !runningBackgroundJobs.isEmpty) }
    /// An unfinished plan the user has written something else after (`AppTransport.planPart`).
    enum PlanAside {
        /// Nothing came of that but words: "continue" takes the plan up again.
        case waiting
        /// Files were changed since, and not a word was said about the plan: "continue" may be about it, or about that.
        case passedOver
    }
    @ObservationIgnored private(set) var planAside: PlanAside?
    /// Nothing of the plan was begun when the user wrote something else than "go on". That may well have been their yes to
    /// it ("looks good, build it"), so the run is told of the plan as one that may be its own (`PlanKeeper.isAGuess`).
    var planMayBeMeant: Bool { planAside != nil && Self.isUntouched(todos) }

    private static func isUntouched(_ plan: [TodoItem]) -> Bool { plan.allSatisfy { $0.status == .pending } }

    /// What a turn has to do with the plan the chat has.
    enum PlanPart {
        /// The user said to go on: with the plan too, also when it was set aside.
        case takesUp
        /// It goes on with what the last turn did.
        case carriesOn
        /// The user asked for something, or for a picture of the work.
        case setsAside
    }

    /// A turn begins (or, once more, its timeline was just read).
    func beginPlan(_ part: PlanPart) {
        switch part {
        case .takesUp:
            if planAside == .waiting { planIsCurrent = true }
        case .carriesOn:
            break
        case .setsAside:
            if planIsCurrent {
                planAside = WorkPlan.open(todos).isEmpty ? nil : .waiting
                planIsCurrent = false
            } else if planAside == .passedOver {
                planAside = nil
            }
        }
    }

    /// A turn that left the plan aside has changed files; `finished`: and ended by itself. From here on "continue" is about
    /// that work. Only a plan nothing was begun of may still be meant, and is when the turn was cut short: the agent
    /// had no time to say so.
    func workedBesidePlan(finished: Bool) {
        guard planAside != nil else { return }
        if !planMayBeMeant {
            planAside = nil
        } else if finished {
            planAside = .passedOver
        }
    }

    /// The list as it was left when the chat was last open; `askedSince`: the user has written something else since then,
    /// `workedSince`: and files were changed after that.
    func restorePlan(_ items: [TodoItem], askedSince: Bool, workedSince: Bool) {
        todos = items
        if !askedSince {
            planIsCurrent = true
        } else if !planIsCurrent {
            // (A resumed goal has said already that this is its plan: what was asked in between doesn't change that.)
            planAside = WorkPlan.open(items).isEmpty ? nil : .waiting
            if workedSince { workedBesidePlan(finished: true) }
        }
    }
    public var lastUsage: LLMUsage?
    /// Best-known size of the current context, in tokens. Server-reported when
    /// the model gives prompt tokens, otherwise a character-based estimate.
    public var contextUsed: Int?
    /// Files this session's tools touched, newest first — shown as chips.
    public var changedFiles: [FileChange] = []
    /// Every file edit in this chat, oldest first, with the prompt whose turn made it: the changed-files panel.
    /// Grows when a tool call finishes (never per streamed token) and is rebuilt when the timeline loads.
    public var fileEdits: [FileEditRecord] = []
    /// The newest user prompt's entry (a message sent into a running turn belongs to that turn, not a new one).
    public var latestPromptID: String?
    /// File-tool calls announced by the model and not finished yet, by call id (their arguments carry the line
    /// counts).
    @ObservationIgnored private var pendingEditCalls: [String: ToolCall] = [:]
    /// What the tool that is finishing reported changing (the engine sends it just before the tool's result).
    @ObservationIgnored private var pendingFileChanges: [FileChange] = []

    public var running: Bool = false {
        didSet {
            // A turn that ended (or was stopped mid-tool) leaves nothing in flight for the next one to report.
            if !running, oldValue { clearToolsInFlight() }
            // A run that starts is its own first sign of life; one that ended has nothing to be quiet about.
            if running, !oldValue { lastProgressAt = .now } else if !running { lastProgressAt = nil }
        }
    }

    // MARK: Signs of life

    /// When the running turn last showed a sign of life: a streamed delta, a tool starting or finishing, a retry
    /// (`AppTransport.apply` stamps it for every event the run sends). Nil while nothing runs. Not observed: it
    /// changes many times a second while a reply streams, and what shows it ("model quiet for 40s") redraws from the
    /// app's one progress clock instead (`ProgressClock`).
    @ObservationIgnored public private(set) var lastProgressAt: Date?

    public func noteProgress(at now: Date = .now) {
        if running { lastProgressAt = now }
    }

    /// How long the chat's model has been quiet, when that's worth saying: a turn is running, nothing has arrived
    /// for at least `threshold` seconds, and nothing else explains the silence — no tool running (its own line
    /// says what is happening), no retry (it has a countdown), no question waiting for the user, not stopping, not
    /// waiting in line for a model server's free slot (with many chats on one server that is most of them, often
    /// for minutes, and its status line already says so). A silent stream looked exactly like a working one; this
    /// is what tells them apart.
    public func quietFor(now: Date, threshold: TimeInterval = SessionVM.quietAfter) -> TimeInterval? {
        guard running, !stopping, retry == nil, runningToolName == nil, pendingGates.isEmpty,
              !(activity?.hasPrefix(Self.modelSlotActivityPrefix) ?? false),
              let last = lastProgressAt else { return nil }
        let quiet = now.timeIntervalSince(last)
        return quiet >= threshold ? quiet : nil
    }

    /// After this many seconds without a sign of life, the working row says the model is quiet.
    public static let quietAfter: TimeInterval = 30
    /// After this many, Active Agents says the chat has shown no activity.
    public static let inactiveAfter: TimeInterval = 60
    /// How the status line starts while the turn waits for a free slot on its model server (`AppTransport.apply`).
    public static let modelSlotActivityPrefix = "Waiting for a free model slot"
    public var stopping: Bool = false
    /// When Stop was last pressed: Force Stop is offered once a run is still stopping some seconds after it.
    @ObservationIgnored public var stopRequestedAt: Date?
    /// The token of the run working in this chat now, bumped when a run starts and when Force Stop lets one go (see
    /// `AppTransport.beginRun`). A run that finds the token changed under it is no longer the chat's, and leaves it alone.
    @ObservationIgnored public var runGeneration = 0
    /// A turn here ended in an error while the user wasn't looking at the chat: it counts towards the Dock badge until
    /// the chat is opened. Not kept across launches.
    public var unseenError = false
    /// The running turn takes messages while it works (an ordinary turn or a `/goal`; not a queue task or a
    /// compaction): Return in the composer sends into it.
    public var acceptsSteering = false
    /// Text handed back to the composer: messages sent into a turn that was stopped before it read them.
    public var returnedDraft: String?
    /// Messages sent into the running turn that the agent hasn't read yet.
    public var waitingSteers: Int {
        entries.reduce(0) { $0 + ($1.message?.steer == .waiting ? 1 : 0) }
    }
    /// `waitingSteers`, kept as messages are sent into the turn, read or taken back, rather than counted from the
    /// timeline: the always-visible status bar reads it, and reading `entries` there redrew it on every streamed token.
    public private(set) var waitingSteerCount = 0

    private func recountSteers() {
        let count = waitingSteers
        if waitingSteerCount != count { waitingSteerCount = count }
    }

    /// This chat's thinking level; nil = the provider's default.
    public var thinking: ThinkingLevel?
    /// The model's live reasoning for the current step (not persisted).
    public var reasoning: String = ""
    public var reasoningStarted: Date?
    /// A transient status line ("Compacting conversation…") shown while busy.
    public var activity: String?
    /// The active `/goal`, while its loop runs.
    public var goal: GoalState?
    /// Set while a model call is being retried (server down, timed out, busy).
    public var retry: RetryState?
    /// Background subagents this chat launched (running and finished).
    public var backgroundJobs: [BackgroundAgents.Job] = []
    /// Every subagent this chat started — waiting for a server, working, finished — and which model
    /// server each runs on, so the bar above the composer can show who is doing what, and where.
    public var agentRuns: [AgentRun] = []
    public var runningAgentRuns: [AgentRun] { agentRuns.filter(\.isRunning) }

    /// A run started, moved or ended: add it or replace it (the roster keeps them in start order).
    public func upsertAgent(_ run: AgentRun) {
        if let index = agentRuns.firstIndex(where: { $0.id == run.id }) {
            agentRuns[index] = run
        } else if !run.id.isEmpty {
            agentRuns.append(run)
        }
        // Bounded: the oldest finished runs go first.
        if agentRuns.count > 60, let old = agentRuns.firstIndex(where: { !$0.isRunning }) { agentRuns.remove(at: old) }
    }
    public var runningBackgroundJobs: [BackgroundAgents.Job] { backgroundJobs.filter { $0.status == .running } }
    /// The last `/goal` started in this chat and not yet completed; a bare
    /// `/goal` resumes it.
    public var lastGoal: String?
    /// The saved progress of this chat's last unfinished `/goal` (rounds, plan steps, last summary), written
    /// every round and kept until the goal completes; `/goal-resume` restarts from it.
    public var goalCheckpoint: GoalCheckpoint?
    /// When the last turn's (or round's) own work began: after the project was brought level with origin.
    @ObservationIgnored var workBegan: Date?
    /// After a goal or a turn that left something to look at and no picture of it: the offer above the composer to take
    /// one (see `AppTransport.offerPicture`). Gone when the user answers it or asks the chat for something else; it
    /// stays while the chat only carries on by itself. Not kept across launches.
    public var screenshotOffer: ScreenshotOffer?
    public struct ScreenshotOffer: Hashable, Sendable {
        /// What was asked for: the goal, or the message.
        public var goal: String
        public var reason: VisualWork.Reason
        /// It has to be seen moving: the offer is a video.
        public var moves: Bool

        public init(goal: String, reason: VisualWork.Reason, moves: Bool = false) {
            self.goal = goal
            self.reason = reason
            self.moves = moves
        }

        /// What its button says.
        public var button: String { moves ? "Record Video" : "Take Screenshot" }
    }
    /// What the sensitive-data shield masked before sending, by the assistant entry it belongs to (a chip on that
    /// turn). Counts only — never the values.
    public var masked: [String: ShieldReport] = [:]
    /// A report that came before the turn's answer did (a request that only called tools).
    public var pendingMask: ShieldReport?
    /// The chat was told that pictures and files that aren't plain text can't be checked.
    public var toldAboutUnchecked = false
    /// The plan a plan-mode run handed to `exit_plan_mode` (shown in the plan panel).
    public var proposedPlan: String?
    /// The plan panel already opened by itself for this chat (it does that only the first time).
    public var planAutoOpened = false

    /// The turn-phase machinery: Planning → Execution → Validation → Results, with the live draft,
    /// the ETA and the evidence. Reset per turn; kept for the last turn so the results card stays.
    public var turnPhase: TurnPhaseState?
    /// Whether the phases run at all for this chat (off: a plain question gets no ceremony).
    public var phasesEnabled = true
    /// Whether the turn in `turnPhase` shows its plan card. A question or a small task doesn't: it is answered
    /// like a conversation. Set when the work turns out to be planned (a step list, a goal, a queue task), or
    /// from the start when the user asked for every turn to be planned.
    public var turnPlanned = false
    /// The plan card to show, if the turn earned one.
    public var visibleTurnPhase: TurnPhaseState? { turnPlanned ? turnPhase : nil }

    /// The user prompts sent in this chat, with when they landed and where their results live.
    /// Backs the prompt timeline (Prompt History); oldest first.
    public var promptHistory: [PromptRecord] = []

    public struct PromptRecord: Identifiable, Hashable, Sendable {
        public let id: String
        public var text: String
        public var at: Date
        /// The turn-phase turn these results belong to (nil for a plain question that never phased).
        public var turnID: String?
        /// How the turn ended, for the timeline row's chip.
        public var outcome: Outcome
        /// Wall-clock the turn took, set when it ends.
        public var duration: TimeInterval?

        public enum Outcome: Hashable, Sendable {
            case none                  // still working / never finished
            case completed(evidence: Int)
            case blocked(reason: String)
            case failed(reason: String)
            case stopped

            public var label: String {
                switch self {
                case .none: "working…"
                case .completed: "completed"
                case .blocked: "needs you"
                case .failed: "failed"
                case .stopped: "stopped"
                }
            }
        }

        public init(id: String = UUID().uuidString, text: String, at: Date = .now,
                    turnID: String? = nil, outcome: Outcome = .none, duration: TimeInterval? = nil) {
            self.id = id
            self.text = text
            self.at = at
            self.turnID = turnID
            self.outcome = outcome
            self.duration = duration
        }
    }

    /// Whether the chat has anything for the plan panel.
    public var hasPlan: Bool { !todos.isEmpty || proposedPlan != nil || goal != nil || lastGoal != nil || !agentRuns.isEmpty }

    /// The last turn finished with a results card to show.
    public var hasResults: Bool { turnPhase?.phase == .results }

    /// The assistant entry of the turn in progress: the newest one after the last user message.
    public var currentAnswerID: String? {
        for entry in entries.reversed() {
            guard case .message(let body) = entry.kind, body.steer != .waiting else { continue }
            if body.role == .user { return nil }
            if body.role == .assistant { return entry.id }
        }
        return nil
    }

    public struct GoalState: Hashable, Sendable {
        public var text: String
        public var round: Int
        public var started: Date = .now
        /// Non-nil only for `/loopuntil`: the banner and Active Agents describe a timed loop, not a model-ended goal.
        public var deadline: Date?

        public init(text: String, round: Int, started: Date = .now, deadline: Date? = nil) {
            self.text = text
            self.round = round
            self.started = started
            self.deadline = deadline
        }
    }

    public struct RetryState: Hashable, Sendable {
        /// How many attempts have failed in a row.
        public var attempt: Int
        /// Why the last attempt failed ("the request timed out").
        public var reason: String
        /// When the next attempt goes out.
        public var nextAttempt: Date
    }

    /// Append a reasoning delta, keeping only the recent tail for display.
    public func appendReasoning(_ chunk: String) {
        if reasoning.isEmpty { reasoningStarted = .now }
        reasoning += chunk
        // (The UTF-8 length is constant-time and never less than the character count, so the walk over the whole
        // text only happens once it might be over.)
        if reasoning.utf8.count > 6_000, reasoning.count > 6_000 { reasoning = String(reasoning.suffix(4_000)) }
    }

    public func clearReasoning() {
        if !reasoning.isEmpty { reasoning = "" }
        // Only when it changes: this runs for every streamed chunk, and every write tells the views watching it.
        if reasoningStarted != nil { reasoningStarted = nil }
    }
    /// Id of the assistant entry currently receiving streamed deltas.
    public var streamingID: String?

    public init(id: String, title: String, cwd: String?, preset: PermissionPreset = .workspaceWrite) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.preset = preset
        self.updatedAt = .now
        self.startedAt = .now
    }

    public var isEmpty: Bool { entries.isEmpty }

    public var workspaceURL: URL? {
        guard let cwd, !cwd.isEmpty else { return nil }
        return URL(fileURLWithPath: cwd)
    }

    /// A chat without a project (a regular conversation).
    public var isPlain: Bool { workspaceURL == nil }

    /// For a chat without a project: a folder it works in other than its own scratch folder (a queue task from a
    /// chat without a project works in that chat's folder). Nil = its own.
    public var workFolder: String?

    public var projectName: String? {
        worktree.map { URL(fileURLWithPath: $0.repoPath).lastPathComponent } ?? workspaceURL?.lastPathComponent
    }

    /// The project this chat files under: a worktree chat belongs to the repo
    /// it was cut from, not to its temporary folder.
    public var projectPath: String? {
        worktree?.repoPath ?? cwd
    }

    /// Tool calls still in flight — the composer shows what is happening.
    public var runningTool: ToolActivity? {
        for entry in entries.reversed() {
            if let tool = entry.tool, !tool.isFinished { return tool }
        }
        return nil
    }

    /// The newest tool call still in flight, by name: what `runningTool` names, kept as it changes (a tool starting
    /// or finishing) rather than found by walking the transcript. The Active Agents list reads this once a second
    /// for every running chat, and reading `entries` there also made it watch every streamed token.
    public private(set) var runningToolName: String?
    /// Tool calls started and not finished yet, oldest first (several can run at once).
    @ObservationIgnored private var toolsInFlight: [(id: String, name: String)] = []

    private func clearToolsInFlight() {
        toolsInFlight = []
        if runningToolName != nil { runningToolName = nil }
    }

    private func updateRunningToolName() {
        let name = toolsInFlight.last?.name
        if runningToolName != name { runningToolName = name }
    }

    /// The folder this chat files under in the sidebar, standardized (a path through a symlink makes no second
    /// group); "" for a chat without a project. Worked out once per folder rather than on every sidebar pass.
    public var projectKey: String {
        let path = projectPath
        if let cached = projectKeyCache, cached.path == path { return cached.key }
        let key = path.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? ""
        projectKeyCache = (path, key)
        return key
    }
    @ObservationIgnored private var projectKeyCache: (path: String?, key: String)?

    // MARK: - Mutation

    @discardableResult
    public func appendMessage(_ role: MessageBody.Role, _ text: String, at: Date = .now) -> String {
        let entry = ChatEntry(at: at, kind: .message(.init(role: role, text: text)))
        entries.insert(entry, at: insertionIndex)
        if role == .user { latestPromptID = entry.id }
        updatedAt = .now
        return entry.id
    }

    /// Where a new row goes: above messages still waiting for the agent to read them (they stay at the bottom, under
    /// the work that went on before they were read), otherwise at the end.
    private var insertionIndex: Int {
        var index = entries.endIndex
        while index > entries.startIndex, entries[index - 1].message?.steer == .waiting { index -= 1 }
        return index
    }

    /// Show pictures of the work.
    public func appendShots(_ shots: WorkShots, at: Date = .now) {
        entries.insert(ChatEntry(at: at, kind: .shots(shots)), at: insertionIndex)
        updatedAt = .now
    }

    // MARK: Messages sent while the agent works

    /// A message sent into the running turn: the user's bubble, marked as waiting for the agent's next step.
    /// `steer: .answered` for a message only a status reply will answer (the run takes no messages).
    public func appendSteer(id: String, text: String, steer: MessageBody.Steer = .waiting, at: Date = .now) {
        entries.append(ChatEntry(id: id, at: at, kind: .message(.init(role: .user, text: text, steer: steer))))
        updatedAt = .now
        recountSteers()
    }

    /// A message the agent read mid-turn, replayed from the log: part of the turn it was sent into, so it is not the
    /// latest prompt.
    public func appendReadSteer(_ text: String, at: Date) {
        entries.append(ChatEntry(at: at, kind: .message(.init(role: .user, text: text, steer: .read))))
    }

    /// The agent read these messages (as one, oldest first): the first bubble now holds them all and says so, the
    /// others go. Returns the text it holds, or nil when none of them is here.
    @discardableResult
    public func markSteersRead(ids: [String]) -> String? {
        let indices = ids.compactMap { id in entries.firstIndex { $0.id == id } }
        guard let first = indices.first, case .message(var body) = entries[first].kind else { return nil }
        let texts = indices.compactMap { entries[$0].message?.text }.filter { !$0.isEmpty }
        body.text = texts.joined(separator: "\n\n")
        body.attachments = indices.flatMap { entries[$0].message?.attachments ?? [] }
        body.steer = .read
        entries[first].kind = .message(body)
        // What those messages carried may still be on its way to the disk (`setAttachments` comes after the copy):
        // it goes to the bubble that now holds them.
        for index in indices.dropFirst() { steersMerged[entries[index].id] = entries[first].id }
        let rest = Set(ids.dropFirst())
        entries.removeAll { rest.contains($0.id) && $0.message?.steer == .waiting }
        updatedAt = .now
        recountSteers()
        return body.text
    }

    /// Show what a message carried under its bubble (see `MessageBody.attachments`). Adds to what it shows already:
    /// a bubble holding several messages read as one gets each one's, in whatever order their copies land.
    public func setAttachments(id: String, _ attachments: [AttachmentReference]) {
        let target = steersMerged[id] ?? id
        guard let index = entries.lastIndex(where: { $0.id == target }),
              case .message(var body) = entries[index].kind else { return }
        let added = attachments.filter { !body.attachments.contains($0) }
        guard !added.isEmpty else { return }
        body.attachments += added
        entries[index].kind = .message(body)
    }

    /// Messages read as one (`markSteersRead`): each one's id to the bubble that holds it now.
    @ObservationIgnored private var steersMerged: [String: String] = [:]

    /// A status reply came back for a message sent while the agent worked: it goes right under the message. When
    /// it answered the message in full (`relay == false`) the message is done — it no longer waits for the agent.
    /// Returns the reply's id, or nil when the message is gone.
    @discardableResult
    public func answerSteer(id: String, reply: String, relay: Bool, at: Date = .now) -> String? {
        let target = steersMerged[id] ?? id
        guard let index = entries.firstIndex(where: { $0.id == target }),
              case .message(var body) = entries[index].kind else { return nil }
        if !relay, body.steer == .waiting {
            body.steer = .answered
            entries[index].kind = .message(body)
        }
        let answer = ChatEntry(at: at, kind: .message(.init(role: .assistant, text: reply)))
        entries.insert(answer, at: index + 1)
        updatedAt = .now
        recountSteers()
        return answer.id
    }

    /// Take away the bubbles of messages that never reached the agent (they are sent again, or back in the box).
    public func removeSteers(ids: Set<String>) {
        entries.removeAll { ids.contains($0.id) && $0.message?.steer == .waiting }
        recountSteers()
    }

    public func note(_ text: String, role: MessageBody.Role = .notice) {
        appendMessage(role, text)
    }

    /// Append streamed assistant text, opening a new bubble if none is live.
    public func appendDelta(_ chunk: String) {
        if let streamingID,
           let index = entries.lastIndex(where: { $0.id == streamingID }),
           case .message(var body) = entries[index].kind, body.role == .assistant {
            // Let go of the row's copy of the text first, so `+=` appends in place instead of copying the whole
            // reply on every chunk.
            entries[index].kind = .todos([])
            body.text += chunk
            entries[index].kind = .message(body)
            touchWhileStreaming()
        } else {
            streamingID = appendMessage(.assistant, chunk)
        }
    }

    /// Keep `updatedAt` current while a reply streams or tools run, a few times a minute rather than once per chunk or
    /// call: the chat's sidebar row labels itself by it ("just now", "2m ago") and redraws on every write, and an
    /// agent working in the background calls tools several times a second.
    private func touchWhileStreaming(now: Date = .now) {
        if now.timeIntervalSince(updatedAt) >= Self.streamingTouchInterval { updatedAt = now }
    }

    /// How stale `updatedAt` may get while a reply streams into an open bubble, in seconds.
    static let streamingTouchInterval: TimeInterval = 5

    /// Close the streaming bubble so the next text starts a fresh one (a tool
    /// call in between is what makes this matter).
    public func endStreaming() {
        if let streamingID,
           let index = entries.lastIndex(where: { $0.id == streamingID }),
           case .message(let body) = entries[index].kind,
           body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            entries.remove(at: index)  // drop an empty bubble left by a tool-only turn
        }
        self.streamingID = nil
    }

    public func startTool(id: String, name: String, preview: String, at: Date = .now) {
        endStreaming()
        entries.insert(ChatEntry(id: id, at: at, kind: .tool(.init(name: name, preview: preview))), at: insertionIndex)
        toolsInFlight.removeAll { $0.id == id }
        toolsInFlight.append((id, name))
        updateRunningToolName()
        touchWhileStreaming()
    }

    public func finishTool(id: String, ok: Bool, summary: String, output: String?) {
        if toolsInFlight.contains(where: { $0.id == id }) {
            toolsInFlight.removeAll { $0.id == id }
            updateRunningToolName()
        }
        guard let index = entries.lastIndex(where: { $0.id == id }),
              case .tool(var activity) = entries[index].kind else { return }
        activity.isOk = ok
        activity.summary = summary
        activity.output = output
        entries[index].kind = .tool(activity)
        touchWhileStreaming()
    }

    /// Show the clips a tool made on its card. (They are files: nothing of them is held here.)
    public func attachClips(id: String, _ clips: [AttachmentReference]) {
        guard let index = entries.lastIndex(where: { $0.id == id }),
              case .tool(var activity) = entries[index].kind else { return }
        activity.clips = clips
        entries[index].kind = .tool(activity)
        touchWhileStreaming()
    }

    /// Show what a tool captured on its card.
    public func attachImages(id: String, _ images: [Data]) {
        guard let index = entries.lastIndex(where: { $0.id == id }),
              case .tool(var activity) = entries[index].kind else { return }
        activity.images = images
        entries[index].kind = .tool(activity)
        // Bound memory: only the newest cards keep their pictures.
        var kept = 0
        for i in entries.indices.reversed() {
            guard case .tool(var a) = entries[i].kind, !a.images.isEmpty else { continue }
            kept += 1
            if kept > 30 { a.images = []; entries[i].kind = .tool(a) }
        }
        touchWhileStreaming()
    }

    /// Record a completed tool in one step (used when replaying a stored log).
    public func addFinishedTool(id: String, name: String, preview: String,
                                summary: String?, output: String?, ok: Bool, at: Date, edits: [FileEdit] = []) {
        entries.append(ChatEntry(id: id, at: at, kind: .tool(
            .init(name: name, preview: preview, summary: summary, output: output, isOk: ok, edits: edits)
        )))
    }

    // MARK: Turn footers and file edits

    /// Put a turn's tokens, speed and timing on its answer.
    public func setStats(_ stats: GenerationStats, on entryID: String) {
        guard let index = entries.lastIndex(where: { $0.id == entryID }),
              case .message(var body) = entries[index].kind else { return }
        body.stats = stats
        entries[index].kind = .message(body)
    }

    /// The folder a call's relative paths mean, as far as the chat itself knows: its own scratch folder is the
    /// transport's to say (`AppTransport.workingFolder`).
    private var editBase: String? { cwd ?? workFolder }

    /// The model asked for these calls: keep the file tools' arguments until they finish.
    public func noteToolCalls(_ calls: [ToolCall]) {
        for call in calls where FileEdits.toolNames.contains(call.name) { pendingEditCalls[call.id] = call }
    }

    /// The tool about to report its result changed these files.
    public func noteFileChanges(_ changes: [FileChange]) {
        pendingFileChanges.append(contentsOf: changes)
    }

    /// A tool call finished: work out the files it touched, keep them on its card and in `fileEdits`, and return
    /// them (for the log). `base` is the folder the call ran in, so that every path is a full one.
    @discardableResult
    public func finishFileEdits(toolID: String, name: String, ok: Bool, output: String,
                                base: String? = nil) -> [FileEdit] {
        let call = pendingEditCalls.removeValue(forKey: toolID)
        let changes = pendingFileChanges
        pendingFileChanges = []
        // A call that failed did nothing its arguments say, only what it reports itself (a subagent stopped half way).
        guard !changes.isEmpty || (ok && call != nil) else { return [] }
        let edits = FileEdits.edits(tool: name, arguments: ok ? call?.arguments : nil, output: output, changes: changes,
                                    base: base ?? editBase)
        guard !edits.isEmpty, let index = entries.lastIndex(where: { $0.id == toolID }),
              case .tool(var activity) = entries[index].kind else { return edits }
        activity.edits = edits
        entries[index].kind = .tool(activity)
        let at = Date()
        fileEdits.append(contentsOf: edits.map { FileEditRecord(edit: $0, promptID: latestPromptID, at: at) })
        return edits
    }

    /// Files changed with no tool call of the chat's own to put them on: a background agent's, known once it ended.
    /// (They aren't on a row of the timeline, so they are gone when it is read back from disk.)
    public func addFileEdits(_ changes: [FileChange]) {
        let edits = FileEdits.edits(tool: AgentTool.name, arguments: nil, output: "", changes: changes, base: nil)
        let at = Date()
        fileEdits.append(contentsOf: edits.map { FileEditRecord(edit: $0, promptID: latestPromptID, at: at) })
    }

    /// Rebuild `fileEdits` (and `latestPromptID`) from the timeline — after it loads from disk. Tool rows stored
    /// before edits were kept fall back to what their name and preview tell.
    public func rebuildFileEdits() {
        var records: [FileEditRecord] = []
        var prompt: String?
        for entry in entries {
            switch entry.kind {
            case .message(let body) where body.role == .user && body.steer == nil:
                prompt = entry.id
            case .tool(let activity) where activity.isOk == true || !activity.edits.isEmpty:
                let edits = activity.edits.isEmpty
                    ? FileEdits.fallback(tool: activity.name, preview: activity.preview, base: editBase)
                    : activity.edits
                records += edits.map { FileEditRecord(edit: $0, promptID: prompt, at: entry.at) }
            default:
                break
            }
        }
        fileEdits = records
        latestPromptID = prompt
    }

    /// The agent changed its to-do list. Steps it ticked off get a line of their own in the transcript, which stays
    /// where it is; it is returned, for the log.
    @discardableResult
    public func setTodos(_ items: [TodoItem]) -> PlanTicks? {
        let ticks = PlanTicks(from: todos, to: items)
        todos = items
        planIsCurrent = !items.isEmpty
        planAside = nil
        // Keep one todo card, at the point the list last changed.
        entries.removeAll { $0.todos != nil }
        guard !items.isEmpty else { return nil }
        endStreaming()
        if let ticks { entries.insert(ChatEntry(kind: .ticks(ticks)), at: insertionIndex) }
        entries.insert(ChatEntry(kind: .todos(items)), at: insertionIndex)
        touchWhileStreaming()
        return ticks
    }

    public func recordFileChanges(_ changes: [FileChange]) {
        for change in changes {
            changedFiles.removeAll { $0.url == change.url }
            changedFiles.insert(change, at: 0)
        }
        if changedFiles.count > 40 { changedFiles = Array(changedFiles.prefix(40)) }
    }
}
