import Foundation
import AppKit
import Observation
import VisionHarnessCore

/// Drives agent sessions in-process: one `Engine` per conversation, its event
/// stream folded into the session's timeline, items mirrored to the
/// `ConversationLog`. This app IS the harness — no external process.
@MainActor
@Observable
public final class AppTransport {
    public let config: AppConfig
    public let log: ConversationLog

    public private(set) var sessions: [SessionVM] = []
    public var selectedID: String? {
        // Moving to another chat writes what the one left behind still had waiting, or lets it go when it was a new
        // chat nobody used. Every way of leaving a chat comes through here.
        didSet {
            guard oldValue != selectedID else { return }
            if let oldValue, !letGoIfUnused(oldValue) { log.flush(oldValue) }
            if selectedID != nil { nothingOpenOnPurpose = false }
            // Queue auto-follow, archive restore and explicit deselection are selection changes too. A chat-scoped
            // microphone must not remain attached to the previous chat merely because no AppModel.select call ran.
            onSelectionChanged?()
        }
    }
    /// Nothing is selected because the user went from a new chat to a screen without one (see `leaveNothingOpen`), and
    /// not because no chat was ever opened: the queue doesn't put its next task's chat there.
    @ObservationIgnored var nothingOpenOnPurpose = false
    /// A new chat nobody used goes when the user leaves it, and at the next launch (see AppTransport+NewChats). The app
    /// turns this on; without it a chat stays until it is archived or deleted.
    @ObservationIgnored var letsUnusedChatsGo = false
    /// Told when another chat is selected, however it was (the app moves to the mode whose screen draws it).
    @ObservationIgnored public var onSelectionChanged: (() -> Void)?
    public var banner: String? {
        // A banner about something else is no longer about the AWS sign-in.
        didSet { awsSignInProfile = nil }
    }
    /// Set right after a banner that says a Bedrock route's AWS sign-in ran out: the AWS CLI profile
    /// the banner's "Sign in to AWS…" button signs in again.
    public var awsSignInProfile: String?
    /// Plugin manifests loaded for the current project, and any that failed.
    public private(set) var plugins: [PluginManifest] = []
    public private(set) var pluginErrors: [String] = []
    /// Instruction files and skills the active project contributes.
    public private(set) var projectContext: ProjectContext?
    /// AI-generated, agent-proposed and imported skills waiting for approval.
    public private(set) var pendingDrafts: [SkillDraft] = []
    /// Bumped whenever skills change on disk through the app, so open views reload.
    public private(set) var skillsRevision = 0
    @ObservationIgnored public let skillLocations: SkillLocations
    /// API keys, tokens and passwords the agent uses as `{{vault:NAME}}`.
    @ObservationIgnored public let vault: CredentialVault
    /// Bumped when the vault changes through the app, so open views reload
    /// and engines rebuild their prompt.
    public private(set) var vaultRevision = 0
    /// Per chat: credentials set to "ask first" that the user has allowed.
    @ObservationIgnored private var vaultGrants: [String: VaultGrants] = [:]
    /// Per chat: background subagents it launched.
    @ObservationIgnored private var backgroundPools: [String: BackgroundAgents] = [:]
    /// The model servers subagents run on: the main route is the primary, the other routes that allow subagents
    /// are workers. One per app, shared by every chat, so two chats can't both fill the same Spark.
    @ObservationIgnored let fleet = AgentFleet()
    /// Which files agents are changing right now, and whose they are. One per app, like the fleet: two chats may
    /// work in the same folder.
    @ObservationIgnored let claims = WorkspaceClaims()
    /// Per chat: every subagent it started — waiting for a server, working, finished.
    @ObservationIgnored var rosters: [String: AgentRoster] = [:]
    /// Worker route → what the server said it serves, and when (a Spark may have swapped models since).
    @ObservationIgnored var workerProbe: [String: (info: ModelInfo, at: Date)] = [:]
    /// Agent types by project folder, with the stamp of the files they were read from.
    @ObservationIgnored var agentCatalogs: [String: (catalog: AgentCatalog, stamp: String)] = [:]
    /// Project folder → the agent files' stamp as a turn just read it off the main thread (see `prepareTurn`), so
    /// building that turn's engine doesn't list the folders again on it.
    @ObservationIgnored var agentStampsChecked: [String: (stamp: String, at: Date)] = [:]
    /// Per chat: queue tasks the agent has added (capped, so a runaway loop
    /// can't flood the queue).
    @ObservationIgnored private var agentQueuedCount: [String: Int] = [:]
    static let maxAgentQueuedTasksPerChat = 20
    /// Automatic continuations in a row that count, since the user last sent something, per chat
    /// (see `continueAfterBackgroundAgents`).
    @ObservationIgnored private var autoContinuations: [String: Int] = [:]
    /// Chats carrying on by themselves right now (after their background agents finished): unattended work. The mark
    /// belongs to the run (`beginRun` sets it, `endRun` takes it away).
    @ObservationIgnored private var autoTurns: Set<String> = []
    /// How many times in a row a chat carries on by itself after its background agents: with a turn cap, and without
    /// one when they bring nothing new.
    static let maxAutoContinuations = 3
    /// Per chat: what its background agents last brought it, without the numbers in it (see `bringsNothingNew`).
    @ObservationIgnored private var lastReports: [String: Set<String>] = [:]
    /// Per chat: the finished background agents it has last asked the user to reply about.
    @ObservationIgnored private var askedAbout: [String: Set<String>] = [:]
    /// Per chat: the token of the last run somebody asked for (see `isLastAskedRun`).
    @ObservationIgnored private var askedRuns: [String: Int] = [:]
    /// Chats whose last turn stopped before its work was done and left it to the user how to go on: at the turn cap,
    /// going in circles, short of what it said it would do, a goal that needs an answer, or the user's Stop.
    /// Queue tasks and automations too, however they ended. Until the next turn they don't start again by themselves.
    @ObservationIgnored private var pausedTurns: Set<String> = []
    /// Where the task queue is persisted.
    @ObservationIgnored private let queueFile: URL
    /// The harness's persistent memory — facts that outlive any one chat,
    /// stored with the app (never inside a project folder).
    @ObservationIgnored public let memory: HarnessMemory
    /// The durable prompt ledger: every prompt sent in any mode (chat, code,
    /// agent, automation), with its outcome, duration and artifacts. Backs the
    /// Prompt History viewer and the model's own introspection tools.
    @ObservationIgnored public let promptHistory: PromptHistoryStore
    /// Every file and picture a prompt carried, and every picture rolled off a request, kept by content.
    @ObservationIgnored public let attachments: AttachmentStore
    /// The pictures and clips on the chats' own cards, and the clips recorded on the way there, by chat.
    @ObservationIgnored let workFiles: WorkFiles
    /// The git-keep-in-sync layer for open projects (fakeable in tests).
    @ObservationIgnored var gitSync: GitSync?
    /// Workspace path → when its branch was last auto-synced (throttles the
    /// fetch to one per few minutes of work, not one per message).
    @ObservationIgnored private var lastGitSyncAt: [String: Date] = [:]
    /// Chats where the user (or a prompt) declined the automatic git sync.
    @ObservationIgnored var gitSyncDeclined: Set<String> = []
    /// Each chat's unfinished `/goal` progress on disk (see `GoalCheckpoint`).
    @ObservationIgnored let goalCheckpoints: GoalCheckpointStore
    /// The auto-merge running now: merges go one at a time, since worktree chats share their main checkout.
    @ObservationIgnored var autoMergeChain: Task<Void, Never>?
    /// The naming request waiting or under way for each chat (one at a time per chat), with a token so a finished
    /// request only clears its own entry (see `scheduleNaming`).
    @ObservationIgnored private var namingTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Chats whose naming request has gone to the model (past waiting for the chat to be idle): a turn starting
    /// stops it, since a naming request never runs beside the chat's own turn. Keyed to the request's token, so a
    /// cancelled request finishing late can't clear the flag of the one that replaced it.
    @ObservationIgnored private var namingAsking: [String: UUID] = [:]
    /// How often a title that only drifts is looked at again (tests shorten it).
    @ObservationIgnored var namingRule = ChatNaming.Rule.standard
    /// How long a chat must stay idle before its naming request goes to the model (tests shorten it). A chat that
    /// carries on at once (the user's next message, a goal round, an automatic continuation) would otherwise cancel
    /// the request mid-stream: in a busy chat that was every other request.
    @ObservationIgnored var namingIdleDelay: TimeInterval = 3
    /// After a naming request was cut off by the chat's own next turn, how long before another is scheduled (tests
    /// shorten it). Its activity is kept, so the first turn after this asks.
    @ObservationIgnored var namingCancelBackoff: TimeInterval = 300
    /// Per chat: no new naming request before this time (see `namingCancelBackoff`).
    @ObservationIgnored private var namingBackoffUntil: [String: Date] = [:]
    /// Naming requests waiting for their chat to go idle, woken where a chat's run ends (see `runTasks`).
    @ObservationIgnored private let idleWaiters = IdleWaiters()
    /// Per-chat unsent prompt drafts, persisted as the user types.
    @ObservationIgnored private let draftsDirectory: URL
    /// Automations currently running (by id), so two ticks never double-run. Observed: the Automations screen
    /// shows how many are running (it changes only when a run starts or ends).
    public private(set) var runningAutomations: Set<String> = []
    /// How engines retry model calls that fail transiently (tests shorten it).
    @ObservationIgnored var retryPolicy: RetryPolicy = .standard
    /// `retryPolicy`, with the "Wait out usage limits" setting applied: a used-up plan window (Kimi Code's five-hour
    /// limit) is waited out and the turn carries on by itself, or ends the turn at once when the setting is off.
    var usageAwareRetry: RetryPolicy {
        var policy = retryPolicy
        policy.waitsOutUsageLimits = config.waitOutUsageLimits
        return policy
    }
    /// Pause before re-running a goal round that failed on an error, by how
    /// many rounds in a row have failed (tests shorten it).
    @ObservationIgnored var goalErrorBackoff: @Sendable (Int) -> TimeInterval = { RequestRetry.backoff(attempt: $0 + 1) }
    /// The clock for `/loopuntil` labels and deadline decisions. Tests can advance it without waiting minutes.
    @ObservationIgnored var loopNow: @Sendable () -> Date = Date.init

    @ObservationIgnored private var engines: [String: Engine] = [:]
    /// What each session's engine was built with; a mismatch rebuilds it
    /// (provider or served model changed, window re-detected, thinking level).
    @ObservationIgnored private var engineKeys: [String: EngineKey] = [:]
    @ObservationIgnored private var transcripts: [String: [LLMMessage]] = [:]
    /// Pending permission questions, keyed by a token unique to each question
    /// (tool-call ids repeat across turns and chats: "call-0", "xml-0").
    @ObservationIgnored private var gates: [String: (cont: CheckedContinuation<Bool, Never>, sessionID: String)] = [:]
    /// Screen/computer approvals per chat, kept across engine rebuilds.
    @ObservationIgnored private var computerGrants: [String: ComputerGrants] = [:]
    /// The iOS simulators, Android emulators and phones the device tools and the Device pane use: one for the app.
    public let deviceHub = DeviceHub()
    /// The user's own browser (Ludworks Browser): one client for the app, talking to its agent API over 127.0.0.1.
    /// Nil when Ludworks Browser isn't installed.
    @ObservationIgnored public let ludworksBrowser: LudworksBrowser?
    /// Per chat: the browser the browser_* tools drive — its tabs, its site grants. Made once per chat.
    @ObservationIgnored private var browserChats: [String: BrowserChat] = [:]
    /// Per chat, what the user allowed the device tools (a phone, acting in Plan mode, the Simulator window).
    @ObservationIgnored private var deviceGrants: [String: DeviceGrants] = [:]
    /// While the Device pane is open, every chat gets the device tools (as a phone app's project does).
    @ObservationIgnored public var devicePaneOpen = false
    /// The phone apps found in each workspace folder, and when (looked for again after a minute).
    @ObservationIgnored private var mobileProjectCache: [String: (at: Date, projects: [MobileProject])] = [:]
    @ObservationIgnored private var fileLedgers: [String: FileLedger] = [:]
    /// Messages sent into a running turn, per chat (see `steer`).
    @ObservationIgnored var steeringInboxes: [String: SteeringInbox] = [:]
    /// Chats whose message is on its way back to the box, while the pictures it carried are being kept
    /// (see `returnToBox`).
    @ObservationIgnored var returningToBox: Set<String> = []
    /// How many answers are on their way to a chat that aren't runs of its own (see `awaitAnswer`).
    @ObservationIgnored var awaitedAnswers: [String: Int] = [:]
    /// Per chat, bumped each time the copy on disk of what waits in its turn is asked to change (see `keepWaitingSteers`).
    @ObservationIgnored private var steerSaves: [String: Int] = [:]
    /// When each kind of save failure was last put in the banner (see `reportSaveFailure`).
    @ObservationIgnored private var saveFailureReported: [String: Date] = [:]
    /// Server-reported context ceilings (from overflow errors), which a later
    /// probe of the advertised window must not raise again.
    @ObservationIgnored private var overflowCeiling: [String: Int] = [:]
    /// The one "agents are working" activity, held while `needsToStayAwake` (see `reconcileKeepAwake`).
    @ObservationIgnored private var awakeActivity: NSObjectProtocol?
    @ObservationIgnored private var watchingAwake = false
    @ObservationIgnored private var keepAwakeCheck: Task<Void, Never>?
    /// The runs taking a picture the user asked for, by chat (see AppTransport+GoalScreenshot).
    @ObservationIgnored var shotRuns: [String: ShotRun] = [:]
    /// Finished goals and turns with nothing to look at so far, by chat (see `reconsiderGoalScreenshot`).
    @ObservationIgnored var plainGoals: [String: FinishedGoal] = [:]
    /// The turn or round going on in each chat that shows its work by itself (see AppTransport+WorkPictures).
    @ObservationIgnored var watches: [String: WorkWatch] = [:]
    /// How often in a row a chat's agent was asked to show its work and didn't, and what it could have used.
    @ObservationIgnored var missedPictures: [String: (means: GoalScreenshot.Means, times: Int)] = [:]
    /// Whether macOS lets Vision see the screen, without asking the user for it. (Tests say so themselves.)
    @ObservationIgnored var mayRecordScreen: @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() }
    /// The same for pressing keys and clicking.
    @ObservationIgnored var mayPressKeys: @MainActor () -> Bool = { CGPreflightPostEventAccess() }
    @ObservationIgnored var runTasks: [String: Task<Void, Never>] = [:] {
        // Every run ends by clearing its entry: whatever was waiting for that chat to be idle looks again.
        didSet { if !idleWaiters.isEmpty { wakeIdleWaiters() } }
    }
    /// Automation runs working now, by their chat: what is needed to record how each ended, once (see
    /// `endAutomationRun`), and which chats' permission prompts nobody is there to answer.
    @ObservationIgnored private var automationRuns: [String: ActiveAutomationRun] = [:]
    /// Queue tasks' runs as `work` waits for them, by chat: Force Stop (or deleting the chat) ends the wait even when
    /// the run itself never finishes.
    @ObservationIgnored private var runEnds: [String: RunEnd] = [:]
    @ObservationIgnored private let basePrompt: String
    /// Route ID → context window (tokens) learned from a server probe.
    @ObservationIgnored private var probedContext: [String: Int] = [:]
    /// Route ID → what the server said it serves, and when we last asked.
    @ObservationIgnored private var routeInfo: [String: RouteInfo] = [:]
    /// Bumped when what a probe learned changes (the served model, its list, the window, a learned ceiling), so the
    /// views showing the model or the gauge redraw then, and not on every probe that only renews the answer's date.
    private(set) var routeRevision = 0
    /// Route IDs whose probe is already in flight (avoids duplicate requests).
    @ObservationIgnored private var probingContext: Set<String> = []
    /// Chats told this turn that it ran on a backup.
    @ObservationIgnored private var failoverNoticed: Set<String> = []

    // MARK: - Turn phases (Planning → Execution → Validation → Results)

    /// The learned-ETA cache, persisted next to the queue. One per app: every
    /// chat's finished turns feed it, which is how estimates refine over time.
    @ObservationIgnored let phaseRunner: TurnPhaseRunner
    /// The validation loopback cap (nil = unlimited). Settings change it.
    @ObservationIgnored public var phaseLoopbackCap: Int?

    // MARK: - The machine-in-use glow

    /// True while a computer-use tool of the selected session (any session,
    /// actually — the glow is about the machine, not a chat) is on the machine:
    /// observing it or controlling it. The glow controller watches this.
    public private(set) var machineInUse = false {
        didSet { MachineGlowController.shared.setActive(machineInUse) }
    }
    /// Tools that touch the machine; a running one of these lights the glow.
    private static let machineTools = ["screenshot", "list_windows", "screen_watch", "record_video", "ui_tree",
                                       "inspect_process", "view_image", "mouse", "keyboard", "focus_app"]

    // MARK: - Task queue

    /// The unattended work list. One queue per app; persisted so a week-long
    /// run survives restarts.
    public var queue: TaskQueue = TaskQueue() {
        didSet { scheduleQueueWrite() }
    }
    /// While `true`, the runner keeps working queued tasks one after another.
    public private(set) var queueRunning = false
    /// The task the runner is working right now (nil between tasks).
    public private(set) var queueActiveTaskID: String?
    /// Set while the runner works only these tasks (Resume on a blocked or
    /// failed task) rather than the whole queue; nil = the whole queue.
    public private(set) var queueOnlyTasks: [String]?
    /// The chat the queue last brought to the front; it only follows on to
    /// the next task while the user is still there.
    @ObservationIgnored private var queueFollowedSession: String?
    /// Per chat, the route a retry switched the engine to mid-run.
    @ObservationIgnored private var retryRoute: [String: ProviderProfile] = [:]
    /// Per chat, the route its running turn resolved at the start of the turn, with the run's generation — kept
    /// for as long as the turn runs (the engine holds it too from when it is built, but this one survives
    /// `resetRouteCache` forgetting every engine, and an evicted idle chat), so the Active Agents list can always
    /// say which model a running chat is on. The generation makes a run a run that was let go of (Force Stop,
    /// replaced by a newer one) unable to plant its route into the newer run's slot. Cleared when the turn ends.
    @ObservationIgnored private var runRoute: [String: (generation: Int, profile: ProviderProfile)] = [:]
    /// The configured route id captured at run start. A later per-chat "next turn" selection must not reroute retries
    /// of the current transcript; the resolved profile may still follow a model swap on that same server.
    @ObservationIgnored private var runRouteIDs: [String: (generation: Int, routeID: String)] = [:]
    /// Per chat, the adjacent-chat snapshot the peer tools read (refreshed
    /// each turn on the main actor; the tools run on a pool thread).
    @ObservationIgnored private var chatBoxes: [String: ChatDirectoryBox] = [:]
    /// The runner's loop, while one exists (running, or winding down after Stop).
    private var queueLoop: Task<Void, Never>?
    /// Bumped on every start, so a loop that is still winding down after a
    /// Stop can never clobber the state of the run that replaced it.
    @ObservationIgnored private var queueGeneration = 0
    /// Sessions working a queue task right now; values are the task id.
    @ObservationIgnored var queueSessions: [String: String] = [:]
    /// After this many tasks in a row fail on errors (not on the model's own
    /// verdict), the queue pauses instead of burning through the rest.
    static let queueMaxErroredTasks = 3

    struct RouteInfo: Hashable {
        var servedModel: String
        var servedModels: [String]
        var context: Int?
        var at: Date
    }

    struct EngineKey: Hashable {
        var profile: ProviderProfile
        var window: Int
        var thinking: ThinkingLevel?
        var preset: PermissionPreset
        /// Hash of the skills in the prompt and the tools they enable.
        var skills: Int
        var computerTools: Bool
        /// Whether the browser_* tools are offered (the setting), and whether Ludworks Browser is installed.
        var browser: Bool
        var vision: Bool
        /// The vault's names are in the prompt; a change rebuilds it.
        var vault: Int
        /// The subagent types (and the files they come from) are in the tool descriptions.
        var agents: String
        /// The backups the main model's client falls over to.
        var backups: [ProviderProfile]
        /// The subagent servers and their privacy are in the prompt and the agent tools' descriptions.
        var servers: [SubagentServers.Entry]
        /// How many subagents can be at work at once, as far as the prompt and the tools tell it apart: 0 (their tools
        /// and what the prompt says of them are gone), 1 (one after the other) or 2 (more).
        var subagentPlaces = 2
        /// Unattended work (a queue task, `/goal`): no backups or subagent servers that are interactive-only.
        var unattended: Bool
        /// Folders added to this chat are in the prompt and the permission boundary.
        var folders: [String] = []
        var agentMode = false
        var agentSkills = false
        /// How many pictures a request to this route may carry (the setting, or what the server said).
        var imageLimit = ImageBudget.defaultMaxImages
        /// The device tools and what the prompt says about testing on a device (nil = none for this chat).
        var devices: String? = nil
        /// The integrations whose key is saved: their tools and the prompt's lines about them.
        var integrations: Set<Integration> = []
        /// "Wait out usage limits" (the engine's retry policy carries it).
        var waitsOutUsageLimits = true
        /// Whether a Periscope engine is running (it adds the periscope tool), and the knowledge folders.
        var periscope = false
        var knowledge: [String] = []
        /// The most steps one run takes (nil: no cap), see `stepCap(for:)`.
        var stepCap: Int? = nil
        /// What the prompt tells the agent to show its work with (nil: nothing), see `showingMeans(for:)`.
        var shows: GoalScreenshot.Means? = nil
        /// And whether it may play what it records, see `mayAct(_:)`.
        var acts = false
    }

    /// Everything about skills one turn needs: what exists, what's on, and the prompt text.
    struct SkillState {
        let all: [Skill]
        let active: [Skill]
        let result: SkillPromptResult
        let signature: Int
    }
    /// Route ID → the fully-built system prompt (base + project context +
    /// preset), cached so the context gauge's token estimate reads a string
    /// instead of re-loading project files on every keystroke.
    @ObservationIgnored private var systemPrompts: [String: String] = [:]
    /// Called when tools touch files, so the code-mode editor can reload.
    @ObservationIgnored public var onFilesChanged: (([FileChange]) -> Void)?
    /// True while the model server is switching models (Spark swapper).
    @ObservationIgnored var isServerSwitching: (() -> Bool)?
    /// Handles `/swap [model]`; the chat has its answer when this returns.
    @ObservationIgnored var onSwapCommand: (@MainActor (String?, SessionVM) async -> Void)?
    /// The agent's `model_server` tool: whether any Spark Swapper box is connected, what a request would do (for
    /// the permission prompt), and carrying one out.
    @ObservationIgnored var modelServerConfigured: (() -> Bool)?
    @ObservationIgnored var modelServerDescribe: (@MainActor (ModelServerRequest) async -> String)?
    @ObservationIgnored var modelServerPerform: (@MainActor (ModelServerRequest) async -> String)?

    // MARK: - Chats without a project

    /// The folder a chat without a project works in: its own scratch folder under the app's data folder (made on
    /// first use), or the one it was lent.
    func scratchFolder(for vm: SessionVM, create: Bool = false) -> URL {
        let folder = vm.workFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? ChatPrompt.scratchFolder(chatID: vm.id, appSupport: skillLocations.appSupport)
        if create { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return folder
    }

    /// The folder the chat's agent works in, which relative paths in its calls mean: the project, or the chat's own
    /// scratch folder.
    func workingFolder(of vm: SessionVM) -> URL {
        vm.workspaceURL ?? scratchFolder(for: vm)
    }

    /// The start of a chat's system prompt: with a project, the coding agent's prompt and the project's
    /// instructions; without one, a regular conversation's, with the user's own instruction files (and memory) from
    /// their home folder as before, and no project context.
    static func basePrompt(for vm: SessionVM, workspace: URL, coding: String, model: String,
                           projectContext: ProjectContext?, home: URL, additionalRoots: [URL] = []) -> String {
        if let project = vm.workspaceURL {
            // Project instructions + skills + plugin tools are what make this a
            // harness rather than a chat window.
            let context = projectContext?.root == project ? projectContext! : ProjectContext.load(root: project, additionalRoots: additionalRoots)
            let environment = ProjectContext.environmentBlock(workspace: project, model: model, preset: vm.preset,
                                                              additionalWorkspaces: additionalRoots)
            return coding + "\n\n" + context.promptSupplement(environment: environment, includeSkills: false)
        }
        var prompt = ChatPrompt.base(project: nil, scratch: workspace, codingPrompt: coding)
        prompt += "\n\n" + ChatPrompt.environment(scratch: workspace, model: model, preset: vm.preset,
                                                  folders: additionalRoots.map(\.path))
        if let own = ChatPrompt.userInstructions(ProjectContext.instructionFiles(root: home)) {
            prompt += "\n\n" + own
        }
        // Folders added to the chat bring their own instruction files, as a project's do.
        for folder in additionalRoots {
            for file in ProjectContext.instructionFiles(root: folder, labelPrefix: folder.lastPathComponent + "/") {
                prompt += """


                --- \(file.label) (project instructions — follow these) ---
                \(file.text.trimmingCharacters(in: .whitespacesAndNewlines))
                """
            }
        }
        return prompt
    }

    /// Post a notice into the chat the user is looking at.
    func broadcast(_ text: String, error: Bool = false) {
        guard let vm = selected else { banner = text; return }
        vm.note(text, role: error ? .error : .notice)
        log.recordItem(vm.id, kind: error ? "error" : "notice", text: text, toolName: nil,
                       argSummary: nil, output: nil, isError: error)
    }

    public init(config: AppConfig, log: ConversationLog = .shared, systemPrompt: String? = nil,
                queueFile: URL? = nil, skillLocations: SkillLocations = .standard,
                vault: CredentialVault? = nil, memory: HarnessMemory? = nil) {
        self.config = config
        self.log = log
        self.basePrompt = systemPrompt ?? Self.defaultSystemPrompt
        self.skillLocations = skillLocations
        let attachmentsFolder = skillLocations.appSupport.appendingPathComponent("attachments", isDirectory: true)
        self.workFiles = WorkFiles(attachments: attachmentsFolder)
        self.archive = ChatArchive(directory: skillLocations.appSupport.appendingPathComponent("archive", isDirectory: true),
                                   workFiles: WorkFiles(attachments: attachmentsFolder))
        self.vault = vault ?? CredentialVault(directory: skillLocations.appSupport)
        self.queueFile = queueFile ?? Self.defaultQueueFile
        self.memory = memory ?? HarnessMemory(appSupport: skillLocations.appSupport)
        // The user's own browser, when it's installed (the browser_* tools drive it; see `browserBlock`).
        if LudworksBrowser.installedApp != nil { ludworksBrowser = LudworksBrowser() } else { ludworksBrowser = nil }
        self.promptHistory = PromptHistoryStore(
            fileURL: skillLocations.appSupport.appendingPathComponent("prompt-history.json"))
        self.attachments = AttachmentStore(root: attachmentsFolder)
        self.draftsDirectory = skillLocations.appSupport.appendingPathComponent("drafts", isDirectory: true)
        self.goalCheckpoints = GoalCheckpointStore(
            directory: skillLocations.appSupport.appendingPathComponent("goals", isDirectory: true))
        self.gitSync = GitSync(runner: GitSync.processRunner())
        self.phaseRunner = TurnPhaseRunner(
            fileURL: skillLocations.appSupport.appendingPathComponent("eta-cache.json"))
        self.phaseLoopbackCap = nil   // unlimited by default; Settings can cap it at 3
        // Ship-with-the-app skills (godot-debugging, …) refresh on every launch.
        try? SkillBuiltin.install(into: skillLocations.builtinSkills)
        // Harness memory exists from the first launch; scaffold is cheap.
        try? self.memory.setUp()
        reload()
        restoreWaitingSends()
        let steersRestored = restoreWaitingSteers()
        loadGoalCheckpoints()
        refreshDrafts()
        loadQueue()
        // After the queue is read: a chat cut off mid-task says whether the queue picks it back up.
        markInterruptedTurns(steersRestored: steersRestored)
        // Nothing runs yet, so every prompt still "working…" is one the app quit or crashed during.
        promptHistory.settleUnfinished(before: Date())
        flushQueueOnTermination()
        userIsLooking = { [weak self] id in
            guard let self, self.selectedID == id, let app = NSApp else { return false }
            return app.isActive
        }
        // Chats that can't be written, or couldn't be read back, are said out loud.
        log.onWriteError = { [weak self] reason in self?.reportSaveFailure("this conversation", reason) }
        promptHistory.onWriteError = { [weak self] reason in
            Task { @MainActor [weak self] in self?.reportSaveFailure("the prompt history", reason) }
        }
        // So is a goal's progress that couldn't be saved (the Resume Goal banner after a crash depends on it).
        goalCheckpoints.onWriteError = { [weak self] reason in
            Task { @MainActor [weak self] in self?.reportSaveFailure("a goal's progress", reason) }
        }
        if banner == nil, !log.unreadableFiles.isEmpty {
            let count = log.unreadableFiles.count
            banner = "\(count) chat\(count == 1 ? "" : "s") couldn't be read and \(count == 1 ? "isn't" : "aren't") in the sidebar. "
                + "The file\(count == 1 ? " is" : "s are") untouched in \(log.directory.path) (\(log.unreadableFiles.prefix(3).map(\.lastPathComponent).joined(separator: ", "))\(count > 3 ? ", …" : ""))."
        }
        config.onRoutesChanged = { [weak self] in self?.refreshFleet() }
        refreshFleet()
    }

    public var selected: SessionVM? {
        guard let selectedID else { return nil }
        return sessions.first { $0.id == selectedID }
    }

    public var runningSessions: [SessionVM] { sessions.filter(\.running) }

    /// Newest activity first. Assigns only when the order really changes: every view that reads `sessions` (the
    /// sidebar, the toolbar, the menus) redraws on an assignment, and a turn ending in a chat already on top
    /// changes nothing.
    func resortSessions() {
        let sorted = sessions.sorted { $0.updatedAt > $1.updatedAt }
        if !sorted.elementsEqual(sessions, by: ===) { sessions = sorted }
    }

    /// The most steps one run of the engine takes. A chat has no cap unless the user set one: it works until it's
    /// done. A goal has no cap either, but it works in rounds: between two of them its progress is saved (what a
    /// crash or a Stop resumes from) and the goal is put in front of the model again, so a round stays short enough
    /// for that to happen, and the next one follows by itself. The user's cap doesn't make its rounds shorter: that
    /// wouldn't end the goal any sooner, only interrupt it more often.
    /// Taking a picture of a finished goal gets a round's worth of steps too, whatever the cap: a small one could be
    /// used up starting the app, and there would be no picture.
    func stepCap(for vm: SessionVM) -> Int? {
        if vm.goal != nil { return Self.goalRoundSteps }
        if shotRuns[vm.id] != nil { return config.turnStepCap.map { max($0, Self.goalRoundSteps) } }
        return config.turnStepCap
    }
    static let goalRoundSteps = 100

    public static let defaultSystemPrompt = """
    You are a capable coding agent running inside a native macOS app, working in the user's project folder.

    Use the tools to read, write, and search files and to run shell commands. Prefer small, verifiable steps:
    read before you edit, and check your work after you change something.

    Work like a colleague in a chat, not a project manager. Most messages — a question, an opinion, a fix, a \
    small or medium change — get no plan at all: say in a sentence what you're about to do, do it with the \
    tools, and reply in plain prose. Don't open with a plan, a step list or headings, and don't call \
    `todo_write` for them. Use `todo_write` only when the user asks for a plan, or the work is a long job of \
    many distinct steps that will take a while (a feature across many files, a migration, a long \
    investigation). Then keep it short, and keep it up to date as you work: a plan that stands still tells \
    the user nothing.

    Keep the user posted between tool calls with a short line of plain text now and then ("Found it — the \
    cache key ignores the locale. Fixing that now."), not a report. Batch the calls you can: read the files \
    you need together instead of one at a time. Keep the final reply short: what changed, what you checked, \
    what's left.

    \(AppTransport.parallelWork)

    Rules that matter:
    - Never claim a command succeeded unless you ran it and saw the output.
    - Prefer `edit` over `write_file` for changes to an existing file; rewriting a whole file loses work.
    - Paths are resolved against the project folder. Stay inside it unless the user asks otherwise.
    - When you finish, summarize what changed in a few lines. Reference files as `path:line`.
    - When you learn something worth keeping — a fact about the user, a person, \
    a project convention, a decision — save it with `save_memory`. Memory lives with \
    the harness (all chats, all projects), never in the code folder.
    - `list_chats` / `read_chat` let you look at the user's other conversations: \
    when context they already gave elsewhere would answer a question, look instead of asking.
    """

    // MARK: - Project

    /// Additional folders the agent works across, alongside the primary root.
    /// Empty in single-folder sessions.
    @ObservationIgnored private var additionalRoots: [URL] = []

    /// What a project folder contributes, as read from disk.
    struct LoadedProject: Sendable, Equatable {
        let context: ProjectContext
        let plugins: [PluginManifest]
        let errors: [String]

        static func == (a: LoadedProject, b: LoadedProject) -> Bool {
            a.context.root == b.context.root && a.context.additionalRoots == b.context.additionalRoots
                && a.context.instructions == b.context.instructions && a.context.skills == b.context.skills
                && a.plugins == b.plugins && a.errors == b.errors
        }

        nonisolated static func load(_ url: URL, extras: [URL]) -> LoadedProject {
            let plugins = PluginLoader.load(project: url)
            return LoadedProject(context: ProjectContext.load(root: url, additionalRoots: extras),
                                 plugins: plugins.plugins, errors: plugins.errors)
        }
    }

    /// Each project folder (with its extra folders) as last read, so moving between chats of two projects doesn't
    /// read their instructions, skills and plugins again on every click. A cached one is used at once and checked
    /// again in the background.
    @ObservationIgnored private var loadedProjects: [String: LoadedProject] = [:]
    /// Bumped on every adoption, so a background check finishing late can't overwrite a newer project.
    @ObservationIgnored private var adoptionGeneration = 0

    private static func projectKey(_ url: URL, _ extras: [URL]) -> String {
        ([url] + extras).map(\.standardizedFileURL.path).joined(separator: "\n")
    }

    /// Adopt a project folder: reload its plugins, instructions, and skills.
    /// `additional` are extra folders the agent also works in (multi-folder
    /// sessions): their instruction files load too, and their paths become
    /// part of the permission boundary. `fresh` reads everything from disk again (Reload Project Context).
    public func adoptProject(_ url: URL?, additional: [URL] = [], fresh: Bool = false) {
        adoptionGeneration += 1
        guard let url else {
            projectContext = nil
            additionalRoots = []
            plugins = []
            pluginErrors = []
            return
        }
        let extras = additional.filter { $0.standardizedFileURL != url.standardizedFileURL }
        let key = Self.projectKey(url, extras)
        if !fresh, let cached = loadedProjects[key] {
            apply(cached, extras: extras)
            // Check it again off the main thread; a change (an instruction file edited) applies when it's read.
            let generation = adoptionGeneration
            Task { [weak self] in
                let loaded = await Task.detached(priority: .utility) { LoadedProject.load(url, extras: extras) }.value
                guard let self else { return }
                if loaded != self.loadedProjects[key] { self.loadedProjects[key] = loaded }
                guard loaded != cached else { return }
                if generation == self.adoptionGeneration {
                    self.apply(loaded, extras: extras, changed: true)
                } else {
                    // Another project was opened meanwhile, so this one isn't applied, but engines built while the
                    // stale copy was current still carry its instructions; the next adoption of this project finds
                    // the fresh copy cached (equal, so no rebuild then). Let them be made again now.
                    self.engines.removeAll()
                    self.systemPrompts.removeAll()
                }
            }
        } else {
            let loaded = LoadedProject.load(url, extras: extras)
            loadedProjects[key] = loaded
            apply(loaded, extras: extras, changed: fresh)
        }
    }

    /// Make `loaded` the current project's. Engines are made again only when what they were built from changed:
    /// the project's extra folders and plugin tools go into every chat's engine, but a chat's own project
    /// instructions are its own whichever project is open, so moving between projects alone rebuilds nothing.
    private func apply(_ loaded: LoadedProject, extras: [URL], changed: Bool = false) {
        let rebuild = changed || extras != additionalRoots || loaded.plugins != plugins
        additionalRoots = extras
        projectContext = loaded.context
        if plugins != loaded.plugins { plugins = loaded.plugins }
        if pluginErrors != loaded.errors { pluginErrors = loaded.errors }
        if rebuild {
            // Sessions pick the new context up on their next turn.
            engines.removeAll()
            systemPrompts.removeAll()
        }
    }

    /// Re-read instructions, skills, and plugins from disk.
    public func refreshProjectContext() {
        adoptProject(projectContext?.root, additional: additionalRoots, fresh: true)
    }

    // MARK: - Sessions

    @discardableResult
    public func newSession(cwd: String?, preset: PermissionPreset? = nil, select: Bool = true,
                           workFolder: String? = nil) -> SessionVM {
        let id = UUID().uuidString
        let resolved = preset ?? config.asPreset
        let vm = SessionVM(id: id, title: "New chat", cwd: cwd, preset: resolved)
        vm.historyBucket = cwd == nil ? .chat : .code
        if cwd == nil { vm.workFolder = workFolder }
        vm.titleSource = .auto
        sessions.insert(vm, at: 0)
        log.upsert(id: id, cwd: cwd, title: "New chat", preset: resolved.rawValue, scratch: vm.workFolder)
        log.updateMeta(id) { $0.titleSource = TitleSource.auto.rawValue }
        if select { selectedID = id }
        return vm
    }

    public func deleteSession(_ id: String) {
        config.forgetSessionRoute(id)
        let wasAgent = sessions.first { $0.id == id }?.isAgent ?? false
        // A chat without a project takes its own scratch folder with it — unless tasks it queued still work there:
        // then the folder goes when the last of them is done (`releaseBorrowedFolder`).
        if let vm = sessions.first(where: { $0.id == id }), vm.isPlain {
            let own = ChatPrompt.scratchFolder(chatID: id, appSupport: skillLocations.appSupport)
            if !queue.tasks.contains(where: { $0.workFolder == own.path && Self.mayStillRun($0.status) }) {
                try? FileManager.default.removeItem(at: own)
            }
        }
        // What was typed in it goes with it. (A new chat's waits for the next one: that isn't kept with the chat.)
        if boxesInUse[id] != nil { saveBox(for: id) }
        dropBox(id)
        resolveAllGates(for: id, with: false)
        runTasks[id]?.cancel()
        runTasks[id] = nil
        if let vm = sessions.first(where: { $0.id == id }) {
            // The chat lets go of its run now, finished or not: whatever is still unwinding can't write into it, an
            // automation it ran can run again, and a queue task waiting on it goes back in line (see `work`).
            vm.runGeneration &+= 1
            endAutomationRun(vm, outcome: .stopped, status: "stopped", detail: "The chat was deleted.")
            // The run it let go no longer resets the chat on its way out (it isn't the chat's run any more), so the
            // chat stops showing as working here: anything still holding it sees it idle, not running forever.
            vm.running = false
            vm.stopping = false
            vm.activity = nil
            vm.streamingID = nil
        }
        runEnds.removeValue(forKey: id)?.finish()
        forgetWaitingSteers(id)
        forgetSessionState(id)
        config.sessionSkills[id] = nil
        log.delete(id)
        sessions.removeAll { $0.id == id }
        // Its unfinished goal goes with it (a goal stopped by the cancel above sees the chat gone and doesn't re-save).
        goalCheckpoints.remove(id)
        // So do the pictures and clips of its work.
        Task.detached(priority: .utility) { [workFiles] in workFiles.remove(id) }
        // Tasks that used this chat start a fresh one next time.
        queue.detachSession(id)
        if selectedID == id {
            selectedID = sessions.first { $0.isAgent == wasAgent }?.id
            // The next chat may be an archived one whose timeline was released: opened the way a click opens it
            // (a long one off the main thread), and counted among the chats kept in memory.
            if let next = selected {
                hydrateAsync(next)
                noteOpened(next)
            }
        }
    }

    /// Take chats out of the list. (Whoever calls this has let go of what they held.)
    func removeFromList(_ ids: Set<String>) {
        sessions.removeAll { ids.contains($0.id) }
    }

    /// Let go of everything this class holds for a chat that has left the sidebar (deleted or archived): first stop
    /// whatever still runs for it, then drop its entry from every per-chat dictionary and set. A chat's state is
    /// spread over many of them — its engine and transcript, grants, its subagent roster, naming, retries, notices
    /// already given — and deleting chats all day used to leave a little of each behind. A new per-chat dictionary
    /// belongs here too. (What is on disk — the log, a goal checkpoint, a draft — is the caller's to decide.)
    func forgetSessionState(_ id: String) {
        resolveAllGates(for: id, with: false)
        runTasks.removeValue(forKey: id)?.cancel()
        cancelNaming(id)
        namingBackoffUntil[id] = nil
        backgroundPools.removeValue(forKey: id)?.stopAll()
        let stopped = ProcessManager.shared.stopAll(owner: id)
        if stopped > 0 { Log.process.info("chat \(id, privacy: .public) went: stopped \(stopped) of its background process(es)") }
        engines[id] = nil
        engineKeys[id] = nil
        runRoute[id] = nil
        runRouteIDs[id] = nil
        transcripts[id] = nil
        systemPrompts[id] = nil
        chatBoxes[id] = nil
        computerGrants[id] = nil
        deviceGrants[id] = nil
        browserChats[id] = nil
        fileLedgers[id] = nil
        vaultGrants[id] = nil
        steeringInboxes[id] = nil
        shotRuns[id] = nil
        plainGoals[id] = nil
        watches[id] = nil
        missedPictures[id] = nil
        steerSaves[id] = nil
        rosters[id] = nil
        agentQueuedCount[id] = nil
        autoContinuations[id] = nil
        lastReports[id] = nil
        askedAbout[id] = nil
        autoTurns.remove(id)
        askedRuns[id] = nil
        pausedTurns.remove(id)
        gitSyncDeclined.remove(id)
        retryRoute[id] = nil
        failoverNoticed.remove(id)
        chatOnlyNoticed.remove(id)
        agentSkillNudge.remove(id)
        guardianChatRoute[id] = nil
        heldMasks[id] = nil
        returningToBox.remove(id)
        awaitedAnswers[id] = nil
        forgetBox(id)
        recentlyOpened.removeAll { $0 == id }
    }

    // MARK: - Task queue

    /// The queue's home for persistence: one JSON file under the app-support
    /// folder, next to the conversations.
    private static var defaultQueueFile: URL { AppPaths.taskQueueFile }

    public var queueRunningNow: Bool { queueRunning }

    /// Stop was pressed and the in-flight task is still winding down (a tool
    /// finishing, a request being cancelled); it goes back in line when done.
    public var queueStopping: Bool { !queueRunning && queueLoop != nil }

    private func loadQueue() {
        guard let data = try? Data(contentsOf: queueFile) else { return }   // none yet
        let q: TaskQueue
        do {
            q = try JSONDecoder().decode(TaskQueue.self, from: data)
        } catch {
            // Never overwrite a queue we can't read: set the file aside so the
            // tasks can be recovered, and start empty.
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = queueFile.deletingPathExtension().appendingPathExtension("unreadable-\(stamp).json")
            try? FileManager.default.moveItem(at: queueFile, to: aside)
            banner = "The task queue file couldn't be read, so the queue starts empty. The old file was kept as \(aside.lastPathComponent)."
            return
        }
        self.queue = Self.restoringKeptAttachments(q, store: attachments)
        // A restart mid-task can't leave a task "running" in the file: the
        // work in flight is lost, so it goes back in line (in place — it was
        // first in line when it started) and resumes in the same chat.
        for t in q.tasks where t.status == .running {
            queue.markStopped(t.id, note: "Was running when the app quit — back in the queue; it resumes in the same chat.")
        }
    }

    /// How long changes to the queue are gathered before it is written. The queue changes every round of a task
    /// (and on every note), and each write is the whole queue — attachments included — as JSON.
    @ObservationIgnored var queueWriteDelay: TimeInterval = 0.5
    @ObservationIgnored private var queueWriteScheduled = false
    /// Queue writes happen here, in order, off the main thread.
    private nonisolated static let queueIO = DispatchQueue(label: "vision.queue.io", qos: .utility)
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    private func scheduleQueueWrite() {
        guard !queueWriteScheduled else { return }
        queueWriteScheduled = true
        let delay = queueWriteDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            self?.flushQueue()
        }
    }

    /// Write the queue now if a change is waiting; `wait` blocks until it is on disk (quitting, tests).
    public func flushQueue(wait: Bool = false) {
        if queueWriteScheduled {
            // Finished tasks past the newest few hundred move to the history file first (a change of the queue, which
            // this write then carries).
            let retired = retireOldFinishedTasks()
            queueWriteScheduled = false
            // A value: taking it is cheap. Turning it into JSON happens on the writer's queue.
            let snapshot = queue
            let file = queueFile
            let history = queueHistoryFile
            let store = attachments
            Self.queueIO.async { [weak self] in
                if !retired.isEmpty {
                    do {
                        try Self.appendToHistory(Self.keepingAttachments(retired, store: store), file: history)
                    } catch {
                        let reason = error.localizedDescription
                        Task { @MainActor [weak self] in self?.reportSaveFailure("the task queue's history", reason) }
                    }
                }
                do {
                    // Attachments are written as references to their kept copies (`AttachmentStore`), not as base64
                    // in every write of the whole queue.
                    let data = try JSONEncoder().encode(TaskQueue(tasks: Self.keepingAttachments(snapshot.tasks, store: store)))
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try data.write(to: file, options: .atomic)
                } catch {
                    // Non-fatal — the in-memory queue keeps working for this session — but not silent: a queue that
                    // isn't on disk is gone after a restart.
                    let reason = error.localizedDescription
                    Task { @MainActor [weak self] in self?.reportSaveFailure("the task queue", reason) }
                }
            }
        }
        if wait { Self.queueIO.sync {} }
    }

    /// Wait until every queue write handed to the writer is on disk.
    public nonisolated static func waitForQueueWrites() {
        queueIO.sync {}
    }

    /// How many finished (complete or skipped) tasks the queue keeps. Older ones move to the history file beside it,
    /// so a queue that runs for weeks doesn't rewrite (and show) every task it ever finished.
    static let finishedTasksKept = 200

    /// Where finished tasks beyond `finishedTasksKept` go: one JSON task per line, appended.
    private var queueHistoryFile: URL {
        queueFile.deletingPathExtension().appendingPathExtension("history.jsonl")
    }

    /// Take the oldest finished tasks beyond `finishedTasksKept` out of the queue; returns them.
    private func retireOldFinishedTasks() -> [QueueTask] {
        let finished = queue.tasks.filter { $0.status == .complete || $0.status == .skipped }
        guard finished.count > Self.finishedTasksKept else { return [] }
        let retired = finished.sorted { ($0.finishedAt ?? $0.enteredAt) < ($1.finishedAt ?? $1.enteredAt) }
            .prefix(finished.count - Self.finishedTasksKept)
        var trimmed = queue
        for task in retired { trimmed.remove(id: task.id) }
        queue = trimmed
        return Array(retired)
    }

    private nonisolated static func appendToHistory(_ tasks: [QueueTask], file: URL) throws {
        let encoder = JSONEncoder()
        var lines = Data()
        for task in tasks {
            lines.append(try encoder.encode(task))
            lines.append(0x0A)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: lines)
    }

    /// What an attachment kept in `AttachmentStore` is written as in the queue file: this marker, then the kept
    /// file's name (relative to the store, so a moved data folder still finds it). The NULs keep it from ever
    /// matching a real attachment's bytes.
    nonisolated static let keptAttachmentMarker = Data("\u{0}vision-kept-attachment\u{0}".utf8)

    nonisolated static func keptAttachmentName(_ data: Data) -> String? {
        guard data.count < 1024, data.starts(with: keptAttachmentMarker) else { return nil }
        return String(decoding: data.dropFirst(keptAttachmentMarker.count), as: UTF8.self)
    }

    /// The kept names already worked out, by task, position, name and size: hashing every attachment again on each
    /// write of the queue (every round, every note) would be megabytes of SHA-256 for nothing.
    private nonisolated static let keptNames = KeptAttachmentNames()

    private final class KeptAttachmentNames: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String: String] = [:]
        func get(_ key: String) -> String? { lock.withLock { names[key] } }
        func set(_ key: String, _ name: String) { lock.withLock { names[key] = name } }
    }

    private nonisolated static func keptKey(_ task: QueueTask, _ index: Int, _ attachment: MessageAttachment) -> String {
        "\(task.id)/\(index)/\(attachment.name)/\(attachment.data.count)"
    }

    /// The tasks with their attachments as references to kept copies (saved now when not yet kept). An attachment
    /// the disk won't take stays inline.
    nonisolated static func keepingAttachments(_ tasks: [QueueTask], store: AttachmentStore) -> [QueueTask] {
        tasks.map { task in
            guard var list = task.attachments, !list.isEmpty else { return task }
            for index in list.indices where keptAttachmentName(list[index].data) == nil {
                let key = keptKey(task, index, list[index])
                // A name worked out before counts only while its file is still there (a stat, not a hash): the
                // attachments folder cleared while the app runs would otherwise leave the queue pointing at nothing.
                let cached = keptNames.get(key).flatMap { name in
                    FileManager.default.fileExists(atPath: store.root.appendingPathComponent(name).path) ? name : nil
                }
                guard let name = cached ?? store.save(list[index])?.lastPathComponent else { continue }
                keptNames.set(key, name)
                list[index].data = keptAttachmentMarker + Data(name.utf8)
            }
            var kept = task
            kept.attachments = list
            return kept
        }
    }

    /// The queue as read from its file, with each kept attachment's bytes read back in. One whose kept copy is gone
    /// is left out, with a note on its task, rather than sent as a marker.
    static func restoringKeptAttachments(_ queue: TaskQueue, store: AttachmentStore) -> TaskQueue {
        var restored = queue
        for task in queue.tasks {
            guard let list = task.attachments,
                  list.contains(where: { keptAttachmentName($0.data) != nil }) else { continue }
            var kept: [MessageAttachment] = []
            var missing: [String] = []
            for attachment in list {
                guard let name = keptAttachmentName(attachment.data) else {
                    kept.append(attachment)
                    continue
                }
                if let data = try? Data(contentsOf: store.root.appendingPathComponent(name)) {
                    var back = attachment
                    back.data = data
                    keptNames.set(keptKey(task, kept.count, back), name)
                    kept.append(back)
                } else {
                    missing.append(attachment.name)
                }
            }
            var updated = task
            updated.attachments = kept.isEmpty ? nil : kept
            restored[task.id] = updated
            if !missing.isEmpty {
                restored.note(task.id, "Attachment\(missing.count == 1 ? "" : "s") no longer kept, left out: \(missing.joined(separator: ", ")).")
            }
        }
        return restored
    }

    /// The last change to the queue gets to the disk when the app quits.
    private func flushQueueOnTermination() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushQueue(wait: true)
                // What was typed in the last moment, before its autosave.
                self?.saveBoxes()
                AppTransport.waitForDraftWrites()
            }
        }
    }

    /// Something couldn't be saved: say so in the banner, with what and why, instead of letting it show up as
    /// missing work at the next launch. (Repeats of the same failure don't re-raise a banner the user closed
    /// within the last two minutes.)
    func reportSaveFailure(_ what: String, _ reason: String) {
        Log.persistence.error("couldn't save \(what, privacy: .public): \(reason, privacy: .private)")
        let key = what
        if let last = saveFailureReported[key], Date().timeIntervalSince(last) < 120 { return }
        saveFailureReported[key] = Date()
        banner = "\(AppIdentity.name) couldn't save \(what): \(reason) Check that the disk has room and that "
            + "\(skillLocations.appSupport.path) can be written to — until then, new work may not survive a restart."
    }

    // MARK: Queue CRUD

    @discardableResult
    public func queueAdd(_ title: String, details: String = "", atFront: Bool = false,
                         attachments: [MessageAttachment]? = nil) -> QueueTask {
        // The task runs in the project it was queued in, even if the app has
        // moved on to another project by the time its turn comes — or, with
        // no project open, in the scratch folder of the chat without one.
        let cwd = projectContext?.root.path ?? selected?.cwd
        let folder = cwd == nil ? selected.map { scratchFolder(for: $0).path } : nil
        let t = queue.add(title, details: details, atFront: atFront, cwd: cwd, attachments: attachments, workFolder: folder)
        return queue[t.id] ?? t
    }

    public func queueUpdate(id: String, title: String?, details: String?) {
        queue.update(id: id, title: title, details: details)
    }

    public func queueRemove(id: String) {
        // If a session is currently working this task, stop it first. The
        // store marks a running task skipped (keeping its record), so the
        // runner moves on to the next task rather than pausing.
        let sessionID = queueSessions.first(where: { $0.value == id })?.key
        let borrowed = queue.task(id)?.workFolder
        queue.remove(id: id)
        if let sessionID { stopSession(sessionID) }
        releaseBorrowedFolder(borrowed)
    }

    /// A task may still work in its folder: it is waiting, running, or could be resumed.
    static func mayStillRun(_ status: QueueTaskStatus) -> Bool {
        [.queued, .running, .blocked, .failed].contains(status)
    }

    /// The scratch folder a chat without a project lent its queued tasks outlives the chat while one of them may
    /// still work there; once none may, and the chat is gone, the folder goes too. (Only ever a folder under the
    /// app's own Chats folder.)
    func releaseBorrowedFolder(_ path: String?) {
        guard let path else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let chats = skillLocations.appSupport.appendingPathComponent("Chats", isDirectory: true).standardizedFileURL
        guard folder.deletingLastPathComponent().path == chats.path,
              !sessions.contains(where: { $0.id == folder.lastPathComponent }),
              !queue.tasks.contains(where: { $0.workFolder == path && Self.mayStillRun($0.status) }) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Put a blocked, failed or skipped task back in line — at the front, so
    /// it is worked next — keeping its chat so it resumes with its context.
    public func queueRequeue(id: String) {
        guard let t = queue.task(id), t.status != .running, t.status != .queued else { return }
        queue.requeue(id, toFront: true)
    }

    public func queueMove(id: String, by offset: Int) { queue.move(id: id, by: offset) }
    public func queueMove(id: String, before target: String?) { queue.move(id: id, before: target) }
    public func queueMove(id: String, onto target: String) { queue.move(id: id, onto: target) }

    /// Archive a finished task's session so a long queue doesn't pile up in
    /// RAM: persist the (possibly auto-compacted) timeline to disk, then drop
    /// the in-memory model transcript and engine — both of which `turn()` and
    /// `engine(for:)` rebuild on demand. The session stays in the sidebar with
    /// its timeline, so the chat is still openable; if we clear the display
    /// (for non-selected sessions) it re-hydrates from disk on open.
    public func queueEvict(_ sessionID: String, taskID: String?) {
        guard let taskID,
              let task = queue.task(taskID),
              task.status == .complete || task.status == .failed else { return }
        evictIdle(sessionID)
    }

    /// Let an idle chat's memory go: persist the (possibly auto-compacted) timeline, drop the model transcript, the
    /// engine and its system prompt — `turn()` and `engine(for:)` rebuild them from the timeline on the next message
    /// — and, unless the user is looking at it, the displayed timeline too (it is read back from disk when opened).
    /// Finished queue tasks, automation runs and memory pressure all come here. Does nothing to a chat that is
    /// working or waiting on someone. Returns whether it let anything go.
    ///
    /// `persistTimeline: false` skips rewriting the chat's file from its timeline. Memory pressure passes it: an
    /// interactive chat's file already has every row as it happened (the opened-chats limit lets timelines go the
    /// same way), and re-encoding twenty whole chats is the last thing to do while memory is tight.
    @discardableResult
    func evictIdle(_ sessionID: String, persistTimeline: Bool = true) -> Bool {
        guard let vm = sessions.first(where: { $0.id == sessionID }), isIdleForEviction(vm) else { return false }
        // Save the current display timeline (compaction dividers included) so
        // a later re-open / resume starts from the compacted summary. Only a
        // fully loaded timeline may replace what's on disk.
        if persistTimeline, vm.loaded {
            log.resync(sessionID, rows: Self.logRows(for: vm.entries, sessionID: sessionID))
        }
        dropModelState(sessionID)
        Log.session.debug("chat \(sessionID, privacy: .public): idle, transcript and engine let go")
        // Release the display entries too unless the user is looking at it —
        // the next task will select a fresh session, so this rarely fires for
        // the visible one, and it keeps 100 finished chats from holding 100
        // full timelines in memory at once.
        if selectedID != sessionID, vm.loaded, releaseTimeline(vm) {
            vm.contextUsed = nil
        }
        return true
    }

    /// Nothing is using the chat: no turn, no run waiting to start, no question for the user, no background agent,
    /// no queue task, nothing streaming.
    private func isIdleForEviction(_ vm: SessionVM) -> Bool {
        !vm.running && runTasks[vm.id] == nil && queueSessions[vm.id] == nil && vm.pendingGates.isEmpty
            && vm.runningBackgroundJobs.isEmpty && vm.streamingID == nil
    }

    /// The model-facing state of a chat, which the next turn rebuilds from its timeline.
    private func dropModelState(_ sessionID: String) {
        transcripts[sessionID] = nil
        dropEngine(sessionID)
    }

    /// The model transcript held for a chat (tests).
    func transcriptForTesting(_ sessionID: String) -> [LLMMessage]? { transcripts[sessionID] }

    /// The chat's engine and what it was built from; the next turn builds them again exactly as they were.
    private func dropEngine(_ sessionID: String) {
        engines[sessionID] = nil
        engineKeys[sessionID] = nil
        systemPrompts[sessionID] = nil
        chatBoxes[sessionID] = nil
    }

    // MARK: Runner

    /// Start the queue: work tasks one at a time, top to bottom, until none
    /// remain or the user stops it. With `only`, work just that task (Resume
    /// on a blocked/failed task) and stop afterwards. Idempotent: while a run
    /// is going, Resume adds its task to that run and a plain Start widens a
    /// Resume-only run to the whole queue.
    public func startQueue(only taskID: String? = nil) {
        guard config.isConfigured else {
            broadcast("No model is configured — run the setup wizard, then start the queue.", error: true)
            return
        }
        // A plan whose terms allow only interactive use never works unattended.
        if let route = config.interactiveOnlyMain {
            broadcast(Self.interactiveOnlyQueueMessage(route), error: true)
            return
        }
        if queueRunning {
            if let taskID, let t = queue.task(taskID), t.status != .running {
                queue.requeue(taskID, toFront: true)
                if queueOnlyTasks != nil, !(queueOnlyTasks?.contains(taskID) ?? false) {
                    queueOnlyTasks?.append(taskID)
                }
                broadcast("“\(t.title)” is next in line — the queue is already running.")
            } else if taskID == nil, queueOnlyTasks != nil {
                queueOnlyTasks = nil
                config.queuePaused = false
                config.queueResumeOnLaunch = true
                broadcast("The whole queue will run after the current task.")
            }
            return
        }
        if let taskID {
            guard let t = queue.task(taskID), t.status != .running else { return }
            if t.status != .queued { queue.requeue(taskID, toFront: true) }
        } else {
            // A task still winding down from a Stop goes back in line, so a
            // queue that is stopping is not empty.
            guard queue.nextTask != nil || queueStopping else {
                broadcast("The queue is empty — add a task first.")
                return
            }
            config.queuePaused = false
            config.queueResumeOnLaunch = true
        }
        queueRunning = true
        queueOnlyTasks = taskID.map { [$0] }
        queueGeneration += 1
        let generation = queueGeneration
        let previous = queueLoop
        queueLoop = Task { [weak self] in
            // A loop still winding down from a Stop finishes its cleanup first,
            // so two loops never work the queue at once.
            await previous?.value
            await self?.queueRunLoop(generation: generation)
        }
    }

    /// Stop the queue: cancel the in-flight task and return it to the queue.
    /// A deliberate stop is remembered, so a relaunch doesn't auto-resume.
    public func stopQueue() {
        guard queueRunning else { return }
        queueRunning = false
        config.queuePaused = true
        config.queueResumeOnLaunch = false
        if let taskID = queueActiveTaskID,
           let sessionID = queueSessions.first(where: { $0.value == taskID })?.key {
            stopSession(sessionID)
        }
    }

    /// True while the run started as `generation` is still the one in charge.
    private func queueActive(_ generation: Int) -> Bool {
        queueRunning && generation == queueGeneration
    }

    /// The next task this run should work: the head of the queue, or — in a
    /// Resume-only run — the first of its tasks still waiting.
    private func nextQueueTask() -> QueueTask? {
        if let only = queueOnlyTasks {
            return only.lazy.compactMap { self.queue.task($0) }.first { $0.status == .queued }
        }
        return queue.nextTask
    }

    private func queueRunLoop(generation: Int) async {
        // (While this loop exists the Mac stays awake: see `needsToStayAwake`.)
        defer {
            if generation == queueGeneration {
                queueRunning = false
                queueActiveTaskID = nil
                queueOnlyTasks = nil
                queueLoop = nil
                // Ran dry, paused or stopped: nothing to pick up on relaunch.
                config.queueResumeOnLaunch = false
            }
        }
        var erroredInARow = 0
        var first = true
        while queueActive(generation), !Task.isCancelled {
            guard let task = nextQueueTask() else { break }
            // The primary was changed to an interactive-only plan while the queue ran: pause before the next task.
            if let route = config.interactiveOnlyMain {
                config.queuePaused = true
                broadcast(Self.interactiveOnlyQueueMessage(route), error: true)
                return
            }
            let outcome = await work(taskID: task.id, generation: generation, first: first)
            first = false
            switch outcome {
            case .stopped:
                if queueActive(generation) {
                    // Stopped from its chat (or the chat was deleted) rather
                    // than with the queue's Stop: pause the queue the same way.
                    config.queuePaused = true
                    broadcast("Queue paused — “\(task.title)” was stopped and is back in line. Press Start to continue.")
                }
                return
            case .errored:
                erroredInARow += 1
                if erroredInARow >= Self.queueMaxErroredTasks, queueOnlyTasks == nil, queueActive(generation) {
                    config.queuePaused = true
                    broadcast("Queue paused — \(erroredInARow) tasks in a row failed on errors. "
                              + "Check the failed tasks' chats, then press Start to continue.", error: true)
                    return
                }
            case .finished:
                erroredInARow = 0
            }
        }
        if queueOnlyTasks == nil, queueActive(generation), queue.stats().finished {
            let s = queue.stats()
            broadcast("Queue finished: \(s.completed) complete, \(s.failed) failed, \(s.blocked) blocked.")
        }
    }

    private enum WorkOutcome { case finished, errored, stopped }

    /// Something else is using this chat (a turn the user started, a
    /// command): the queue waits rather than run two things in one chat.
    private func isBusy(_ vm: SessionVM) -> Bool {
        vm.running || runTasks[vm.id] != nil
    }

    /// The chat is still in the sidebar (not deleted or archived while something of it was finishing).
    func isLive(_ vm: SessionVM) -> Bool {
        sessions.contains { $0 === vm }
    }

    /// Take the next task and run its unattended goal loop to a conclusion.
    private func work(taskID: String, generation: Int, first: Bool) async -> WorkOutcome {
        // Pick a session: the one this task already used (resume where it
        // stopped, with its context), or a fresh chat in the task's project.
        // The preset follows the app's current setting — an unattended week
        // of work needs the autonomy the user already chose.
        var vm: SessionVM
        while true {
            guard let task = queue.task(taskID), task.status == .queued else { return .finished }
            if let existing = task.sessionID.flatMap({ id in sessions.first(where: { $0.id == id }) }) {
                vm = existing
            } else if task.cwd == nil, let folder = task.workFolder {
                // Queued from a chat without a project: a chat without one, working in that chat's folder.
                vm = newSession(cwd: nil, select: false, workFolder: folder)
                renameSession(vm.id, to: "🚀 \(task.title)", source: .fixed)
                queue.attachSession(taskID, vm.id)
            } else {
                let cwd = task.cwd ?? projectContext?.root.path ?? sessions.first?.cwd
                vm = newSession(cwd: cwd, select: false)
                renameSession(vm.id, to: "🚀 \(task.title)", source: .fixed)
                queue.attachSession(taskID, vm.id)
            }
            // An archived task's compacted timeline lives on disk: a long one is read off the main thread now, before
            // anything is decided (the checks below run after it).
            await hydrateAwaited(vm)
            // The user may be mid-turn in that chat (answering a blocked
            // task): let their turn finish first.
            while isBusy(vm), sessions.contains(where: { $0 === vm }) {
                guard queueActive(generation) else { return .stopped }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard queueActive(generation) else { return .stopped }
            // Deleted while we waited: pick again (a fresh chat this time).
            if sessions.contains(where: { $0 === vm }) { break }
        }
        guard queue.task(taskID)?.status == .queued else { return .finished }

        let sessionID = vm.id
        // Follow the queue: for its first task unless the user is busy in
        // another chat, then only while the user is still on the chat the
        // queue itself last showed — never pull them out of their own work.
        let follow: Bool
        if first {
            follow = !(selected?.running ?? false) || selectedID == sessionID
        } else {
            follow = selectedID == nil
                ? !nothingOpenOnPurpose
                : selectedID == queueFollowedSession && !(selected?.running ?? false)
        }

        queue.start(taskID, sessionID: sessionID)
        queueSessions[sessionID] = taskID
        queueActiveTaskID = taskID
        // An archived task's compacted timeline lives on disk: replay it.
        hydrate(vm)
        let resuming = vm.entries.contains { $0.message?.role == .user }

        let generation = beginRun(vm)
        let end = RunEnd()
        runEnds[sessionID] = end
        let runner = Task { [weak self] in
            defer { end.finish() }
            guard let self else { return }
            await self.runTaskGoal(vm: vm, taskID: taskID, resuming: resuming, generation: generation)
        }
        runTasks[sessionID] = runner
        if follow {
            let previous = selectedID
            selectedID = sessionID
            queueFollowedSession = sessionID
            if let previous, previous != sessionID { releaseArchivedDisplay(previous) }
        }
        // The run finishing — or Force Stop letting it go, when something in it never finishes.
        await end.wait()
        if runEnds[sessionID] === end { runEnds[sessionID] = nil }

        let status = queue.task(taskID)?.status
        finishTaskSession(vm, taskID: taskID, generation: generation)
        // A folder borrowed from a chat that has since been deleted goes once its last task is done.
        if status == .complete { releaseBorrowedFolder(queue.task(taskID)?.workFolder) }
        // Archive finished tasks: the transcript stays on disk (auto-compaction
        // kept it small), the in-memory transcript + engine go — so 100 tasks
        // over a week don't pile up in RAM. Blocked tasks keep their session
        // intact so the model resumes with full context.
        if status == .complete || status == .failed {
            queueEvict(sessionID, taskID: taskID)
        }
        switch status {
        case .running?: return .stopped     // cancelled mid-way; finishTaskSession requeued it
        case .failed?: return .errored
        default: return .finished
        }
    }

    /// Drop the in-memory timeline of a finished (archived) queue chat the
    /// user has moved away from; it re-hydrates from disk when opened.
    private func releaseArchivedDisplay(_ sessionID: String) {
        guard selectedID != sessionID,
              let vm = sessions.first(where: { $0.id == sessionID }), !vm.running,
              let task = queue.tasks.first(where: { $0.sessionID == sessionID }),
              task.status == .complete || task.status == .failed,
              transcripts[sessionID] == nil else { return }
        vm.entries = []
        vm.loaded = false
        vm.contextUsed = nil
        log.release(sessionID)
    }

    // MARK: Keeping the Mac awake

    /// Whether one chat's work should hold off idle sleep (and App Nap): a turn that is working, its subagents, or
    /// background agents it launched. A turn that is only waiting for the user to answer a permission prompt doesn't:
    /// a question nobody answers for hours shouldn't keep the Mac up that long. (Queue tasks and automations stay
    /// covered by their own runs: their prompts are answered for them after a few minutes.)
    nonisolated static func keepsMacAwake(running: Bool, waitingForPermission: Bool, subagentsWorking: Bool,
                                          backgroundJobs: Int) -> Bool {
        (running && (!waitingForPermission || subagentsWorking)) || backgroundJobs > 0
    }

    /// Whether anything should hold off idle sleep right now: a chat's work, the task queue (between its tasks too),
    /// or an automation. Worked out from the state each time, never counted up and down, so nothing missed can keep
    /// the Mac awake for good.
    var needsToStayAwake: Bool {
        if queueLoop != nil || !runningAutomations.isEmpty { return true }
        return sessions.contains { vm in
            Self.keepsMacAwake(running: vm.running, waitingForPermission: !vm.pendingGates.isEmpty,
                               subagentsWorking: !vm.runningAgentRuns.isEmpty,
                               backgroundJobs: vm.runningBackgroundJobs.count)
        }
    }

    /// Holding the "agents are working" activity right now.
    var isKeepingAwake: Bool { awakeActivity != nil }

    /// Begin or end the one activity when `needsToStayAwake` flips. `[.userInitiated, .idleSystemSleepDisabled]`:
    /// the Mac doesn't idle-sleep and App Nap leaves the app alone while agents work, but the display still sleeps (and
    /// closing the lid still sleeps the Mac). Cheap and safe to call from anywhere, any number of times.
    func reconcileKeepAwake() {
        guard watchingAwake else { return }
        let needed = needsToStayAwake
        if needed, awakeActivity == nil {
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Agents are working")
        } else if !needed, let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
    }

    /// Keep the activity in step with the work from now on (once; the app model does this at launch): again whenever
    /// something `needsToStayAwake` reads changes, and every `safetyInterval` seconds whatever happens, in case a
    /// change was missed.
    public func watchKeepAwake(safetyInterval: TimeInterval = 60) {
        guard !watchingAwake else { return }
        watchingAwake = true
        reconcileKeepComputerAwake()
        trackKeepAwake()
        keepAwakeCheck = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(1, safetyInterval) * 1_000_000_000))
                guard let self else { return }
                self.reconcileKeepAwake()
            }
        }
    }

    // MARK: Knowledge packs

    /// Bumped when a pack changes from here (the sheet and the next turn read it again).
    public var knowledgeRevision = 0
    /// Opens the Knowledge Packs sheet (the app model sets it).
    @ObservationIgnored public var openKnowledgePacks: (() -> Void)?

    /// The facts from the user's packs that match this message, put in front of it: the model knows them now,
    /// before any training. Empty when the setting is off, nothing matches, or the message is automatic.
    func knowledgeContext(for vm: SessionVM, text: String) -> String {
        guard config.knowledgeInChats, !text.hasPrefix("(Automatic") else { return "" }
        var blocks: [String] = []
        var budget = 2_400
        for pack in KnowledgePacks.list(roots: config.knowledgeRoots) {
            let facts = pack.facts()
            guard !facts.isEmpty else { continue }
            let block = KnowledgeIndex(facts: facts).factsBlock(String(text.prefix(4_000)), k: 6, packName: pack.name)
            guard !block.isEmpty, block.count <= budget else { continue }
            blocks.append(block)
            budget -= block.count
        }
        guard !blocks.isEmpty else { return "" }
        return Compaction.knowledgeOpener + " — use these where they apply; they take precedence over what you remember]\n"
            + blocks.joined(separator: "\n\n") + Compaction.contextEnd
    }

    /// The pack "Teach This…", `/teach` and the agent add to: the default one, made on first use.
    func defaultKnowledgePack() throws -> KnowledgePack {
        let roots = config.knowledgeRoots
        let name = config.knowledgeDefaultPack.trimmingCharacters(in: .whitespaces).isEmpty ? "My Knowledge" : config.knowledgeDefaultPack
        return try KnowledgePacks.find(name, roots: roots) ?? KnowledgePacks.create(name: name, roots: roots, by: "vision")
    }

    /// The conversation before an answer, as [role, text] pairs (the last few turns, text only), for a behaviour.
    nonisolated static func turnsBefore(answer: String, in transcript: [LLMMessage], keep: Int = 6) -> [[String]]? {
        let target = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = transcript.lastIndex(where: {
            $0.role == .assistant && ($0.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == target
        }) else { return nil }
        let before = transcript[..<index].compactMap { m -> [String]? in
            let text = (m.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            switch m.role {
            case .user where m.imageSource == nil: return ["user", String(text.prefix(6_000))]
            case .assistant where m.toolCalls?.isEmpty ?? true: return ["assistant", String(text.prefix(6_000))]
            default: return nil
            }
        }
        // Start on a user turn, and fold repeats of one role into one turn.
        var turns: [[String]] = []
        for pair in before.suffix(keep) {
            if let last = turns.last, last[0] == pair[0] { turns[turns.count - 1][1] += "\n\n" + pair[1] } else { turns.append(pair) }
        }
        while turns.first?[0] == "assistant" { turns.removeFirst() }
        return turns.isEmpty ? nil : turns
    }

    /// "Teach this answer to my models": the answer, with the conversation it answered, becomes a confirmed behaviour
    /// in the default pack. Returns a note for the chat.
    @discardableResult
    public func teachAnswer(_ answer: String, sessionID: String, note: String? = nil) -> String {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return "" }
        let transcript = transcripts[sessionID] ?? Self.replayMessages(vm.entries)
        guard let turns = Self.turnsBefore(answer: answer, in: transcript) else {
            let text = "Couldn't find the question that answer was for, so nothing was added."
            vm.note(text)
            return text
        }
        do {
            let pack = try defaultKnowledgePack()
            var source: [String: Any] = ["kind": "chat", "ref": sessionID]
            if let model = config.provider(for: vm.id)?.model { source["model"] = model }
            var record: [String: Any] = ["turns": turns, "accepted": answer, "source": source, "weight": 1.5]
            if let note, !note.isEmpty { record["feedback"] = note }
            let added = try pack.addBehaviours([record], by: "vision")
            knowledgeRevision &+= 1
            let text = added.isEmpty
                ? "That answer is already in “\(pack.name)”."
                : "Taught: this answer is now in your “\(pack.name)” knowledge pack (\(pack.summary().behaviours) behaviours). Periscope trains it into your private models; Knowledge Packs (⇧⌘J) shows the pack."
            vm.note(text)
            return text
        } catch {
            let text = "Couldn't add it to your knowledge pack: \(error.localizedDescription)"
            vm.note(text, role: .error)
            return text
        }
    }

    func teachCommand(_ arg: String?, vm: SessionVM) {
        let text = (arg ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            // The chat's model (often a big hosted one) is the teacher: it pulls what is worth keeping out of this
            // conversation and proposes it; the user confirms in the Knowledge Packs sheet.
            let pack = config.knowledgeDefaultPack
            let prompt = """
            (Automatic — from the user's /teach.) Go back over this conversation and pick out what the user's private models should permanently know or do: (1) facts that came up — especially ones you or the model got wrong and the user corrected, project specifics, names and APIs exactly as written; (2) answers the user accepted that show how they want things done. Add them with knowledge_add to the pack “\(pack)”: facts as atomic statements; each accepted answer as a behaviour with its question. Leave confirmed=false unless the user explicitly stated the item. Then list what you added in a few lines and tell the user to confirm them in Knowledge Packs (⇧⌘J).
            """
            runTasks[vm.id] = Task { await runTurn(vm, text: "/teach", modelText: prompt) }
            return
        }
        do {
            let pack = try defaultKnowledgePack()
            var source: [String: Any] = ["kind": "chat", "ref": vm.id]
            if let model = config.provider(for: vm.id)?.model { source["model"] = model }
            let stored = try pack.addFacts([["statement": text, "source": source]], by: "user")
            knowledgeRevision &+= 1
            vm.note("Taught: “\(stored.first?["statement"] as? String ?? text)” is now a confirmed fact in “\(pack.name)”. Chats use it from the next message; Periscope can train it into a model.")
        } catch {
            vm.note("Couldn't add it: \(error.localizedDescription)", role: .error)
        }
    }

    func packsCommand(_ arg: String?, vm: SessionVM) {
        let raw = (arg ?? "").trimmingCharacters(in: .whitespaces)
        let word = raw.split(separator: " ", maxSplits: 1).first.map { $0.lowercased() } ?? ""
        let rest = raw.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        let roots = config.knowledgeRoots
        switch word {
        case "new", "create":
            guard !rest.isEmpty else { vm.note("Usage: `/packs new <name>`"); return }
            do {
                let pack = try KnowledgePacks.create(name: rest, roots: roots, by: "vision")
                config.knowledgeDefaultPack = pack.name
                knowledgeRevision &+= 1
                vm.note("Made the knowledge pack “\(pack.name)” (\(pack.url.path)); /teach and “Teach This Answer” add to it now.")
            } catch {
                vm.note("Couldn't make it: \(error.localizedDescription)", role: .error)
            }
        case "use", "default":
            guard let pack = KnowledgePacks.find(rest, roots: roots) else {
                vm.note("There's no pack named “\(rest)”. `/packs` lists them; `/packs new <name>` makes one.")
                return
            }
            config.knowledgeDefaultPack = pack.name
            vm.note("/teach and “Teach This Answer” now add to “\(pack.name)”.")
        case "show", "open":
            openKnowledgePacks?()
        default:
            let packs = KnowledgePacks.list(roots: roots)
            if packs.isEmpty {
                vm.note("No knowledge packs yet (\(roots.first?.path ?? "~/KnowledgePacks")). `/teach <fact>` or a reply's “Teach This Answer to My Models” starts “\(config.knowledgeDefaultPack)”.")
            } else {
                let lines = packs.map { p -> String in
                    let s = p.summary()
                    let mark = p.name == config.knowledgeDefaultPack ? " ← default" : ""
                    return "- **\(s.name)**: \(s.confirmedFacts) facts\(s.proposedFacts > 0 ? " (+\(s.proposedFacts) to confirm)" : ""), \(s.behaviours) behaviours\(mark)"
                }
                vm.note("Your knowledge packs (\(roots.first?.path ?? "")):\n" + lines.joined(separator: "\n") + "\nKnowledge Packs (⇧⌘J) to confirm proposed facts; `/packs use <name>` to choose the default.")
            }
            if word.isEmpty, !packs.isEmpty { openKnowledgePacks?() }
        }
    }

    // MARK: Periscope capture

    @ObservationIgnored private var periscopeCaptures: [String: PeriscopeChatCapture] = [:]

    /// Where captures are written: the setting's folder, or the default one inside Vision's data folder (where
    /// Periscope looks).
    var periscopeFolder: URL {
        let custom = config.periscopeFolder.trimmingCharacters(in: .whitespaces)
        return custom.isEmpty ? PeriscopeCapture.defaultFolder
            : URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
    }

    func periscopeCapture(for vm: SessionVM) -> PeriscopeChatCapture {
        let folder = periscopeFolder
        if let existing = periscopeCaptures[vm.id], existing.file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL {
            return existing
        }
        let capture = PeriscopeChatCapture(chatID: vm.id, folder: folder)
        periscopeCaptures[vm.id] = capture
        return capture
    }

    /// Whether this chat's turns are recorded for Periscope: the setting is on and the chat runs on an open model.
    func periscopeRecords(_ vm: SessionVM, profile: ProviderProfile?) -> Bool {
        guard config.periscopeCapture, let profile else { return false }
        return PeriscopeCapture.isOpenModel(model: profile.model, privateRoute: profile.isPrivateRoute)
    }

    /// A turn ended: record it for Periscope (unjudged until the person reacts).
    func periscopeRecord(_ vm: SessionVM, profile: ProviderProfile, result: RunResult) {
        // (A turn that only photographs finished work is no example of anything to learn.)
        guard shotRuns[vm.id] == nil, periscopeRecords(vm, profile: profile) else { return }
        let capture = periscopeCapture(for: vm)
        let title = vm.title, model = profile.model, route = profile.displayName
        let transcript = result.messages, answer = result.finalText
        capture.queue.async { capture.record(title: title, model: model, route: route, transcript: transcript, response: answer) }
    }

    /// The person wrote again: their words judge the last answer (accepted, corrected, or moved on).
    func periscopeHeard(_ text: String, vm: SessionVM) {
        guard config.periscopeCapture else { return }
        let capture = periscopeCapture(for: vm)
        capture.queue.async { capture.heard(text) }
    }

    /// The person marked an answer themselves (the reply's menu, `/periscope accept|reject`).
    public func periscopeMark(_ verdict: PeriscopeVerdict, note: String? = nil, response: String? = nil, sessionID: String) {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return }
        // An answer the person says was right is something worth keeping: into the default pack as a behaviour.
        if verdict == .accepted, config.knowledgeFromAccepts,
           let answer = response ?? (transcripts[sessionID] ?? []).last(where: { $0.role == .assistant && !($0.content ?? "").isEmpty })?.content {
            teachAnswer(answer, sessionID: sessionID, note: note)
        }
        let capture = periscopeCapture(for: vm)
        capture.queue.async { [weak vm] in
            let marked = capture.mark(verdict, note: note, response: response)
            Task { @MainActor in
                vm?.note(marked ? "Periscope: marked as \(verdict == .accepted ? "right" : "wrong")\(note.map { " — “\($0)”" } ?? "")."
                         : "Periscope has no recorded answer in this chat to mark yet (turn capture on with `/periscope on`).")
            }
        }
    }

    func periscopeGoalCompleted(_ vm: SessionVM) {
        guard config.periscopeCapture, let capture = periscopeCaptures[vm.id] else { return }
        capture.queue.async { capture.goalCompleted() }
    }

    func periscopeCommand(_ arg: String?, vm: SessionVM) {
        let raw = (arg ?? "").trimmingCharacters(in: .whitespaces)
        let word = raw.split(separator: " ", maxSplits: 1).first.map { $0.lowercased() } ?? ""
        let rest = raw.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init)
        switch word {
        case "on", "true", "start":
            config.periscopeCapture = true
            let open = periscopeRecords(vm, profile: config.provider(for: vm.id))
            vm.note("Periscope capture is on: chats with open models are recorded to \(periscopeFolder.path), with the point you accept or correct each answer. Open Periscope ▸ Strands to learn from them."
                    + (open ? "" : " (This chat's model isn't an open one, so this chat isn't recorded.)"))
        case "off", "false", "stop":
            config.periscopeCapture = false
            vm.note("Periscope capture is off. What was recorded stays in \(periscopeFolder.path).")
        case "accept", "right", "good", "yes", "+":
            periscopeMark(.accepted, note: rest, sessionID: vm.id)
        case "reject", "wrong", "bad", "no", "-":
            periscopeMark(.corrected, note: rest, sessionID: vm.id)
        case "folder":
            if let rest, !rest.isEmpty {
                config.periscopeFolder = rest
                vm.note("Periscope captures now go to \(periscopeFolder.path). Add it in Periscope ▸ Strands if it isn't one Periscope already scans.")
            } else {
                vm.note("Periscope captures go to \(periscopeFolder.path).")
            }
        case "export", "show", "reveal":
            let capture = periscopeCapture(for: vm)
            let file = capture.file
            capture.queue.async { [weak vm] in
                let count = capture.episodes.count
                Task { @MainActor in
                    if FileManager.default.fileExists(atPath: file.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                        vm?.note("This chat's Periscope capture: \(file.path) (\(count) turn\(count == 1 ? "" : "s")). Periscope ▸ Strands lists it.")
                    } else {
                        vm?.note("Nothing recorded in this chat yet. With `/periscope on`, turns answered by an open model are recorded.")
                    }
                }
            }
        case "":
            let route = config.provider(for: vm.id)
            let open = periscopeRecords(vm, profile: route) || (!config.periscopeCapture && PeriscopeCapture.isOpenModel(model: route?.model ?? "", privateRoute: route?.isPrivateRoute ?? false))
            vm.note(config.periscopeCapture
                    ? "Periscope capture is on (\(periscopeFolder.path))\(open ? "" : "; this chat's model isn't an open one, so it isn't recorded"). `/periscope accept` or `/periscope reject <why>` marks the last answer; `/periscope off` stops."
                    : "Periscope capture is off. `/periscope on` records chats with open models — each answer and whether you accepted it — for Periscope to learn weights from.")
        default:
            vm.note("Usage: `/periscope on|off|accept [note]|reject [why]|export|folder <path>`")
        }
    }

    // MARK: Keep computer awake (the setting)

    /// The hold "Keep computer awake" takes, separate from the agents-are-working one: it stays for as long as the
    /// setting is on, work or no work.
    @ObservationIgnored private var manualAwakeActivity: NSObjectProtocol?
    /// The display option the current hold was taken with (a change takes a new one).
    @ObservationIgnored private var manualAwakeKeepsDisplay = false

    /// What the setting holds: system idle sleep off, and the display's too when asked. App Nap and sudden termination
    /// stay off while it's held, so a long unattended run isn't throttled.
    nonisolated static func keepAwakeOptions(display: Bool) -> ProcessInfo.ActivityOptions {
        var options: ProcessInfo.ActivityOptions = [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled]
        if display { options.insert(.idleDisplaySleepDisabled) }
        return options
    }

    /// Whether the setting's hold is in force right now.
    var isHoldingComputerAwake: Bool { manualAwakeActivity != nil }

    /// Take or release the setting's hold to match `config.keepComputerAwake` (and `keepDisplayAwake`). Cheap; call
    /// it whenever either changes, and at launch.
    public func reconcileKeepComputerAwake() {
        let wanted = config.keepComputerAwake
        let display = config.keepDisplayAwake
        if let activity = manualAwakeActivity, !wanted || display != manualAwakeKeepsDisplay {
            ProcessInfo.processInfo.endActivity(activity)
            manualAwakeActivity = nil
        }
        guard wanted, manualAwakeActivity == nil else { return }
        manualAwakeActivity = ProcessInfo.processInfo.beginActivity(
            options: Self.keepAwakeOptions(display: display),
            reason: display ? "Keep computer awake (display on)" : "Keep computer awake")
        manualAwakeKeepsDisplay = display
    }

    /// Turn "Keep computer awake" on or off (the toolbar's cup, Settings, `/awake`).
    public func setKeepComputerAwake(_ on: Bool, display: Bool? = nil) {
        config.keepComputerAwake = on
        if let display { config.keepDisplayAwake = display }
        reconcileKeepComputerAwake()
    }

    /// Stop following the work and let the Mac sleep (tests).
    func stopWatchingKeepAwake() {
        watchingAwake = false
        keepAwakeCheck?.cancel()
        keepAwakeCheck = nil
        if let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
        if let activity = manualAwakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            manualAwakeActivity = nil
        }
    }

    private func trackKeepAwake() {
        guard watchingAwake else { return }
        _ = withObservationTracking { needsToStayAwake } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackKeepAwake() }
        }
        reconcileKeepAwake()
    }

    // MARK: Runs

    /// A chat starts working (a turn, a queue task, an automation, `/compact`): it shows as running, a naming request
    /// already talking to the model stops, and the run gets a token of its own. Whatever ends a run checks that token
    /// first (`isCurrentRun`), so a run Force Stop let go of — stuck somewhere, finishing much later — can't clear the
    /// state of the run that came after it, or write its results into it. A `turn` is also marked in the chat's file
    /// until it ends, so a quit or crash in the middle is noticed at the next launch; work that isn't one (`/compact`)
    /// says nothing about how the chat's own work goes on, so a pause stays one and an offer stays open. An `automatic`
    /// turn is the chat carrying on by itself, which nobody asked for.
    @discardableResult
    private func beginRun(_ vm: SessionVM, turn: Bool = true, automatic: Bool = false) -> Int {
        vm.running = true
        vm.stopping = false
        vm.runGeneration &+= 1
        if turn { pausedTurns.remove(vm.id) }
        if automatic {
            autoTurns.insert(vm.id)
        } else {
            autoTurns.remove(vm.id)
        }
        if turn, !automatic {
            // (Not for a chat deleted before its run got going: nothing is kept for one that is gone.)
            if isLive(vm) { askedRuns[vm.id] = vm.runGeneration }
            // The chat is on to something else: an offer to picture the last result has passed. (Not when the chat only
            // carries on by itself: nobody has answered the offer then, and it is there again afterwards.)
            vm.screenshotOffer = nil
        }
        dropStaleShotRun(vm)
        // A new run starts with no route of its own remembered: whatever an earlier run recorded is not this
        // run's (and a run that was let go of can't plant one — see `runRoute`).
        runRoute[vm.id] = nil
        if let routeID = config.storedRoute(for: vm.id)?.routeID {
            runRouteIDs[vm.id] = (vm.runGeneration, routeID)
        } else {
            runRouteIDs[vm.id] = nil
        }
        cancelNaming(vm.id, onlyIfAsking: true)
        if turn { log.updateMeta(vm.id) { $0.turnStartedAt = .now } }
        reconcileKeepAwake()
        return vm.runGeneration
    }

    /// Remember the route a run is on, for as long as the run lasts (see `runRoute`) — only while this run is
    /// still the chat's own, so one that was let go of can't plant its route into a newer run's slot.
    private func noteRunRoute(_ vm: SessionVM, _ generation: Int, _ profile: ProviderProfile) {
        guard isCurrentRun(vm, generation) else { return }
        runRoute[vm.id] = (generation, profile)
    }

    /// Whether the run that got `generation` is still the chat's own.
    func isCurrentRun(_ vm: SessionVM, _ generation: Int) -> Bool {
        vm.runGeneration == generation
    }

    /// Whether the run that got `generation` is the last one somebody asked for: since then the chat has at most
    /// carried on by itself.
    func isLastAskedRun(_ vm: SessionVM, _ generation: Int) -> Bool {
        askedRuns[vm.id] == generation
    }

    /// The live state every kind of run leaves behind, reset.
    private func endRun(_ vm: SessionVM) {
        vm.running = false
        vm.stopping = false
        vm.goal = nil
        vm.activity = nil
        vm.retry = nil
        vm.clearReasoning()
        vm.endStreaming()
        autoTurns.remove(vm.id)
        runTasks[vm.id] = nil
        runRoute[vm.id] = nil
        runRouteIDs[vm.id] = nil
        retryRoute[vm.id] = nil
        if log.session(vm.id)?.turnStartedAt != nil { log.updateMeta(vm.id) { $0.turnStartedAt = nil } }
        reconcileKeepAwake()
    }

    /// Post-goal cleanup: reset the session's live state and, if the task was
    /// cancelled mid-way, put it back in the queue exactly once. `taskID` is
    /// nil when the session wasn't working a queue task (an automation chat).
    /// A run Force Stop already let go of only settles its task: the chat was reset then, and may be working again.
    private func finishTaskSession(_ vm: SessionVM, taskID: String?, generation: Int) {
        if isCurrentRun(vm, generation) {
            endRun(vm)
            // The task is over: nothing it started in the background keeps going, servers included, or starts it again.
            if isLive(vm) { pausedTurns.insert(vm.id) }
            backgroundPools[vm.id]?.stopAll()
            ProcessManager.shared.stopAll(owner: vm.id)
            log.touch(vm.id)
            vm.updatedAt = .now
            resortSessions()
        }
        queueSessions[vm.id] = nil
        if let taskID, queueActiveTaskID == taskID { queueActiveTaskID = nil }
        if let taskID, queue.task(taskID)?.status == .running {
            queue.markStopped(taskID)
        }
        // The chat was deleted mid-run: the task starts a fresh one next time.
        if !sessions.contains(where: { $0 === vm }) { queue.detachSession(vm.id) }
    }

    /// Runs the unattended goal loop for a queue task and records the outcome.
    private func runTaskGoal(vm: SessionVM, taskID: String, resuming: Bool, generation: Int) async {
        guard let task = queue.task(taskID) else { return }
        // Queue tasks run the same phases as an interactive turn: the task
        // text is the prompt (unless this is a resume, which keeps its turn).
        if !resuming {
            await phasesBegin(vm, prompt: task.goalText)
            vm.promptHistory.append(.init(text: task.title, turnID: vm.turnPhase?.turnID))
            // The durable ledger: an unattended task is a prompt like any other.
            promptHistory.add(.init(chatID: vm.id, chatTitle: vm.title,
                                    mode: promptMode(for: vm), text: task.goalText,
                                    turnID: vm.turnPhase?.turnID,
                                    attachments: (task.attachments ?? []).map { $0.name },
                                    attachmentFiles: await keepOffMain(task.attachments ?? [])))
            // A queue task is planned work: it gets the plan card.
            markPlanned(vm, longRunning: true)
        }
        do {
            let outcome = try await goalLoop(vm, generation: generation, goal: task.goalText, auto: true,
                                             resuming: resuming, attachments: task.attachments ?? [])
            // Deleted (skipped) while the last round finished: keep that verdict. Let go by Force Stop or deleting
            // the chat: the task may already be running again in a newer run, whose verdict this isn't.
            guard isCurrentRun(vm, generation), queue.task(taskID)?.status == .running else { return }
            switch outcome {
            case .complete:
                phasesAbandon(vm, reason: "The task completed.", completed: true)
                queue.finish(taskID, status: .complete, sessionID: vm.id)
            case .blocked(let why):
                phasesAbandon(vm, reason: "Paused — the agent needs you: \(why)", completed: false)
                queue.finish(taskID, status: .blocked, reason: why, sessionID: vm.id)
            case .stopped:
                return  // cancelled; finishTaskSession puts it back in the queue
            }
            settle(taskID: taskID, sessionID: vm.id)
        } catch {
            // Stopped by the user (or the chat was deleted): nothing to record.
            if error is CancellationError || Task.isCancelled { return }
            guard isCurrentRun(vm, generation), queue.task(taskID)?.status == .running else { return }
            let why = Self.describe(error)
            phasesAbandon(vm, reason: why, completed: false)
            queue.finish(taskID, status: .failed, reason: why, sessionID: vm.id)
            vm.note(why, role: .error)
            log.recordItem(vm.id, kind: "error", text: why, toolName: nil, argSummary: nil, output: nil, isError: true)
            noteUnseenError(vm)
            settle(taskID: taskID, sessionID: vm.id)
        }
    }

    private func settle(taskID: String, sessionID: String) {
        guard let task = queue.task(taskID) else { return }
        switch task.status {
        case .complete, .blocked, .failed, .skipped:
            break
        default:
            return
        }
        if let vm = sessions.first(where: { $0.id == sessionID }) {
            let text: String?
            switch task.status {
            case .complete:
                let d = task.duration?.formattedDuration ?? "?"
                let rate = task.avgTokensPerSecond.map { "\(Int($0.rounded())) tokens/s avg" } ?? ""
                text = "✅ Task complete — \(task.rounds) round\(task.rounds == 1 ? "" : "s"), \(d)\(rate.isEmpty ? "" : " · \(rate)")."
            case .blocked:
                text = "⏸ Task blocked — the queue moved on. Answer here, then press Resume on the task (Task Queue panel) to pick it back up."
            case .failed:
                text = "Task failed. Fix what's needed in this chat, then press Resume on the task (Task Queue panel) to retry it."
            default:
                text = nil
            }
            if let text {
                vm.note(text, role: task.status == .failed ? .error : .notice)
                log.recordItem(vm.id, kind: task.status == .failed ? "error" : "notice", text: text,
                               toolName: nil, argSummary: nil, output: nil, isError: task.status == .failed)
            }
        }
    }

    /// The user renamed a chat: the title is theirs, and the harness never changes it again.
    public func renameSession(_ id: String, to title: String) {
        renameSession(id, to: title, source: .user)
    }

    /// Rename a chat, noting where the title came from (kept with the chat). Only an `.auto` title is ever changed
    /// by the harness afterwards; a user's or a `.fixed` one stays.
    public func renameSession(_ id: String, to title: String, source: TitleSource) {
        guard let vm = sessions.first(where: { $0.id == id }) else { return }
        vm.title = title
        vm.titleSource = source
        log.updateMeta(id) {
            $0.title = title
            $0.titleSource = source.rawValue
            $0.updatedAt = .now
        }
        promptHistory.retitle(chatID: id, title: title)
    }

    /// Which history a chat files under (chat mode vs code mode). Persists.
    public func setBucket(_ bucket: SessionVM.HistoryBucket, of vm: SessionVM) {
        vm.historyBucket = bucket
        log.updateMeta(vm.id) { $0.bucket = bucket.rawValue }
    }

    public func reload() {
        let stored = log.list().compactMap { row -> SessionVM? in
            guard !sessions.contains(where: { $0.id == row.id }) else { return nil }
            let cwd = (row.cwd?.isEmpty ?? true) ? nil : row.cwd
            let vm = SessionVM(id: row.id, title: row.title, cwd: cwd,
                               preset: PermissionPreset(rawValue: row.preset ?? "") ?? .workspaceWrite)
            if cwd == nil { vm.workFolder = row.scratch }
            vm.updatedAt = row.updatedAt
            vm.startedAt = TranscriptStamp.known(row.startedAt)
            vm.loaded = false
            vm.additionalFolders = row.additionalFolders ?? []
            vm.worktree = row.worktree
            vm.isAgent = row.kind == "agent"
            vm.person = row.person
            vm.guardianChatID = row.guardianChatID
            vm.titleSource = row.titleSource.flatMap(TitleSource.init(rawValue:))
            vm.titleCheckedAt = row.titleCheckedAt
            if let bucket = row.bucket {
                vm.historyBucket = bucket == "code" ? .code : .chat
            } else {
                // Older files: project work was code, the rest chat.
                vm.historyBucket = cwd == nil ? .chat : .code
            }
            return vm
        }
        sessions = stored + sessions
        resortSessions()
        if selectedID == nil { selectedID = sessions.first(where: { !$0.isAgent })?.id }
        // A long chat is read off the main thread, so launch (often a relaunch after a crash) doesn't wait on it.
        if let selected { hydrateAsync(selected) }
    }

    /// Replay a stored transcript into a session's timeline. Called lazily, so
    /// a long session list stays cheap to open.
    public func hydrate(_ vm: SessionVM) {
        if !vm.loaded {
            finishLoading(vm, replayed: Self.replayEntries(log.loadItems(vm.id)))
        }
        // A hydrated (or evicted) session has no live transcript; rebuild it
        // so a follow-up turn keeps the conversation rather than starting over.
        if transcripts[vm.id] == nil, !vm.entries.isEmpty {
            transcripts[vm.id] = Self.replayMessages(vm.entries)
        }
    }

    /// Chats being read in the background right now, and the reads (see `hydrateAsync`, `hydrateAwaited`).
    @ObservationIgnored private var hydrating: [String: Task<Void, Never>] = [:]
    /// A chat file at least this big is read off the main thread; a smaller one is read at once (a few
    /// milliseconds), so the transcript is there in the same frame as the click.
    static let backgroundReadThreshold = 192 * 1024

    /// `hydrate`, for a chat the user just opened: a long chat's file is read, decoded and replayed off the main
    /// thread, and its timeline arrives in one change when ready, so the click (and the other chats streaming)
    /// never waits on it. Anything that needs the timeline at once and can wait for it — a turn, a queue task,
    /// compaction — awaits `hydrateAwaited`; the rest still call `hydrate`, and a background read that finds the chat
    /// already loaded just steps aside.
    public func hydrateAsync(_ vm: SessionVM) {
        guard !vm.loaded, hydrating[vm.id] == nil else {
            if vm.loaded { hydrate(vm) }
            return
        }
        let id = vm.id
        let file = log.storedFile(id)
        guard log.itemsInMemory(id) == nil, file.size >= Self.backgroundReadThreshold else {
            hydrate(vm)
            return
        }
        hydrating[id] = Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { () -> (rows: [LogItemRow], entries: [ChatEntry], transcript: [LLMMessage])? in
                guard let rows = ConversationLog.readRows(at: file.url, sessionID: id) else { return nil }
                let entries = AppTransport.replayEntries(rows)
                return (rows, entries, AppTransport.replayMessages(entries))
            }.value
            guard let self else { return }
            self.hydrating[id] = nil
            // Loaded meanwhile (a message sent, a queue task), or deleted: nothing to do.
            guard !vm.loaded, self.sessions.contains(where: { $0 === vm }) else { return }
            guard let read, self.log.itemsInMemory(id) == nil else {
                // Unreadable here, or rows were recorded while it was read: the ordinary way sorts it out.
                self.hydrate(vm)
                return
            }
            self.log.adoptRead(id, read.rows)
            let hadAdded = !vm.entries.isEmpty
            self.finishLoading(vm, replayed: read.entries)
            if self.transcripts[id] == nil, !vm.entries.isEmpty {
                self.transcripts[id] = hadAdded ? Self.replayMessages(vm.entries) : read.transcript
            }
        }
    }

    /// `hydrate` for a caller that can wait: a long chat's file is read, decoded and replayed off the main thread
    /// the way `hydrateAsync` does it (joining a read already under way), so the other chats keep streaming while a
    /// released chat comes back. When it returns the chat is loaded, as after `hydrate`.
    func hydrateAwaited(_ vm: SessionVM) async {
        if !vm.loaded {
            hydrateAsync(vm)
            if let read = hydrating[vm.id] { await read.value }
        }
        // Loaded by now, or the background read stepped aside (unreadable, deleted): this finishes either way, and
        // rebuilds the model's transcript when it is missing.
        if sessions.contains(where: { $0 === vm }) { hydrate(vm) }
    }

    // MARK: Keeping memory in check

    /// Chats the user opened, most recent first, whose timelines are in memory because of it.
    @ObservationIgnored private var recentlyOpened: [String] = []
    /// How many opened chats keep their timelines in memory. Clicking through fifty long chats used to keep all
    /// fifty — every tool output twice (the transcript and the log) — for the life of the app.
    static let openedChatsKept = 8

    /// The user opened `vm`: it stays in memory, and the timeline of a chat opened long ago that nothing needs any
    /// more is let go (it is read back from disk if opened again).
    public func noteOpened(_ vm: SessionVM) {
        // Opened: its error has been seen.
        if vm.unseenError { vm.unseenError = false }
        recentlyOpened.removeAll { $0 == vm.id }
        recentlyOpened.insert(vm.id, at: 0)
        guard recentlyOpened.count > Self.openedChatsKept else { return }
        var kept = Array(recentlyOpened.prefix(Self.openedChatsKept))
        for id in recentlyOpened.dropFirst(Self.openedChatsKept) {
            guard let old = sessions.first(where: { $0.id == id }) else { continue }
            // Nothing in memory (and none on its way): nothing to let go, and nothing to keep track of.
            if !old.loaded, hydrating[id] == nil { continue }
            // One that can't go yet (working, waiting on the user) is tried again next time.
            if !releaseTimeline(old) { kept.append(id) }
        }
        recentlyOpened = kept
    }

    /// Let a chat's displayed timeline go, if nothing needs it: not open, not working, not waiting on anyone, and no
    /// message still waiting for the agent to read it. Its engine goes with it (the next turn builds it again as it
    /// was). The model's transcript stays: rebuilt from the timeline it would keep only a line per tool call and none
    /// of the pictures, and with a dozen chats open the user clicks past one and back all day — the agent mustn't
    /// forget what it read each time. (It is bounded by the context window; memory pressure, a finished queue task
    /// and an automation run's end let it go too, see `evictIdle`.) Pictures a tool captured are let go (they are
    /// previews; a chat reopened from disk never had them either), and the shield's chips are kept aside by their
    /// answer's place in the timeline and put back when it loads (see `heldMasks`). Returns whether it went.
    @discardableResult
    func releaseTimeline(_ vm: SessionVM) -> Bool {
        guard vm.loaded, vm.id != selectedID, isIdleForEviction(vm),
              !vm.entries.contains(where: { $0.message?.steer == .waiting })
        else { return false }
        if !vm.masked.isEmpty {
            let kept = Self.masksByAnswer(vm.masked, in: vm.entries)
            heldMasks[vm.id, default: [:]].merge(kept) { _, new in new }
            vm.masked = [:]
        }
        log.release(vm.id)
        vm.entries = []
        vm.loaded = false
        dropEngine(vm.id)
        return true
    }

    /// Per chat whose timeline was let go: what the shield masked, by the answer's place among the chat's answers
    /// (entry ids are made afresh when a timeline is read back, places are not). Counts only, never values.
    @ObservationIgnored private var heldMasks: [String: [Int: ShieldReport]] = [:]

    /// `masked` (by entry id) as places among the timeline's answers.
    static func masksByAnswer(_ masked: [String: ShieldReport], in entries: [ChatEntry]) -> [Int: ShieldReport] {
        var out: [Int: ShieldReport] = [:]
        var answer = 0
        for entry in entries where entry.message?.role == .assistant {
            if let report = masked[entry.id] { out[answer] = report }
            answer += 1
        }
        return out
    }

    /// Places among the timeline's answers back to entry ids (the inverse of `masksByAnswer`).
    static func masksByEntry(_ held: [Int: ShieldReport], in entries: [ChatEntry]) -> [String: ShieldReport] {
        var out: [String: ShieldReport] = [:]
        var answer = 0
        for entry in entries where entry.message?.role == .assistant {
            if let report = held[answer] { out[entry.id] = report }
            answer += 1
        }
        return out
    }

    /// Put a replayed timeline in place: as one change, then anything added while the chat was unloaded (a notice)
    /// after it.
    private func finishLoading(_ vm: SessionVM, replayed: [ChatEntry]) {
        let added = vm.entries
        if !replayed.isEmpty {
            // Built aside and set in one change: appending row by row rewrote the observed list (and told every view
            // watching it) once per row of a long chat.
            vm.entries = replayed
            // (Opening a chat is not activity: it keeps its date, and its place in the list.)
            vm.rebuildFileEdits()
            showKeptAttachments(in: vm)
            // The to-do list as it was left. It is still the latest turn's when nothing was asked after it.
            if let place = replayed.lastIndex(where: { $0.todos != nil }), let items = replayed[place].todos {
                let asked = replayed[place...].first { $0.message.map(Self.asksSomethingNew) ?? false }?.at
                var worked = false
                if let asked, let edit = vm.fileEdits.last { worked = edit.at >= asked }
                vm.restorePlan(items, askedSince: asked != nil, workedSince: worked)
            }
            if !added.isEmpty { vm.entries.append(contentsOf: added) }
        }
        // The shield's chips, kept aside when the timeline was let go.
        if let held = heldMasks.removeValue(forKey: vm.id) {
            vm.masked.merge(Self.masksByEntry(held, in: vm.entries)) { current, _ in current }
        }
        vm.loaded = true
    }

    /// Whether a message starts new work: the user wrote it as a prompt of its own, and it doesn't only say to go on.
    /// (A goal's rounds and what the chat sends itself after its background agents go on with what was asked before, and a
    /// picture of the work changes nothing about it.)
    nonisolated static func asksSomethingNew(_ body: MessageBody) -> Bool {
        guard body.role == .user, body.steer == nil, !Compaction.isGoAhead(body.text),
              !GoalScreenshot.isPrompt(body.text) else { return false }
        let goesOn = ["↻ round ", "🤖 Background agents finished", "🎯 /goal (resuming)", "🚀 queue (resuming)"]
        return !goesOn.contains { body.text.hasPrefix($0) }
    }

    /// A stored timeline's rows as transcript entries.
    nonisolated static func replayEntries(_ rows: [LogItemRow]) -> [ChatEntry] {
        var entries: [ChatEntry] = []
        entries.reserveCapacity(rows.count)
        func message(_ role: MessageBody.Role, _ text: String, _ at: Date) {
            entries.append(ChatEntry(at: at, kind: .message(.init(role: role, text: text))))
        }
        // Every change to the to-do list is a row of its own; the card is the last one's.
        let plan = rows.lastIndex { $0.kind == "todos" }
        for (index, row) in rows.enumerated() {
            switch row.kind {
            // A message sent into a running turn is the user's own words, never the wrapper the model read it in.
            case "user":
                let text = SteeringInbox.unwrap(row.text) ?? row.text ?? ""
                // A message sent into a running turn stays part of that turn (and says the agent read it).
                entries.append(ChatEntry(at: row.at, kind: .message(
                    .init(role: .user, text: text, steer: row.steered ? .read : nil))))
            case "assistant":
                entries.append(ChatEntry(at: row.at, kind: .message(
                    .init(role: .assistant, text: row.text ?? "", stats: row.stats))))
            case "notice": message(.notice, row.text ?? "", row.at)
            case "error": message(.error, row.text ?? "", row.at)
            case "tool":
                entries.append(ChatEntry(id: "log-\(row.seq)", at: row.at, kind: .tool(
                    .logged(name: row.toolName, preview: row.argSummary, summary: row.text, output: row.output,
                            isOk: !row.isError, edits: row.edits ?? []))))
            case "compaction":
                let removed = Int(row.argSummary ?? "") ?? 0
                entries.append(ChatEntry(at: row.at, kind: .compaction(
                    .init(removed: removed, summary: row.text ?? "", at: row.at))))
            case "shots":
                if let shots = WorkShots(goal: row.text, subject: row.argSummary, stored: row.output) {
                    entries.append(ChatEntry(at: row.at, kind: .shots(shots)))
                }
            case "todos":
                if index == plan, let items = WorkPlan.read(row.output), !items.isEmpty {
                    entries.append(ChatEntry(at: row.at, kind: .todos(items)))
                }
            case "ticks":
                if let ticks = PlanTicks(stored: row.output) {
                    entries.append(ChatEntry(at: row.at, kind: .ticks(ticks)))
                }
            default: break
            }
        }
        return entries
    }

    /// Reconstruct a model-facing transcript from a rendered one. Tool calls
    /// are folded into the assistant text: replaying their exact call ids is
    /// not worth persisting, and the model only needs to know what happened.
    nonisolated static func replayMessages(_ entries: [ChatEntry]) -> [LLMMessage] {
        var out: [LLMMessage] = []
        var pendingTools: [String] = []

        func flushTools() {
            guard !pendingTools.isEmpty else { return }
            out.append(.assistant("[earlier tool activity]\n" + pendingTools.joined(separator: "\n")))
            pendingTools = []
        }

        // (A message still waiting for the agent's next step hasn't reached the model.)
        for entry in entries where entry.message?.steer != .waiting {
            switch entry.kind {
            case .message(let body):
                switch body.role {
                case .user:
                    flushTools()
                    // Back-to-back user messages (a message that never got an
                    // answer) upset strict chat templates: fold them together.
                    if let last = out.last, last.role == .user, last.attachments == nil {
                        out[out.count - 1].content = (last.content ?? "") + "\n\n" + body.text
                    } else {
                        out.append(.user(body.text))
                    }
                case .assistant:
                    flushTools()
                    out.append(.assistant(body.text))
                case .notice, .error:
                    continue
                }
            case .tool(let activity):
                let head = "\(activity.name)(\(activity.preview))"
                pendingTools.append("- \(head) → \(activity.summary ?? (activity.isOk == false ? "failed" : "ok"))")
            case .todos(let items):
                // The plan is ticked by its numbers, so a model that goes on with it needs to see them.
                if !WorkPlan.isDone(items) { pendingTools.append("- the plan as it stands:\n" + WorkPlan.shown(items)) }
            case .ticks, .shots:
                continue
            case .compaction(let note):
                // A compacted transcript starts from its summary: everything
                // above the divider is already folded into it.
                pendingTools = []
                out = [.system(Compaction.summaryHeader + note.summary)]
            }
        }
        flushTools()
        return out
    }

    // MARK: - Engine

    private func engine(for sessionID: String, vm: SessionVM, client: any LLMClient,
                        window: Int, thinking: ThinkingLevel?, skillState: SkillState, unattended: Bool) -> Engine {
        // A chat without a project works in its own scratch folder, which the permission preset then confines it to
        // exactly as a project folder would.
        let workspace = vm.workspaceURL ?? scratchFolder(for: vm, create: true)
        // The project's extra folders, then the ones added to this chat alone.
        // An Agent thread isn't in a project, so it gets only its own.
        var extras = vm.isAgent ? [] : additionalRoots
        // (A folder too wide to work in without asking never counts, whatever an older chat stored: see ChatFolders.)
        for path in vm.additionalFolders where ChatFolders.refusal(path) == nil {
            let url = URL(fileURLWithPath: path)
            if url.standardizedFileURL != workspace.standardizedFileURL,
               !extras.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
                extras.append(url)
            }
        }
        let policy = PermissionPolicy(preset: vm.preset, workspaceRoot: workspace, additionalRoots: extras)
        let model = (client as? any ProviderClient)?.profile.model ?? "model"

        // Nobody allows subagents, or only plans for interactive use do and this is unattended work: the chat isn't
        // offered their tools and isn't told about them.
        let subagentPlaces = fleet.places(unattended: unattended)
        let takesSubagents = subagentPlaces > 0
        let coding = takesSubagents ? basePrompt : Self.withoutSubagents(basePrompt)
        var prompt = Self.basePrompt(for: vm, workspace: workspace, coding: coding, model: model,
                                     projectContext: extras == additionalRoots ? projectContext : nil,
                                     home: skillLocations.home, additionalRoots: extras)
        // The harness's own memory: durable facts about the user and their
        // projects that outlive any one chat (stored with the app, never in
        // the code folder).
        let memoryBlock = memory.promptBlock()
        if !memoryBlock.isEmpty { prompt += "\n\n" + memoryBlock }
        // Skills: always-on rules, the ones the user selected for this chat,
        // and a catalog the model can load from with `use_skill`.
        if !skillState.result.text.isEmpty { prompt += "\n\n" + skillState.result.text }
        prompt += "\n\n" + Self.vaultPrompt(vault.all)
        // Which subagent servers may see sensitive data.
        let servers = subagentServerEntries
        if takesSubagents, let note = SubagentServers.note(servers) { prompt += "\n\n--- Subagent servers ---\n" + note }
        if subagentPlaces == 1 { prompt += "\n\n" + Self.oneSubagentAtATime }
        if vm.preset == .plan {
            prompt += """


            --- Plan mode ---
            Do not modify anything. Research and produce a plan, then call `exit_plan_mode` with it and stop.
            """
        }
        if vm.isAgent { prompt += "\n\n" + Self.agentPrompt }
        // Keeping at a task until it is done, and how to use the screen: rules a frontier model follows anyway,
        // spelled out for smaller ones (see `WorkingRules`).
        prompt += "\n\n" + WorkingRules.persistence
        if vm.preset != .plan { prompt += "\n\n" + WorkingRules.plan }
        if config.computerToolsEnabled { prompt += "\n\n" + WorkingRules.screen }
        if let means = showingMeans(for: vm) {
            let sees = visionOn(for: (client as? any ProviderClient)?.profile)
            prompt += "\n\n" + WorkingRules.showing(means, acts: mayActUnasked(vm), sees: sees)
        }
        // The user's own browser: how to drive it (see `BrowserRules`).
        if let browser = browserBlock() { prompt += "\n\n" + browser }
        // A phone app's project, or the Device pane open: the device tools, and how to test on a device.
        let devices = deviceBlock(for: vm)
        if let devices { prompt += "\n\n" + devices }
        // ElevenLabs and Meshy, when their keys are saved (see `IntegrationRules`).
        let integrations = config.configuredIntegrations
        if let block = IntegrationRules.block(for: integrations) { prompt += "\n\n" + block }
        systemPrompts[sessionID] = prompt

        let builtins = ToolRegistry.standard(agents: agentCatalog(for: vm), servers: servers.isEmpty ? nil : servers)
        var extra: [any ToolExecutor] = PluginLoader.tools(from: plugins, reserved: Set(builtins.names))
        if !skillState.active.isEmpty { extra.append(UseSkillTool(skills: skillState.active)) }
        extra.append(VaultSearchTool(vault: vault))
        // The harness's self-tools: the model can manage the vault, run an
        // automation, search every chat history, and pull memories in from
        // other installs. Vault writes bump the revision so views and the
        // next turn's prompt follow.
        let vaultChanged: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.vaultDidChange() }
        }
        if vm.preset != .plan {
            extra.append(VaultAddTool(vault: vault, onChange: vaultChanged))
            extra.append(VaultUpdateTool(vault: vault, onChange: vaultChanged))
            extra.append(VaultDeleteTool(vault: vault, onChange: vaultChanged))
            extra.append(AutomationRunTool(run: { [weak self] id, name in
                await self?.runAutomationByIdOrName(id, name) ?? false
            }))
        }
        // The user's own model servers (Spark Swapper boxes): the model can see what each serves and — asking
        // first, unless the chat has full access — switch it, change its window, or install a model.
        if modelServerConfigured?() == true {
            extra.append(ModelServerTool(
                describe: { [weak self] request in await self?.modelServerDescribe?(request) ?? "Change a model server." },
                perform: { [weak self] request in
                    await self?.modelServerPerform?(request) ?? "Error: the app is closing."
                }))
        }
        // Knowledge packs: the model reads them, adds to them (proposing unless the user confirmed), and — when
        // Periscope is running — tests and compiles them into the user's private models.
        let roots = config.knowledgeRoots
        extra.append(KnowledgeSearchTool(roots: roots))
        if vm.preset != .plan {
            extra.append(KnowledgeAddTool(roots: roots, defaultPack: config.knowledgeDefaultPack, chatID: sessionID,
                                          model: model, onChange: { [weak self] in
                                              Task { @MainActor [weak self] in self?.knowledgeRevision &+= 1 }
                                          }))
        }
        if PeriscopeEngine.discover() != nil { extra.append(PeriscopeTool()) }
        extra.append(SearchChatsTool(directory: skillLocations.appSupport.appendingPathComponent("conversations", isDirectory: true)))
        extra.append(ImportMemoryTool(memory: memory))
        extra.append(HarnessInfoTool(memory: memory, vault: vault, promptHistory: promptHistory,
                                     scheduled: { [weak self] in await self?.scheduledList?() ?? [] }))
        // The harness's memory: the model records what it thinks it will need
        // (about the user, a person, a project) and can re-read what it knows.
        extra.append(SaveMemoryTool(memory: memory, source: MemorySource(chatID: sessionID, chatTitle: vm.title)))
        extra.append(ReadMemoryTool(memory: memory))
        // Peering into adjacent chats: a fresh snapshot each turn (see turn()),
        // read by the tools from a thread-safe box.
        let chatBox = chatBoxes[sessionID] ?? ChatDirectoryBox()
        chatBoxes[sessionID] = chatBox
        extra.append(ListChatsTool(directory: { [chatBox] in chatBox.get() }))
        extra.append(ReadChatTool(directory: { [chatBox] in chatBox.get() }))
        if takesSubagents { extra.append(contentsOf: ToolRegistry.backgroundAgentTools()) }
        if vm.preset != .plan {
            extra.append(QueueAddTool(add: { [weak self] title, details, front, start in
                await self?.agentQueueTask(title: title, details: details, front: front, start: start,
                                           from: sessionID) ?? "Error: the app is closing."
            }))
        }
        if vm.preset != .plan {
            if vm.isAgent && config.agentSavesSkills {
                extra.append(CreateSkillTool(locations: skillLocations, onSaved: { [weak self] slug in
                    Task { @MainActor [weak self] in self?.note("The agent saved a skill: \(slug)") }
                }))
            } else {
                extra.append(ProposeSkillTool(projectRoot: vm.workspaceURL, locations: skillLocations))
            }
            extra.append(ScheduleTaskTool(add: { [weak self] automation in
                await self?.scheduleFromAgent?(automation)
            }))
            extra.append(ListScheduledTasksTool(list: { [weak self] in
                await self?.scheduledList?() ?? []
            }))
            extra.append(CancelScheduledTaskTool(cancel: { [weak self] id in
                await self?.scheduledCancel?(id) ?? false
            }))
        }
        // Background processes: the model's own long-running programs (game
        // engines, dev servers, REPLs) that keep running between tool calls.
        extra.append(contentsOf: ToolRegistry.processes())
        // The user's own browser (Ludworks Browser): the browser_* tools, sent to its agent API. One BrowserChat per
        // chat: its tabs and the sites it was allowed to act on live there (see `browserChat`).
        if config.browserToolsEnabled, let backend = ludworksBrowser {
            extra.append(contentsOf: ToolRegistry.browserTools(backend: backend, chat: browserChat(for: sessionID, title: vm.title)))
        }
        // Seeing/steering the machine — screenshots, windows, a11y trees,
        // clicks, keystrokes. Off with the computerToolsEnabled kill switch;
        // each first use in a chat still asks (Engine.computerGate).
        if config.computerToolsEnabled {
            extra.append(contentsOf: ToolRegistry.machineTools())
        }
        // The iOS Simulator and Android emulators and phones (see `deviceBlock`).
        if devices != nil {
            extra.append(contentsOf: ToolRegistry.deviceTools(hub: deviceHub, grants: deviceGrants(for: sessionID)))
        }
        // Clips, of whichever of the two this chat has.
        if config.computerToolsEnabled || devices != nil {
            extra.append(RecordVideoTool(screen: config.computerToolsEnabled, hub: devices == nil ? nil : deviceHub,
                                         grants: devices == nil ? nil : deviceGrants(for: sessionID)))
        }
        // The user's own ElevenLabs and Meshy accounts: a tool each while its key is saved. The key is read from the
        // Keychain when a call runs and never enters the prompt.
        extra.append(contentsOf: ToolRegistry.integrationTools(keys: config.integrationKeys,
                                                               speechDefaults: { ReadAloudSettings.speechDefaults },
                                                               only: integrations))
        let everything = builtins.adding(extra)
        let registry = takesSubagents ? everything : everything.removing(Self.subagentTools)

        var engineConfig = EngineConfig(maxIterations: stepCap(for: vm),
                                        model: model,
                                        temperature: (client as? any ProviderClient)?.profile.temperature,
                                        maxOutputTokens: (client as? any ProviderClient)?.profile.maxOutputTokens,
                                        contextWindow: window,
                                        thinking: thinking,
                                        visionEnabled: visionOn(for: (client as? any ProviderClient)?.profile),
                                        retry: usageAwareRetry)
        // Subagents of a queue task or a /goal keep off servers that are for interactive use only.
        engineConfig.unattended = unattended
        // Background processes started in this chat (and by its subagents) belong to it.
        engineConfig.processOwner = sessionID
        // Pictures: how many travel per request, where the rolled-off ones are kept, and what to remember
        // when the server names its own limit.
        let routeProfile = (client as? any ProviderClient)?.profile
        engineConfig.imageBudget = ImageBudget.forRoute(maxImages: imageLimit(for: routeProfile), contextWindow: window)
        engineConfig.attachmentStore = attachments
        engineConfig.clipStore = workFiles.takes(of: sessionID)
        engineConfig.nativeFileAttachments = routeProfile.map { $0.kind == .openAI || $0.kind == .bedrock } ?? false
        if let routeID = routeProfile?.routeID {
            engineConfig.onImageLimit = { [weak self] limit in
                Task { @MainActor [weak self] in self?.learnImageLimit(limit, routeID: routeID) }
            }
        }
        let engine = Engine(
            client: client,
            registry: registry,
            systemPrompt: prompt,
            config: engineConfig,
            workspace: workspace,
            policy: policy,
            permissionGate: { [weak self] id, name, detail in
                guard let self else { return false }
                return await self.askGate(sessionID: sessionID, gateID: id, name: name, detail: detail)
            },
            // The todo list arrives as a `.todos` event, in order with the streamed text and tool cards around it
            // (a callback of its own would overtake events still buffered for the next screen refresh).
            onTodos: { _ in },
            compaction: { [weak self] used, messages in
                await self?.compactTranscript(sessionID: sessionID, used: used, messages: messages)
                    ?? messages
            },
            computerGrants: grants(for: sessionID),
            reroute: { [weak self] in
                await self?.rerouteForRetry(sessionID: sessionID)
            },
            vault: vault,
            vaultGrants: vaultGrants(for: sessionID),
            backgroundAgents: backgroundPool(for: sessionID),
            fleet: fleet,
            roster: roster(for: sessionID),
            agentTypes: agentCatalog(for: vm),
            fileLedger: fileLedger(for: sessionID),
            steering: steeringInbox(for: sessionID),
            claims: claims
        )
        engines[sessionID] = engine
        return engine
    }

    // MARK: - Steering (messages sent while the agent works)

    /// This chat's mid-run messages. One per chat, kept across engine rebuilds: what is posted reaches whichever
    /// engine runs the chat's next step.
    func steeringInbox(for sessionID: String) -> SteeringInbox {
        if let existing = steeringInboxes[sessionID] { return existing }
        let inbox = SteeringInbox()
        steeringInboxes[sessionID] = inbox
        return inbox
    }

    /// Send a message into the turn that is running in this chat: it goes to the model at the agent's next step
    /// (after every tool call of the current one has its answer), and its bubble says so until it has been read.
    /// A chat that isn't working takes it as an ordinary prompt. Returns whether it was taken (see `send`).
    /// Folder chips sent with it join the chat for its next turn (this one's permissions are already set).
    @discardableResult
    public func steer(_ text: String, sessionID: String, attachments: [MessageAttachment] = [],
                      folders: [String] = []) -> Bool {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return false }
        guard vm.running, runTasks[sessionID] != nil else {
            return send(text, sessionID: sessionID, attachments: attachments, folders: folders)
        }
        guard !vm.stopping else {
            vm.note("The agent is stopping; your message is still in the box — send it once it has.")
            return false
        }
        // A command is for the harness, not the model reading mid-task.
        if attachments.isEmpty, SlashCommand.parse(text) != nil {
            vm.note("Commands wait until the agent is done; your message is still in the box.")
            return false
        }
        // Work that takes no messages (a queue run, compaction) can still be asked how it is going: the message gets
        // a status reply and goes no further.
        guard vm.acceptsSteering else {
            guard attachments.isEmpty, folders.isEmpty, namingRoute(for: vm) != nil else {
                vm.note("This kind of work can't take messages while it runs; your message is still in the box — send it when this is done.")
                return false
            }
            let id = SteerMessage.newID()
            vm.appendSteer(id: id, text: text, steer: .answered)
            Task { @MainActor [weak self] in await self?.statusReply(vm, messageID: id, text: text, canRelay: false) }
            return true
        }
        let joined = addFolders(folders.map { URL(fileURLWithPath: $0) }, to: vm)
        let message = steeringInbox(for: sessionID).post(ChatFolders.compose(text, folders: joined),
                                                         attachments: attachments)
        // (Not a row of its own in the prompt ledger: it is part of the turn it was sent into, whose row the turn's
        // outcome lands on. The composer's history keys find it in the chat itself.)
        vm.appendSteer(id: message.id, text: message.text)
        // The user is here, as when they send a prompt: an earlier goal's offer has passed. (Not that of the goal this
        // was sent into, which is made when it is done.)
        autoContinuations[sessionID] = 0
        askedRuns[sessionID] = vm.runGeneration
        vm.screenshotOffer = nil
        showAttachments(attachments, onMessage: message.id, in: vm)
        keepWaitingSteers(sessionID)
        Task { @MainActor [weak self] in
            await self?.statusReply(vm, messageID: message.id, text: message.text, canRelay: true)
        }
        return true
    }

    // MARK: - Status replies (asking how the work is going)

    /// How long a message sent into a run waits for the agent's own next step before a status reply answers it.
    /// Between steps the agent reads it at once and answers itself; in the middle of a long tool call it can't.
    static let statusReplyGrace: TimeInterval = 3
    /// The longest it waits for the agent to finish streaming an answer before the status reply goes anyway.
    static let statusReplyMaxWait: TimeInterval = 15

    /// Answer a message sent while the agent works, now, from what the run has done so far (see `StatusReply`): a
    /// quick call to the chat's own route with no tools. A question about the work is answered and goes no further;
    /// a change is acknowledged and still reaches the agent at its next step, with a note of what the user was told.
    /// `canRelay` false: the run takes no messages, so a change goes back to the box instead.
    private func statusReply(_ vm: SessionVM, messageID: String, text: String, canRelay: Bool) async {
        let inbox = steeringInbox(for: vm.id)
        if canRelay {
            let start = Date()
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                // Read by the agent (it answers itself), the turn over, or the chat gone: nothing to do.
                guard vm.running, inbox.isWaiting(messageID), sessions.contains(where: { $0 === vm }) else { return }
                let waited = Date().timeIntervalSince(start)
                // A model in the middle of an answer is about to read it; one running a tool isn't.
                if waited >= Self.statusReplyGrace, vm.streamingID == nil || waited >= Self.statusReplyMaxWait { break }
            }
        }
        guard let route = namingRoute(for: vm) else { return }
        let request = StatusReply.request(statusContext(vm, message: text, canRelay: canRelay), model: route.model)
        var raw = ""
        var failed = false
        do {
            for try await event in ProviderClients.make(route).stream(request) {
                if case .text(let delta) = event { raw += delta }
            }
        } catch {
            failed = true
        }
        guard sessions.contains(where: { $0 === vm }) else { return }
        guard !failed, let answer = StatusReply.read(raw) else {
            // Nothing came back. A message the agent will read is fine as it is; one it never will goes back.
            if !canRelay {
                vm.entries.removeAll { $0.id == messageID }
                returnToBox(text, attachments: [], in: vm)
                vm.note("Couldn't get a status update just now, and this run takes no messages — your message is back in the box.")
            }
            return
        }
        if canRelay {
            // The agent may have read it while the reply was coming: then the agent answers, not this.
            let stillWaiting = answer.relay
                ? inbox.annotate(messageID, with: StatusReply.relayNote(answer.text))
                : inbox.withdraw(messageID)
            guard stillWaiting else { return }
            // An answered message leaves the copy kept on disk for a quit too (a relayed one stays there as the
            // user wrote it, without the note for the agent).
            if !answer.relay { keepWaitingSteers(vm.id) }
        } else if answer.relay {
            returnToBox(text, attachments: [], in: vm)
        }
        vm.answerSteer(id: messageID, reply: answer.text, relay: answer.relay)
        if !answer.relay {
            // Answered here, so it reaches the timeline on disk now (a relayed one does when the agent reads it).
            log.recordItem(vm.id, kind: "user", text: text, toolName: nil, argSummary: nil, output: nil,
                           isError: false, steered: true)
            log.recordItem(vm.id, kind: "assistant", text: answer.text, toolName: nil, argSummary: nil, output: nil,
                           isError: false)
        }
    }

    /// What the status reply sees: the prompt the run is on, how long it has gone, the to-do list, the steps since
    /// the prompt (tool calls with their results, what the agent said), and the call running now.
    private func statusContext(_ vm: SessionVM, message: String, canRelay: Bool) -> StatusReply.Context {
        let entries = vm.entries
        let promptIndex = entries.lastIndex { entry in
            guard let body = entry.message else { return false }
            return body.role == .user && body.steer == nil
        }
        let since = promptIndex.map { entries.index(after: $0) } ?? entries.startIndex
        var steps: [String] = []
        for entry in entries[since...] {
            switch entry.kind {
            case .tool(let tool) where tool.isFinished:
                let result = tool.summary.flatMap { $0.isEmpty ? nil : $0 } ?? (tool.isOk == true ? "done" : "failed")
                steps.append("\(Theme.toolLabel(tool.name)) \(tool.preview) — \(tool.isOk == false ? "FAILED: " : "")\(result)")
            case .message(let body) where body.role == .assistant && !body.text.isEmpty:
                steps.append("Said: \(body.text)")
            case .message(let body) where body.role == .user && body.steer == .read:
                steps.append("The user said: \(body.text)")
            case .message(let body) where body.role == .error:
                steps.append("Error: \(body.text)")
            default:
                continue
            }
        }
        let running = TranscriptLayout.runningToolEntry(in: entries).flatMap { entry in
            entry.tool.map { (line: "\(Theme.toolLabel($0.name)) \($0.preview)", seconds: Int(Date().timeIntervalSince(entry.at))) }
        }
        let todos = currentPlan(vm).map { item -> String in
            let mark = switch item.status {
            case .completed: "[done]"
            case .inProgress: "[doing]"
            case .pending: "[todo]"
            }
            return "\(mark) \(item.content)"
        }
        let started = promptIndex.map { entries[$0].at } ?? Date()
        return StatusReply.Context(task: promptIndex.flatMap { entries[$0].message?.text } ?? "",
                                   elapsed: Date().timeIntervalSince(started), todos: todos, steps: steps,
                                   running: running, message: message, canRelay: canRelay)
    }

    /// The engine took these messages for the model: their bubbles read "Read by the agent", as one message (the
    /// model got them as one), and the timeline on disk gets it at the point it was read.
    private func steered(_ messages: [SteerMessage], sessionID: String) {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return }
        // The answer that was streaming is over: what the agent says next goes under the message, not into it.
        vm.endStreaming()
        // Read, so in the timeline on disk below: the copy kept for a quit keeps only what is still waiting.
        keepWaitingSteers(sessionID)
        goalCheckpointGoesOn(vm)
        guard let text = vm.markSteersRead(ids: messages.map(\.id)) else { return }
        log.recordItem(sessionID, kind: "user", text: text, toolName: nil, argSummary: nil, output: nil, isError: false,
                       steered: true)
    }

    /// The turn is over and messages sent into it never reached the model (they came after its last step, or it
    /// was stopped). After a turn that ended by itself they go as the next turn; after Stop or an error they go back
    /// to the box, with a line saying so.
    private func settleLeftoverSteering(_ vm: SessionVM, sendNow: Bool) {
        let leftovers = steeringInboxes[vm.id]?.takeRemaining() ?? []
        guard !leftovers.isEmpty else { return }
        forgetWaitingSteers(vm.id)
        vm.removeSteers(ids: Set(leftovers.map(\.id)))
        let text = leftovers.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let attachments = leftovers.flatMap(\.attachments)
        if sendNow, send(text, sessionID: vm.id, attachments: attachments) { return }
        // Not sent (stopped, or the model's server is switching): back to the box, nothing lost.
        returnToBox(text, attachments: attachments, in: vm)
        let notice = "Not sent — the agent stopped before reading it. It is back in the box."
        vm.note(notice)
        log.recordItem(vm.id, kind: "notice", text: notice, toolName: nil, argSummary: nil, output: nil, isError: false)
    }

    /// Where the messages sent into a running turn and not read yet are kept (see `keepWaitingSteers`).
    private func waitingSteersURL(_ sessionID: String) -> URL {
        draftsDirectory.appendingPathComponent("\(sessionID).steer.txt")
    }

    /// Keep what was sent into the running turn and not read yet on disk, beside the chat's draft, as
    /// `keepWaitingSend` does for a first message waiting on its worktree: until the agent reads it, it is nowhere
    /// but in memory (the log gets it when it is read), and a turn can sit in one tool call for many minutes. A quit or
    /// crash meanwhile would lose it; the next launch puts it back in the chat's box (`restoreWaitingSteers`). Called
    /// whenever what is waiting changes; nothing waiting forgets the file.
    private func keepWaitingSteers(_ sessionID: String) {
        let waiting = steeringInboxes[sessionID]?.waitingMessages ?? []
        steerSaves[sessionID, default: 0] &+= 1
        let generation = steerSaves[sessionID] ?? 0
        guard !waiting.isEmpty else {
            forgetWaitingSteers(sessionID, counted: true)
            return
        }
        let url = waitingSteersURL(sessionID)
        let directory = draftsDirectory
        let store = attachments
        Task { [weak self] in
            var parts: [String] = []
            for message in waiting {
                let items = message.attachments
                let kept = items.isEmpty ? [] : await Task.detached(priority: .utility) { items.map { store.reference($0) } }.value
                let text = ComposerLinks.recallText(message.text, attachments: kept)
                if !text.isEmpty { parts.append(text) }
            }
            // Something newer was asked for while the pictures were being kept (read, sent, or one more message): that wins.
            guard let self, self.steerSaves[sessionID] == generation, !parts.isEmpty else { return }
            let text = parts.joined(separator: "\n\n")
            // On the drafts' queue, so a `forgetWaitingSteers` asked for after this lands after it.
            Self.draftIO.async {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    /// Nothing is waiting in this chat's turn any more (read, sent, back in the box, the chat deleted).
    private func forgetWaitingSteers(_ sessionID: String, counted: Bool = false) {
        if !counted { steerSaves[sessionID, default: 0] &+= 1 }
        let url = waitingSteersURL(sessionID)
        Self.draftIO.async { try? FileManager.default.removeItem(at: url) }
    }

    /// At launch: messages sent into a turn that the agent hadn't read when the app quit go back into their chats'
    /// boxes, ahead of anything the draft held. Returns the chats that got one back.
    private func restoreWaitingSteers() -> Set<String> {
        let suffix = ".steer.txt"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: draftsDirectory.path) else { return [] }
        var restored: Set<String> = []
        for name in names where name.hasSuffix(suffix) {
            let id = String(name.dropLast(suffix.count))
            if sessions.contains(where: { $0.id == id }),
               let text = try? String(contentsOf: waitingSteersURL(id), encoding: .utf8), !text.isEmpty {
                let draft = savedDraft(id)
                saveDraft(id, draft.isEmpty ? text : text + "\n\n" + draft)
                restored.insert(id)
            }
            forgetWaitingSteers(id)
        }
        return restored
    }

    /// What a chat cut off mid-turn by a quit or crash says at the next launch.
    static func interruptedNotice(queueResumes: Bool, steerRestored: Bool) -> String {
        var text = "Interrupted: the app quit or crashed while this chat was working, so its last reply may be incomplete."
        text += queueResumes ? " Its queue task is back in line and resumes in this chat." : " Send “continue” to pick it back up."
        if steerRestored { text += " What you sent into the turn that the agent hadn't read yet is back in the box." }
        return text
    }

    /// At launch: chats whose file still says a turn was working (`LogSession.turnStartedAt`) were cut off by a quit
    /// or crash. Each says so where it stopped — rather than ending at a tool call or an unanswered prompt as if it
    /// were finished — and the mark is cleared.
    private func markInterruptedTurns(steersRestored: Set<String>) {
        for row in log.list() where row.turnStartedAt != nil {
            let resumes = queue.tasks.contains { $0.sessionID == row.id && $0.status == .queued }
            let text = Self.interruptedNotice(queueResumes: resumes, steerRestored: steersRestored.contains(row.id))
            log.recordItem(row.id, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
            log.updateMeta(row.id) { $0.turnStartedAt = nil }
            // Already on screen (the chat opened at launch): the notice shows there too.
            if let vm = sessions.first(where: { $0.id == row.id }), vm.loaded { vm.note(text) }
        }
    }

    // MARK: - Background agents & tasks

    private func backgroundPool(for sessionID: String) -> BackgroundAgents {
        if let existing = backgroundPools[sessionID] { return existing }
        // As many at once as the providers that take subagents can work on (within reason), as they are set at the time.
        let pool = BackgroundAgents(limit: { [fleet] in BackgroundAgents.limit(capacity: fleet.capacity) })
        pool.onChange = { [weak self] job in
            Task { @MainActor [weak self] in self?.backgroundJobChanged(job, sessionID: sessionID) }
        }
        backgroundPools[sessionID] = pool
        return pool
    }

    private func backgroundJobChanged(_ job: BackgroundAgents.Job, sessionID: String) {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return }
        if let i = vm.backgroundJobs.firstIndex(where: { $0.id == job.id }) {
            vm.backgroundJobs[i] = job
        } else {
            // Bounded like the pool itself: an orchestrating chat can start hundreds over a long run.
            vm.backgroundJobs = BackgroundAgents.trimmedForDisplay(vm.backgroundJobs + [job])
        }
        guard job.status != .running else { return }
        // What it changed belongs to the chat like the chat's own changes, also when it failed or was stopped.
        if !job.files.isEmpty {
            vm.recordFileChanges(job.files)
            vm.addFileEdits(job.files)
            if vm.running { phasesFilesChanged(vm, count: vm.changedFiles.count) }
            onFilesChanged?(job.files)
            reconsiderGoalScreenshot(vm, searchingSince: nil)
        }
        let verb = job.status == .done ? "finished" : job.status.rawValue
        defer {
            // A Stop never wakes the chat back up.
            if job.status != .stopped { continueAfterBackgroundAgents(vm) }
        }
        let text = "🤖 Background agent \(job.id) “\(job.description)” \(verb) after \(job.elapsed.formattedDuration)."
        vm.note(text)
        log.recordItem(sessionID, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
    }

    /// An idle chat whose background agents have all finished picks the work
    /// back up by itself: the main agent gets their reports and carries on.
    /// Asked when an agent ends, and when a turn does (an agent may have
    /// finished while the turn wrote its last reply).
    private func continueAfterBackgroundAgents(_ vm: SessionVM) {
        guard !vm.running, runTasks[vm.id] == nil, queueSessions[vm.id] == nil,
              vm.runningBackgroundJobs.isEmpty,
              // Only when there's something the agent hasn't seen yet.
              let pool = backgroundPools[vm.id], pool.hasUnreported,
              isServerSwitching?() != true else { return }
        // With a turn cap, only a few automatic continuations in a row: each is a turn of its own, so without a limit
        // the chat would go past the cap by itself. Without a cap a chat works until it's done, as long as its agents
        // bring it something: one that starts the same failing agent again each time would never be.
        let waiting = pool.waitingToReport
        guard !waiting.isEmpty else { return }
        let counts = config.turnStepCap != nil || bringsNothingNew(waiting, to: vm.id)
        let used = autoContinuations[vm.id, default: 0]
        let usedUp = counts && used >= Self.maxAutoContinuations
        // A turn that stopped before its work was done waits for the user, and carrying on by itself is unattended
        // work, which an interactive-only plan doesn't allow. The reports go with the user's next message.
        guard !usedUp, !pausedTurns.contains(vm.id), config.interactiveOnlyRoute(for: vm.id) == nil else {
            pausedTurns.insert(vm.id)
            // (Asked once: `/compact` comes by here as well.)
            let finished = Set(waiting.map(\.id))
            if askedAbout[vm.id] != finished { vm.note("Background agents finished — reply to continue.") }
            askedAbout[vm.id] = finished
            return
        }
        autoContinuations[vm.id] = counts ? used + 1 : 0
        lastReports[vm.id] = Self.gist(of: waiting)
        // (The engine adds the reports itself, as for any other message, and they wait for the next one when this turn
        // fails before the model has seen them.)
        let modelText = "(Automatic — not from the user.) Your background agents finished. Continue the task with their results, which follow."
        runTasks[vm.id] = Task {
            await runTurn(vm, text: "🤖 Background agents finished — continuing", modelText: modelText, automatic: true)
        }
    }

    /// Whether a chat's finished background agents give it no reason to go on: they all failed, or they say what the
    /// last ones said.
    private func bringsNothingNew(_ finished: [BackgroundAgents.Job], to sessionID: String) -> Bool {
        finished.allSatisfy { $0.status == .failed } || lastReports[sessionID] == Self.gist(of: finished)
    }

    /// What finished background agents were for and what they say, without the numbers in it: how long something took
    /// makes it no other news. ("No issues found" about the next file does.)
    private static func gist(of finished: [BackgroundAgents.Job]) -> Set<String> {
        Set(finished.map { job in job.description + "\n" + (job.report ?? "").filter { !$0.isNumber } })
    }

    public func stopBackgroundAgent(sessionID: String, id: String) {
        backgroundPools[sessionID]?.stop(id)
    }

    public func stopBackgroundAgents(sessionID: String) {
        backgroundPools[sessionID]?.stopAll()
    }

    /// `queue_task`: the agent adds a background task to the queue.
    private func agentQueueTask(title: String, details: String, front: Bool, start: Bool, from sessionID: String) -> String {
        let count = agentQueuedCount[sessionID, default: 0]
        guard count < Self.maxAgentQueuedTasksPerChat else {
            return "Error: this chat has already queued \(count) tasks — the limit. Ask the user before queuing more."
        }
        agentQueuedCount[sessionID] = count + 1
        let vm = sessions.first { $0.id == sessionID }
        // From a chat without a project, the task works in that chat's own folder.
        let plain = vm?.isPlain ?? false
        let cwd = plain ? nil : (vm?.cwd ?? projectContext?.root.path)
        let task = queue.add(title, details: details, atFront: front, cwd: cwd,
                             workFolder: plain ? vm.map { scratchFolder(for: $0).path } : nil)
        queue.note(task.id, "Queued by the agent in “\(vm?.title ?? "a chat")”.")
        let position = queue.position(of: task.id) ?? 0
        var out = "Queued “\(task.title)” at #\(position) (\(queue.queuedCount) waiting)."
        if queueRunning {
            out += " The queue is running; it will get to it in order."
        } else if start {
            startQueue()
            out += queueRunning ? " Started the queue." : " The queue couldn't start (no model configured?)."
        } else {
            out += " The queue isn't running — it starts when the user presses Start (or call queue_task with start: true)."
        }
        vm?.note("📋 The agent queued a task: “\(task.title)” (#\(position)).")
        return out
    }

    private func vaultGrants(for sessionID: String) -> VaultGrants {
        if let existing = vaultGrants[sessionID] { return existing }
        let fresh = VaultGrants()
        vaultGrants[sessionID] = fresh
        return fresh
    }

    // MARK: - Credential vault

    /// What the model is told about the vault: which credentials exist (by
    /// name — never a value) and how to use one.
    static func vaultPrompt(_ entries: [VaultEntry]) -> String {
        guard !entries.isEmpty else {
            return """
            --- Credential vault ---
            The user keeps API keys, tokens and passwords in a credential vault (empty right now). If a task needs one, \
            ask them to add it in the Credentials Vault (⌘⇧K) — never ask them to paste a secret into the chat.
            """
        }
        // An authenticator-only entry (a one-time code, no password) has nothing to substitute.
        let usable = entries.filter { $0.access != .never && !$0.fingerprint.isEmpty }
        let listed = usable.prefix(30).map { e -> String in
            var s = "- \(e.placeholder) (\(e.kind.label)"
            if !e.description.isEmpty { s += ": \(String(e.description.prefix(80)))" }
            if e.access == .ask { s += "; asks the user first" }
            return s + ")"
        }
        var text = """
        --- Credential vault ---
        The user's credentials are in a vault. You never see their values. To use one, write its placeholder where \
        the value goes in any tool call — a shell command (`export OPENAI_API_KEY={{vault:OPENAI_API_KEY}}; …`), a \
        file you write (.env), a URL or header. The harness substitutes the real value when the tool runs and shows \
        [vault:NAME] in results — that text holds the real value, so write {{vault:NAME}} to refer to it (in an edit, \
        for instance). Use vault_search to look credentials up; never ask the user to paste a secret.
        """
        if listed.isEmpty {
            text += "\nNo credential is currently available to you."
        } else {
            text += "\nAvailable:\n" + listed.joined(separator: "\n")
            if usable.count > 30 { text += "\n… and \(usable.count - 30) more (vault_search)." }
        }
        return text
    }

    /// The vault changed (added, edited, deleted in the UI): reload views and
    /// let each chat's next turn pick up the new list.
    public func vaultDidChange() {
        vaultRevision += 1
    }

    /// What a chat's agent has read and written, kept across its turns: a file you save in the editor between two
    /// turns is then known to have changed before the agent writes over it.
    private func fileLedger(for sessionID: String) -> FileLedger {
        if let existing = fileLedgers[sessionID] { return existing }
        let fresh = FileLedger()
        fileLedgers[sessionID] = fresh
        return fresh
    }

    func grants(for sessionID: String) -> ComputerGrants {
        if let existing = computerGrants[sessionID] { return existing }
        let fresh = ComputerGrants()
        computerGrants[sessionID] = fresh
        return fresh
    }

    private func deviceGrants(for sessionID: String) -> DeviceGrants {
        if let existing = deviceGrants[sessionID] { return existing }
        let fresh = DeviceGrants()
        deviceGrants[sessionID] = fresh
        return fresh
    }

    // MARK: - Browser

    /// One `BrowserChat` per chat, kept across engine rebuilds: the tabs the chat opened and the sites it was
    /// allowed to act on live there (see `BrowserChat`). The chat's title labels the browser's window for it.
    private func browserChat(for sessionID: String, title: String) -> BrowserChat {
        if let existing = browserChats[sessionID] {
            existing.title = title
            return existing
        }
        let fresh = BrowserChat(id: sessionID, title: title)
        browserChats[sessionID] = fresh
        return fresh
    }

    /// What the prompt says about the browser, when the chat has the browser tools: the user's own Ludworks Browser.
    /// Nil otherwise.
    func browserBlock() -> String? {
        guard config.browserToolsEnabled, ludworksBrowser != nil else { return nil }
        return BrowserRules.ludworks
    }

    // MARK: - Devices

    /// The phone apps in a chat's project (none for a chat without one, or an Agent thread).
    func mobileProjects(for vm: SessionVM) -> [MobileProject] {
        guard !vm.isAgent, let root = vm.workspaceURL else { return [] }
        let key = root.standardizedFileURL.path
        if let cached = mobileProjectCache[key], Date().timeIntervalSince(cached.at) < 60 { return cached.projects }
        let found = MobileProjects.detect(root)
        mobileProjectCache[key] = (Date(), found)
        return found
    }

    /// What the prompt says about testing on a device, when the chat has the device tools: its project is a phone
    /// app, or the Device pane is open. Nil otherwise.
    func deviceBlock(for vm: SessionVM) -> String? {
        if let block = DeviceRules.block(for: mobileProjects(for: vm)) { return block }
        return devicePaneOpen ? DeviceRules.header + "\n" + DeviceRules.steps : nil
    }

    /// Bridge `Engine.permissionGate` to the UI: publish the gate on the
    /// session and await the user's answer.
    ///
    /// Queue tasks and automations run unattended — a gate nobody answers would
    /// stall the whole queue, or keep an automation from ever running again. So
    /// for those chats the decision times out (auto-deny) after a few minutes,
    /// and the stall is surfaced in the chat. (Not for an interactive `/goal`:
    /// the user started it and may well come back to answer.)
    /// How long an unattended chat's permission prompt waits before it is denied (tests shorten it).
    @ObservationIgnored var unattendedGateTimeout: TimeInterval = 5 * 60

    private func askGate(sessionID: String, gateID callID: String, name: String, detail: String) async -> Bool {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return false }
        if Task.isCancelled { return false }
        // Full access never asks — read live, so switching a running chat to full access mid-turn takes effect at the
        // next question rather than the next turn (the engine it runs on was built under the old preset).
        if vm.preset == .fullAccess { return true }
        // Tool-call ids repeat ("call-0" every turn, in every chat): key the
        // question by a token of its own, so two chats can't overwrite each
        // other's continuation and an old timer can't answer a newer question.
        let gateID = "\(callID)#\(UUID().uuidString)"
        vm.pendingGates.append(.init(id: gateID, name: name, detail: detail))
        let isAutomation = automationRuns[sessionID] != nil
        let unattended = queueSessions[sessionID] != nil || isAutomation
        let decision: Bool = await withCheckedContinuation { continuation in
            gates[gateID] = (continuation, sessionID)
            if unattended {
                let timeout = unattendedGateTimeout
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                    guard let entry = self.gates[gateID] else { return } // answered or cancelled
                    self.gates[gateID] = nil
                    self.sessions.first { $0.id == sessionID }?.pendingGates.removeAll { $0.id == gateID }
                    if let v = self.sessions.first(where: { $0.id == sessionID }) {
                        v.note(isAutomation
                               ? "Permission for \(name) auto-denied after 5 minutes — automations run unattended. "
                                 + "To allow it, change the permission preset (or the command allowlist) in Settings, "
                                 + "then run the automation again."
                               : "Permission for \(name) auto-denied after 5 minutes — queue tasks run unattended. "
                                 + "To allow it, change the permission preset (or the command allowlist) in Settings, "
                                 + "then Resume the task.", role: .error)
                    }
                    entry.cont.resume(returning: false)
                }
            }
        }
        gates[gateID] = nil
        vm.pendingGates.removeAll { $0.id == gateID }
        return decision
    }

    /// Set the permission preset everywhere: the default for new chats and every chat already open, saved with each.
    /// A chat once kept the preset it was created with, so turning on full access left every existing chat asking —
    /// the preset in the toolbar now means what it says. Switching to full access also answers yes to any question
    /// already waiting, so a turn stalled on one carries on.
    public func applyPreset(_ preset: PermissionPreset) {
        config.preset = preset.rawValue
        for vm in sessions where vm.preset != preset {
            vm.preset = preset
            log.upsert(id: vm.id, cwd: vm.cwd, title: vm.title, preset: preset.rawValue)
        }
        guard preset == .fullAccess else { return }
        for vm in sessions where !vm.pendingGates.isEmpty {
            resolveAllGates(for: vm.id, with: true)
            vm.pendingGates.removeAll()
        }
    }

    /// Answer a pending gate from the UI.
    public func answerGate(sessionID: String, gateID: String, allow: Bool) {
        guard let entry = gates[gateID] else { return }
        gates[gateID] = nil
        entry.cont.resume(returning: allow)
        sessions.first { $0.id == sessionID }?.pendingGates.removeAll { $0.id == gateID }
    }

    private func resolveAllGates(for sessionID: String, with allow: Bool) {
        for (gateID, entry) in gates where entry.sessionID == sessionID {
            gates[gateID] = nil
            entry.cont.resume(returning: allow)
        }
    }

    // MARK: - Sending

    /// Where prompt submissions go when the user is signed into Guardian
    /// (item 4): each sent prompt lands in Guardian's prompt history. Nil in
    /// tests and when not signed in.
    @ObservationIgnored public var guardianSync: (@Sendable (SessionVM.PromptRecord, String) -> Void)?

    /// Send a prompt. Returns whether it was taken: false means nothing was sent (the agent is still working, or
    /// the model's server is switching), a note in the chat says why, and the caller keeps what the user typed —
    /// the composer once cleared the prompt and its attachments first, and "send again" meant typing it again.
    /// `folders` are the composer's folder chips: once the prompt is taken they join the chat (`addFolders`), and the
    /// message ends with a line for each ("Attached folder: /path", see `ChatFolders`).
    @discardableResult
    public func send(_ text: String, sessionID: String,
                     attachments: [MessageAttachment] = [], folders: [String] = []) -> Bool {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return false }
        guard !vm.running, runTasks[sessionID] == nil else {
            vm.note(vm.worktreeSetup?.isCreating == true
                    ? "This chat's worktree is still being made; your message is still in the box — send it once the first one is running."
                    : "The agent is still working; your message is still in the box — send it when this is done.")
            return false
        }
        if case .failed = vm.worktreeSetup {
            vm.note("Your first message is still waiting above the box: send it in your checkout, try the worktree again, or edit it.")
            return false
        }
        // The picture's own prompt sent again (Try Again after an error, or recalled): take it, rather than send the
        // bare words.
        if GoalScreenshot.isPrompt(text), attachments.isEmpty, folders.isEmpty, vm.screenshotOffer != nil {
            return takeGoalScreenshot(vm)
        }
        autoContinuations[sessionID] = 0
        // Writing in the chat is looking at it.
        if vm.unseenError { vm.unseenError = false }
        if attachments.isEmpty, let command = SlashCommand.parse(text) {
            if !folders.isEmpty { addFolders(folders.map { URL(fileURLWithPath: $0) }, to: vm) }
            runCommand(command, vm: vm)
            return true
        }
        // What the person writes after an answer tells Periscope how they took it.
        periscopeHeard(text, vm: vm)
        // "/deploy staging": a skill or command invoked by name.
        if attachments.isEmpty, let (skill, args) = matchSkillCommand(text, vm: vm),
           let expanded = invocationText(skill, arguments: args) {
            if isServerSwitching?() == true {
                vm.note("The main model's server is switching models right now. Your message is still in the box — send it once the chat says the model is ready.")
                return false
            }
            let joined = addFolders(folders.map { URL(fileURLWithPath: $0) }, to: vm)
            let display = ChatFolders.compose("/\(skill.slug)" + (args.isEmpty ? "" : " \(args)"), folders: joined)
            let modelText = ChatFolders.compose(expanded, folders: joined)
            if needsNewWorktree(vm) {
                sendInNewWorktree(vm, PendingWorktreeSend(text: display, modelText: modelText, attachments: [], prompt: text))
                return true
            }
            runTasks[sessionID] = Task { await runTurn(vm, text: display, modelText: modelText) }
            return true
        }
        if isServerSwitching?() == true {
            vm.note("The main model's server is switching models right now (usually a few minutes). Your message is still in the box — send it once the chat says the model is ready.")
            return false
        }
        let joined = addFolders(folders.map { URL(fileURLWithPath: $0) }, to: vm)
        let sent = ChatFolders.compose(text, folders: joined)
        if needsNewWorktree(vm) {
            sendInNewWorktree(vm, PendingWorktreeSend(text: sent, modelText: nil, attachments: attachments, prompt: text))
            return true
        }
        runTasks[sessionID] = Task { await runTurn(vm, text: sent, attachments: attachments) }
        return true
    }

    // MARK: - Slash commands

    private func runCommand(_ command: SlashCommand, vm: SessionVM) {
        switch command {
        case .help:
            let lines = SlashCommand.catalog.map { "`\($0.usage)` — \($0.summary)" }
            vm.note("Commands:\n" + lines.joined(separator: "\n"))

        case .think(let arg):
            let fallback = config.storedRoute(for: vm.id)?.thinking
            guard let arg else {
                let current = vm.thinking ?? fallback
                vm.note("Thinking: **\(current?.label ?? "server default")**"
                        + (vm.thinking == nil ? " (from the provider setting)" : " (this chat)")
                        + ". Change it with `/think off|low|medium|high|max|default`.")
                return
            }
            if ["default", "reset", "auto"].contains(arg.lowercased()) {
                vm.thinking = nil
                vm.note("Thinking back to the provider default (\(fallback?.label ?? "server default")).")
            } else if let level = ThinkingLevel(userInput: arg) {
                vm.thinking = level
                vm.note("Thinking set to **\(level.label)** for this chat — \(level.blurb.lowercased()).")
            } else {
                vm.note("Unknown level “\(arg)”. Use off, low, medium, high, max, or default.", role: .error)
            }

        case .context:
            runTasks[vm.id] = Task {
                _ = await resolveRoute(force: true, sessionID: vm.id)
                let limit = contextLimit(for: vm.id)
                let used = contextUsed(for: vm.id, draft: "")
                let source = contextSource(for: vm.id)
                let model = config.storedRoute(for: vm.id).map(effective)?.model ?? "?"
                vm.note("Context: \(used.formatted()) of \(limit.formatted()) tokens used "
                        + "(\(Int(Double(used) / Double(max(limit, 1)) * 100))%). Model `\(model)`; window \(source). "
                        + "Auto-compaction starts at \(Int(Compaction.triggerFraction * 100))%.")
                runTasks[vm.id] = nil
            }

        case .swap(let arg):
            if let onSwapCommand {
                // It asks the servers before it answers, and one that is off takes seconds.
                awaitAnswer(in: vm)
                Task {
                    await onSwapCommand(arg, vm)
                    answerCame(in: vm)
                }
            } else {
                vm.note("Model switching isn't available.", role: .error)
            }

        case .skills:
            vm.note(skillsSummary(for: vm))

        case .skill(let arg):
            handleSkillCommand(arg, vm: vm)

        case .compact(let focus):
            runTasks[vm.id] = Task { await compactNow(vm, focus: focus) }

        case .queue:
            if queueRunningNow {
                let s = queue.stats()
                vm.note("Queue is running — \(s.queued) waiting, \(s.completed) done so far. ⇧⌘U shows the panel; Stop there (or ⌘.) halts it.")
            } else {
                let s = queue.stats()
                if s.queued > 0 {
                    vm.note("Starting the queue: \(s.queued) task\(s.queued == 1 ? "" : "s") to go, one at a time, unattended.")
                    startQueue()
                } else {
                    vm.note("The queue is empty. Add tasks from the Task Queue panel (⇧⌘U), then press Start — or /queue again.")
                }
            }

        case .gitSync(let arg):
            let lower = (arg ?? "").lowercased()
            if lower == "off" || lower == "false" {
                setGitSync(false, in: vm)
            } else if lower == "on" || lower == "true" || lower.isEmpty {
                setGitSync(true, in: vm)
                if let workspace = vm.workspaceURL, lastGitSyncAt[workspace.path] == nil {
                    lastGitSyncAt[workspace.path] = .distantPast   // sync on the very next turn
                }
            } else {
                vm.note("Usage: `/git-sync on|off` — syncs the working branch with origin before turns (fetch, fast-forward when clean, push when ahead; never force).")
            }

        case .agents:
            agentsCommand(vm)

        case .awake(let arg):
            switch (arg ?? "").lowercased() {
            case "off", "false", "no":
                setKeepComputerAwake(false)
                vm.note("Keep computer awake is off: the Mac sleeps as usual (it still stays up while agents work).")
            case "display", "screen":
                setKeepComputerAwake(true, display: true)
                vm.note("Keep computer awake is on, display included: neither the Mac nor its screen sleeps until you turn it off (`/awake off`).")
            case "on", "true", "yes":
                setKeepComputerAwake(true, display: false)
                vm.note("Keep computer awake is on: the Mac won't idle-sleep until you turn it off (`/awake off`). The screen can still sleep; `/awake display` keeps it on too.")
            case "":
                vm.note(config.keepComputerAwake
                        ? "Keep computer awake is on\(config.keepDisplayAwake ? ", display included" : ""). `/awake off` turns it off."
                        : "Keep computer awake is off. `/awake on` keeps the Mac from sleeping; `/awake display` keeps the screen on too.")
            default:
                vm.note("Usage: `/awake on|off|display`")
            }

        case .periscope(let arg):
            periscopeCommand(arg, vm: vm)

        case .teach(let arg):
            teachCommand(arg, vm: vm)

        case .packs(let arg):
            packsCommand(arg, vm: vm)

        case .loopUntil(let argument):
            switch LoopUntilRequest.parse(argument, now: loopNow()) {
            case .failure(let error):
                vm.note(error.message, role: .error)
            case .success(let request):
                if let route = config.interactiveOnlyRoute(for: vm.id) {
                    vm.note(Self.interactiveOnlyGoalMessage(route).replacingOccurrences(of: "/goal", with: "/loopuntil"), role: .error)
                    return
                }
                if isServerSwitching?() == true {
                    vm.note("The main model's server is switching models right now — send /loopuntil again once it says the model is ready.")
                    return
                }
                if needsNewWorktree(vm) {
                    sendInNewWorktree(vm, PendingWorktreeSend(text: request.command, attachments: [], prompt: request.command,
                                                              loopUntil: request))
                    return
                }
                runTasks[vm.id] = Task { await runTurn(vm, text: request.command, loopUntil: request) }
            }

        case .goalResume:
            guard vm.goalCheckpoint != nil || vm.lastGoal != nil || Self.lastGoal(in: vm.entries) != nil else {
                vm.note("There's no unfinished goal in this chat to resume. Start one with `/goal <what you want done>`.")
                return
            }
            runCommand(.goal(""), vm: vm)

        case .goal(let goal):
            if let route = config.interactiveOnlyRoute(for: vm.id) {
                vm.note(Self.interactiveOnlyGoalMessage(route), role: .error)
                return
            }
            if isServerSwitching?() == true {
                vm.note("The main model's server is switching models right now — send again once it says it's ready.")
                return
            }
            // A bare `/goal` picks the chat's unfinished goal back up (after a
            // Stop, a block the user has since answered, or a failure).
            if goal.isEmpty {
                guard let previous = vm.goalCheckpoint?.goal ?? vm.lastGoal ?? Self.lastGoal(in: vm.entries) else {
                    vm.note("Usage: `/goal <what you want done>` — the agent keeps working, round after round, "
                            + "until it declares the goal complete (or needs you). Stop it any time with ⌘.")
                    return
                }
                runTasks[vm.id] = Task { await runTurn(vm, text: previous, attachments: [], goal: previous, resumingGoal: true) }
                return
            }
            if needsNewWorktree(vm) {
                sendInNewWorktree(vm, PendingWorktreeSend(text: goal, attachments: [], prompt: goal, goal: goal))
                return
            }
            runTasks[vm.id] = Task { await runTurn(vm, text: goal, attachments: [], goal: goal) }
        }
    }

    /// `/compact`: fold the conversation into a summary now, whatever its size.
    private func compactNow(_ vm: SessionVM, focus: String?) async {
        let sessionID = vm.id
        let generation = beginRun(vm, turn: false)
        defer {
            if isCurrentRun(vm, generation) {
                vm.running = false
                vm.activity = nil
                runTasks[sessionID] = nil
                reconcileKeepAwake()
                // (A background agent may have finished meanwhile.)
                if !Task.isCancelled { continueAfterBackgroundAgents(vm) }
            }
        }
        switch await compactSession(vm, focus: focus, run: generation) {
        case .nothingYet:
            vm.note("Nothing to compact yet.")
        case .noModel:
            vm.note(LLMError.noModel.errorDescription ?? "No model configured.", role: .error)
        case .alreadyCompact(let tokens):
            vm.note("The conversation is already as compact as it gets (~\(tokens.formatted()) tokens).")
        case .failed:
            vm.note("Compaction failed: the model did not return a summary. Nothing was changed.", role: .error)
        case .compacted(let removed, let before, let after):
            let text = "Compacted \(removed) messages: ~\(before.formatted()) → ~\(after.formatted()) tokens."
            vm.note(text)
            log.recordItem(sessionID, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
        }
    }

    enum CompactOutcome {
        case nothingYet, noModel, alreadyCompact(Int), failed
        case compacted(removed: Int, before: Int, after: Int)
    }

    /// Fold the older part of a session's conversation into a summary now,
    /// whatever its size. Shared by `/compact` and a goal round that overflowed.
    /// Leaves the session's running state alone. `run` is the generation of the run this compaction belongs to
    /// (a `/compact` run, or the turn that overflowed), when it is known: the route is remembered for that run
    /// (see `runRoute`), and only for it.
    private func compactSession(_ vm: SessionVM, focus: String?, run: Int? = nil) async -> CompactOutcome {
        let sessionID = vm.id
        if transcripts[sessionID] == nil { await hydrateAwaited(vm) }
        let messages = transcripts[sessionID] ?? []
        guard messages.contains(where: { $0.role == .user }) else { return .nothingYet }
        guard let profile = await resolveRoute(sessionID: sessionID) else { return .noModel }
        // So the Active Agents list says which model the compaction is on, like a turn's (see `runRoute`).
        if let run { noteRunRoute(vm, run, profile) }
        let prompt = systemPrompts[sessionID] ?? basePrompt
        let before = TokenEstimate.request(systemPrompt: prompt, messages: messages)
        guard let plan = Compaction.plan(usedTokens: before, limit: contextLimit(for: sessionID),
                                         transcript: messages, force: true) else {
            return .alreadyCompact(before)
        }
        vm.activity = "Compacting conversation…"
        // A compaction Force Stop let go of doesn't wipe the label of whatever the chat does next.
        let generation = vm.runGeneration
        defer { if isCurrentRun(vm, generation) { vm.activity = nil } }
        let client = ProviderClients.make(profile)
        guard let summary = await Compaction.summarize(client: client, plan: plan,
                                                       model: profile.model, focus: focus),
              !Task.isCancelled else {
            return .failed
        }
        let newMessages = [LLMMessage(role: .system, content: Compaction.summaryHeader + summary)] + plan.toKeep
        applyCompaction(sessionID: sessionID, plan: plan, summary: summary, newMessages: newMessages)
        let after = TokenEstimate.request(systemPrompt: prompt, messages: newMessages)
        return .compacted(removed: plan.toSummarize.count, before: before, after: after)
    }

    /// The most recent `/goal` text in a timeline (display form "🎯 /goal …"),
    /// so a bare `/goal` can resume it even after a relaunch.
    /// The notice a forgotten goal leaves (the banner's ✕): the transcript scan for a goal to resume stops there.
    static let goalForgottenNotice = "Goal forgotten"

    static func lastGoal(in entries: [ChatEntry]) -> String? {
        for entry in entries.reversed() {
            guard case .message(let body) = entry.kind else { continue }
            // The latest goal already finished: nothing to resume.
            if body.role == .notice, body.text.hasPrefix("✅ Goal complete") || body.text.hasPrefix(goalForgottenNotice) {
                return nil
            }
            guard body.role == .user else { continue }
            for prefix in ["🎯 /goal (resuming) ", "🎯 /goal "] where body.text.hasPrefix(prefix) {
                let goal = String(body.text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return goal.isEmpty ? nil : goal
            }
        }
        return nil
    }

    // MARK: - Turns

    /// Resume a blocked/failed (or skipped) queue task in its own chat. When
    /// the queue is idle this works just that task, unattended, and stops;
    /// when the queue is running it goes next in line. Either way it runs
    /// through the one queue runner, so two tasks never run at once.
    public func resumeTask(_ taskID: String) {
        guard let task = queue.task(taskID), task.status != .running else { return }
        if let sid = task.sessionID, let vm = sessions.first(where: { $0.id == sid }) {
            // An archived chat's timeline was released: load it before anything
            // (a notice, the next turn) lands in it.
            hydrate(vm)
            selectedID = sid
            queueFollowedSession = sid
        }
        startQueue(only: taskID)
    }

    // MARK: - Driving the phases

    /// A turn began: open the planning phase. `prompt` is what the model is
    /// asked (the raw text; a goal's kickoff), so the estimator classifies the
    /// same thing the model sees.
    private func phasesBegin(_ vm: SessionVM, prompt: String) async {
        guard vm.phasesEnabled else { return }
        // The project's size feeds the estimate. Counted off the main thread (and kept for a minute): walking a
        // big project here froze the window at the start of every turn.
        var files = 0
        if let root = projectContext?.root {
            if let known = ProjectFileCount.recentCount(root) {
                files = known
            } else {
                files = await ProjectFileCount.countCached(root)
            }
        }
        // Whether the turn shows the plan card: always, when the user wants every turn planned; otherwise
        // only once the work turns out to be planned (`markPlanned`). The phases themselves still run
        // underneath — they time the turn and feed the prompt history.
        vm.turnPlanned = config.turnStyle == .alwaysPlan
        var state = TurnPhaseState(loopbackCap: phaseLoopbackCap)
        phaseRunner.begin(&state, prompt: prompt, projectFiles: files)
        vm.turnPhase = state
    }

    /// The turn turned out to be planned work — the agent wrote a step list or proposed a plan, or it is a goal
    /// or a queue task: from here it shows the plan card. A question or a small task never gets here, and is
    /// simply answered. "Just talk" keeps the card away whatever happens.
    private func markPlanned(_ vm: SessionVM, longRunning: Bool = false) {
        guard longRunning || config.turnStyle != .conversational, !vm.turnPlanned else { return }
        vm.turnPlanned = true
    }

    /// Keep what a prompt carried on disk, so the prompt history can open it again.
    private func keep(_ items: [MessageAttachment]) -> [AttachmentReference]? {
        items.isEmpty ? nil : items.map { attachments.reference($0) }
    }

    /// The same, hashed and written on a background thread: a prompt that carries pictures or PDFs is megabytes,
    /// and keeping them used to hold up the main thread as the message was sent.
    func keepOffMain(_ items: [MessageAttachment]) async -> [AttachmentReference]? {
        guard !items.isEmpty else { return nil }
        let store = attachments
        return await Task.detached(priority: .userInitiated) { items.map { store.reference($0) } }.value
    }

    /// The to-do list, when it is this turn's and not one left over from an earlier request.
    private func currentPlan(_ vm: SessionVM) -> [TodoItem] { vm.planIsCurrent ? vm.todos : [] }

    /// The plan settled: first todo list of the turn, or the first paragraph
    /// when the answer has none. Estimates from scope-so-far + history, moves
    /// to execution with the green working badge.
    private func phasesPlanSettled(_ vm: SessionVM) {
        guard var state = vm.turnPhase, state.phase == .planning else { return }
        // What settles a plan, in order of preference: the todo list the
        // model wrote, its proposed plan, or the first paragraph it streamed.
        let steps = currentPlan(vm)
        let plan: String?
        if !steps.isEmpty {
            plan = steps.map { "• \($0.content)" }.joined(separator: "\n")
        } else if let proposed = vm.proposedPlan {
            plan = proposed
        } else {
            plan = nil
        }
        let draftText: String
        if let plan {
            draftText = plan
        } else {
            // First paragraph of the streamed answer, as the de-facto plan.
            let first = vm.entries.reversed().compactMap { $0.message }.first { $0.role == .assistant }
            draftText = first.map { String($0.text.split(separator: "\n", omittingEmptySubsequences: true).first ?? "") } ?? ""
        }
        phaseRunner.planSettled(&state, plan: draftText, stepsPlanned: max(steps.count, 1))
        vm.turnPhase = state
        if vm.turnPlanned, let eta = state.etaSeconds {
            vm.activity = "Planning done — estimated \(TurnPhaseState.phrase(eta)). Executing…"
        }
    }

    /// The answer's first paragraph settled the plan (no todo list this turn).
    private func phasesPlanFromProse(_ vm: SessionVM) {
        guard vm.turnPhase?.phase == .planning, currentPlan(vm).isEmpty else { return }
        phasesPlanSettled(vm)
    }

    /// A step landed (a tool finished): stamped into the working badge's log.
    private func phasesStep(_ vm: SessionVM, text: String) {
        guard var state = vm.turnPhase, state.phase == .execution || state.phase == .planning else { return }
        state.addStep(text)
        vm.turnPhase = state
    }

    /// Files changed: the scope grew a little; keep the count for evidence.
    private func phasesFilesChanged(_ vm: SessionVM, count: Int) {
        guard var state = vm.turnPhase, count > state.filesChanged else { return }
        state.filesChanged = count
        vm.turnPhase = state
    }

    /// The plan grew mid-execution (more todo items appeared): nudge the
    /// estimate up, gently.
    private func phasesRefineIfGrew(_ vm: SessionVM) {
        guard var state = vm.turnPhase, state.phase == .execution, !vm.todos.isEmpty else { return }
        let before = state.etaSeconds
        phaseRunner.refine(&state, stepsPlanned: vm.todos.count)
        vm.turnPhase = state
        if vm.turnPlanned, let before, let after = state.etaSeconds, after > before * 1.15 {
            vm.activity = "The plan grew to \(vm.todos.count) steps — estimate now \(TurnPhaseState.phrase(after))."
        }
    }

    /// Validation: check the outcome against the plan the turn set out with,
    /// gather evidence from what the turn already produced, and pass or loop
    /// back. Called when the engine run ends.
    private func phasesValidate(_ vm: SessionVM, result: RunResult?) {
        guard var state = vm.turnPhase, state.phase == .execution else { return }
        // The turn's closing words: the run's last reply, or the newest
        // assistant message in the timeline (the run result isn't always in
        // hand here — a queued task's loop reports through the timeline).
        let reply = result?.lastReplyText
            ?? vm.entries.reversed().compactMap { $0.message }.first { $0.role == .assistant }?.text
            ?? ""
        let failures = Self.validationFailures(state: state, reply: reply)
        if let failure = failures.first {
            // The run is over by the time it is validated, and nothing here starts another: saying "executing
            // again to fix it" (as this once did) left the card on a pulsing "Executing" that never ended and the
            // prompt's history row on "working". Finish, and say plainly what didn't pass — the user decides
            // whether to send it back.
            state.lastValidationFailure = failure
            state.addEvidence(.init(kind: .note, title: "Validation warning", detail: failure))
            state.beginResults(summary: "Finished, but a check didn't pass: \(failure). Ask the agent to look again if that matters here.")
            vm.turnPhase = state
            phasesFinish(vm, completed: false)
            return
        }
        // Passed: evidence from the turn's own work.
        gatherEvidence(vm, into: &state, reply: reply)
        let steps = currentPlan(vm)
        let outcome = notePlan(steps, of: vm, in: &state)
        if steps.isEmpty {
            state.beginResults(summary: "Validated: the reply matches what was asked.")
        } else if WorkPlan.isDone(steps) {
            state.beginResults(summary: "Validated against the plan: \(outcome).")
        } else {
            state.beginResults(summary: outcome + ".")
        }
        vm.turnPhase = state
        phasesFinish(vm, completed: true)
    }

    /// How the turn leaves its plan, in a few words. When it ended with steps open, the results say how many, and which.
    /// (Not while its background agents work: the steps are in their hands, and the plan goes on.)
    private func notePlan(_ steps: [TodoItem], of vm: SessionVM, in state: inout TurnPhaseState) -> String {
        let left = WorkPlan.open(steps)
        let agentsWork = !vm.runningBackgroundJobs.isEmpty
        state.stepsOpen = left.isEmpty || agentsWork ? nil : left.count
        guard !left.isEmpty else { return WorkPlan.headline(steps, live: false) }
        if agentsWork {
            return WorkPlan.headline(steps, live: true) + " when the turn ended, with background agents still working"
        }
        state.addEvidence(.init(kind: .note, title: "Open in the plan",
                                detail: left.map { "\($0.number). \($0.step.content)" }.joined(separator: "\n")))
        return WorkPlan.headline(steps, live: false)
    }

    /// What the turn's own timeline can already prove, so validation has
    /// something to show even when the model wrote no summary: screenshots it
    /// took, files it changed, checks it ran.
    private func gatherEvidence(_ vm: SessionVM, into state: inout TurnPhaseState, reply: String) {
        // Screenshots the turn took are the best evidence there is.
        for entry in vm.entries.reversed().prefix(80) {
            guard let tool = entry.tool, tool.isFinished, tool.isOk == true else { continue }
            if !tool.clips.isEmpty {
                state.addEvidence(.init(kind: .screenshot, title: "Video of the result",
                                        detail: "recorded in this turn — see the video card above"))
                break
            }
            if tool.name == "screenshot", !tool.images.isEmpty {
                state.addEvidence(.init(kind: .screenshot, title: "Screenshot of the result",
                                        detail: "captured during validation — see the screenshot card above"))
                break
            }
        }
        if state.filesChanged > 0 {
            let names = vm.changedFiles.prefix(5).map { $0.url.lastPathComponent }.joined(separator: ", ")
            state.addEvidence(.init(kind: .file, title: "\(state.filesChanged) file\(state.filesChanged == 1 ? "" : "s") changed",
                                    detail: names))
        }
        // A reply that lists what it did doubles as a check note.
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            state.addEvidence(.init(kind: .check, title: "The model's closing summary",
                                    detail: String(trimmed.prefix(600))))
        }
    }

    /// A turn ended without reaching validation (cancelled, or an error the
    /// phases never saw): close the phases out honestly.
    private func phasesAbandon(_ vm: SessionVM, reason: String, completed: Bool) {
        guard var state = vm.turnPhase, state.phase != .results else {
            vm.turnPhase = nil
            return
        }
        if completed {
            gatherEvidence(vm, into: &state, reply: "")
            let steps = currentPlan(vm)
            let outcome = notePlan(steps, of: vm, in: &state)
            state.beginResults(summary: steps.isEmpty || WorkPlan.isDone(steps) ? reason : "\(reason) \(outcome).")
        } else {
            state.addStep(reason)
        }
        vm.turnPhase = state
        phasesFinish(vm, completed: completed)
    }

    /// The turn is over: record the duration in the cache, stamp the prompt
    /// history row, and keep the results card until the next turn begins.
    private func phasesFinish(_ vm: SessionVM, completed: Bool) {
        guard let state = vm.turnPhase else { return }
        phaseRunner.recordCompletion(state)
        recordTurnOutcome(vm, turnID: state.turnID,
                          outcome: completed ? .completed(evidence: state.evidence.count)
                                             : (state.lastValidationFailure != nil ? .failed(reason: state.lastValidationFailure!)
                                                                                  : .stopped))
        // The multitenant cache: the duration goes up to Guardian when the
        // user is signed in (silent on failure — the local cache has it).
        if let kind = state.taskKind, let start = state.startedAt,
           state.phase == .results || state.lastValidationFailure != nil {
            let seconds = (state.finishedAt ?? Date()).timeIntervalSince(start)
            guardianEtaPush?(kind.rawValue, state.scopeScale, seconds)
        }
        // The next turn starts fresh; keep this one's card visible until then.
        vm.turnPhase = state
    }

    /// Set by AppModel: pushes finished-turn durations to Guardian's shared
    /// ETA cache when signed in.
    @ObservationIgnored public var guardianEtaPush: (@Sendable (String, Double, Double) -> Void)?

    // MARK: Prompt history

    private func recordTurnOutcome(_ vm: SessionVM, turnID: String, outcome: SessionVM.PromptRecord.Outcome) {
        guard let index = vm.promptHistory.lastIndex(where: { $0.turnID == turnID }) else { return }
        vm.promptHistory[index].outcome = outcome
        // The turn's wall-clock, for the timeline row.
        if let state = vm.turnPhase, let start = state.startedAt {
            vm.promptHistory[index].duration = (state.finishedAt ?? Date()).timeIntervalSince(start)
        }
        // Mirror into the durable ledger with the turn's wall-clock and what
        // it produced. The phases' finishedAt is the honest end of the turn.
        var duration: TimeInterval?
        if let state = vm.turnPhase, let start = state.startedAt {
            duration = (state.finishedAt ?? Date()).timeIntervalSince(start)
        }
        promptHistory.finish(turnID: turnID,
                             outcome: PromptHistoryRecord.Outcome(outcome),
                             duration: duration,
                             changedFiles: vm.changedFiles.map { $0.url.lastPathComponent },
                             model: config.storedRoute(for: vm.id).map(effective)?.model)
    }

    /// Which surface of the app a chat's prompts belong to in the ledger.
    private func promptMode(for vm: SessionVM) -> PromptHistoryRecord.Mode {
        if vm.isAgent { return .agent }
        if queueSessions[vm.id] != nil { return vm.historyBucket == .code ? .code : .chat }
        return vm.historyBucket == .code ? .code : .chat
    }
    /// Should validation fail this turn? Pure so tests can drive it. Checks
    /// what the harness can see on its own — the plan's steps against what
    /// happened — never the model's word alone.
    static func validationFailures(state: TurnPhaseState, reply: String) -> [String] {
        var failures: [String] = []
        // A turn that ended in an error message didn't complete its work. Only the closing line counts for the
        // loose markers: a reply that explains an error it fixed, or quotes one, mentions "error:" too.
        let closing = reply.components(separatedBy: "\n")
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?
            .trimmingCharacters(in: .whitespaces) ?? ""
        if closing.hasPrefix("Error:") || closing.lowercased().hasPrefix("error: ") {
            failures.append("the reply ends with an error")
        } else if let marker = ["Traceback (most recent call last)", "Build FAILED"].first(where: { closing.contains($0) }) {
            failures.append("the reply ends with an error (\(marker))")
        }
        // An empty reply after executing is not an answer.
        if reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, state.plan != nil || state.filesChanged > 0 {
            failures.append("the turn ended without a summary")
        }
        return failures
    }

    /// What stopped a turn before its work was done, for its plan card; nil for one that ended by itself.
    static func cutShort(_ result: RunResult) -> String? {
        if result.hitIterationLimit { return "Paused at the turn cap." }
        if result.stalled { return "Stopped: the same calls kept giving the same result." }
        guard let gap = result.unfinished else { return nil }
        switch gap {
        case .cutOff: return "Stopped short: the reply hit the model's output limit."
        case .announced, .unreadableToolCall:
            return "Stopped short: the agent said what it would do next but didn't do it."
        case .silent: return "Stopped short: the model stopped answering in the middle of the work."
        }
    }

    /// `automatic`: the chat carries on by itself (see `continueAfterBackgroundAgents`).
    func runTurn(_ vm: SessionVM, text: String, attachments: [MessageAttachment] = [],
                 goal: String? = nil, loopUntil: LoopUntilRequest? = nil,
                 modelText: String? = nil, resumingGoal: Bool = false,
                 automatic: Bool = false) async {
        let sessionID = vm.id
        let continuousTask = goal ?? loopUntil?.task
        // (A naming request already talking to the model stops: it never runs beside the chat's own turn.)
        let generation = beginRun(vm, automatic: automatic)
        // What the turn starts from, to tell afterwards whether it changed files or finished its step list.
        let began = Date()
        let editsBefore = vm.fileEdits.count
        let planDoneBefore = Self.stepListDone(vm.todos)
        // What it has to do with the plan the last turn worked on. Anything else the user asks is new work, and a list left
        // over from before is none of its business (unless the agent takes it up again).
        let takesPicture = shotRuns[sessionID] != nil
        let planWasCurrent = vm.planIsCurrent
        let plan = planPart(vm, text: text, isGoal: continuousTask != nil, resumingGoal: resumingGoal, automatic: automatic)
        vm.beginPlan(plan)
        // While it runs, what the user sends goes into this turn (see `steer`).
        vm.acceptsSteering = true
        // How the turn ended, for what was sent into it and never read: a turn that ended by itself sends it next.
        var endedByItself = true
        // The prompt's attachments as kept on disk, for its bubble.
        var kept: [AttachmentReference]?
        // A new prompt begins a new turn: fresh phases, a fresh prompt-history row. A resumed goal
        // (a blocked queue task picked back up) keeps its row and continues the same turn.
        if !resumingGoal {
            await phasesBegin(vm, prompt: modelText ?? continuousTask ?? text)
            let record = SessionVM.PromptRecord(text: text, turnID: vm.turnPhase?.turnID)
            vm.promptHistory.append(record)
            // Signed into Guardian: the prompt goes to the account's history.
            if let guardianSync { guardianSync(record, sessionID) }
            // The durable ledger (every mode), with attachments carried in.
            kept = await keepOffMain(attachments)
            promptHistory.add(.init(chatID: sessionID, chatTitle: vm.title,
                                    mode: promptMode(for: vm), text: text,
                                    turnID: vm.turnPhase?.turnID,
                                    attachments: attachments.map { $0.name },
                                    attachmentFiles: kept))
            // A goal or timed improvement loop is planned work from its first round.
            if continuousTask != nil { markPlanned(vm, longRunning: true) }
        }
        defer {
            // Force Stop already let this run go and reset the chat, which may be working on something new by now.
            if isCurrentRun(vm, generation) {
                settlePlan(vm, since: began, finished: endedByItself && !pausedTurns.contains(sessionID),
                           tookPicture: takesPicture, wasCurrent: planWasCurrent)
                endRun(vm)
                log.touch(sessionID)
                vm.updatedAt = .now
                resortSessions()
                if vm.worktree != nil {
                    Task { [weak self] in await self?.refreshWorktreeStatus(vm) }
                }
                vm.acceptsSteering = false
                settleLeftoverSteering(vm, sendNow: endedByItself)
                // (Not over work the user has just stopped.)
                if automatic, endedByItself { reconsiderGoalScreenshot(vm, searchingSince: began) }
                // A background agent that finished while the turn wrote its last reply: nobody else hands its report
                // over. (Nothing happens when a message just sent has started the next turn.)
                if endedByItself { continueAfterBackgroundAgents(vm) }
            }
        }

        do {
            // Force Stop let the run go while it was still getting ready (counting the project, keeping the
            // pictures): its prompt never reached the chat, so it goes back to the box rather than vanish.
            guard isCurrentRun(vm, generation) else {
                if !resumingGoal {
                    returnToBox(loopUntil?.command ?? (goal != nil ? "/goal \(text)" : text), attachments: attachments, in: vm)
                }
                throw CancellationError()
            }
            // What stopped the work before it was done, nil when it finished (a goal only when it completed).
            let cutShort: String?
            if let loopUntil {
                try await runLoopUntil(vm, request: loopUntil, generation: generation)
                cutShort = nil
                offerGoalScreenshot(vm, goal: loopUntil.task, since: vm.workBegan ?? began, generation: generation)
            } else if let goal {
                switch try await runGoal(vm, goal: goal, resuming: resumingGoal, generation: generation) {
                case .complete: cutShort = nil
                case .blocked(let why): cutShort = "Paused — the agent needs you: \(why)"
                case .stopped: cutShort = "Stopped before finishing."
                }
            } else {
                let result = try await turn(vm, generation: generation, modelText: modelText ?? text, displayText: text,
                                            attachments: attachments, kept: kept, plan: plan)
                cutShort = Self.cutShort(result)
                // (A goal does this where it finishes, and the run that takes the picture has its own end.)
                if cutShort == nil, !automatic, !takesPicture {
                    offerGoalScreenshot(vm, goal: text, since: vm.workBegan ?? began, generation: generation, isGoal: false)
                }
            }
            // Stopped after its closing reply, while it only settled its plan or took a picture: the turn is as finished as
            // it was, but Stop still means that nothing more happens by itself.
            if Task.isCancelled { endedByItself = false }
            // How to go on is the user's to say: background agents finishing don't start the chat again.
            if cutShort != nil || Task.isCancelled, isLive(vm) { pausedTurns.insert(sessionID) }
            // The engine run ended: validate what happened. Only a turn that
            // got as far as executing validates; a stopped one is closed out.
            if let cutShort {
                // Mid-work, whatever it said last: the card says why it ended instead of calling it validated. (A
                // resumed goal may carry the card of an earlier turn that did finish: that one stays as it is.)
                if let state = vm.turnPhase, state.phase != .results {
                    phasesAbandon(vm, reason: cutShort, completed: false)
                }
            } else if vm.turnPhase?.phase == .execution {
                phasesValidate(vm, result: nil)
            } else if let state = vm.turnPhase, state.phase == .planning {
                // Never got a plan (the model only asked a question): the
                // prose is its plan; go straight to results.
                phasesPlanFromProse(vm)
                phasesValidate(vm, result: nil)
            }
            // Only work that finished merges by itself: a goal the model declared complete, or a turn that passed
            // validation (a resumed goal may carry an earlier turn's phase card, so its verdict is the goal's own).
            // (And not after a Stop, also when only the picture was missing. Taking that picture later doesn't make up for the
            // Stop, nor for a check that failed.)
            let finished = cutShort == nil
            if finished, !takesPicture, !Task.isCancelled, continuousTask != nil || vm.turnPhase?.lastValidationFailure == nil {
                autoMergeAfterTurn(vm)
            }
            // The chat's name may want to follow what the turn did.
            chatTurnFinished(vm, editsBefore: editsBefore, goal: continuousTask,
                             goalCompleted: continuousTask != nil && finished,
                             planCompleted: !planDoneBefore && Self.stepListDone(vm.todos))
        } catch is CancellationError {
            endedByItself = false
            guard isCurrentRun(vm, generation) else { return }
            if isLive(vm) { pausedTurns.insert(sessionID) }
            phasesAbandon(vm, reason: "Stopped before finishing.", completed: false)
            vm.endStreaming()
            let text = goal != nil ? "Stopped. The goal was not finished — send `/goal-resume` (or click Resume Goal) to pick it back up where it left off." : "Stopped."
            vm.note(text)
            log.recordItem(sessionID, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
        } catch {
            endedByItself = false
            guard isCurrentRun(vm, generation) else { return }
            if Task.isCancelled {
                if isLive(vm) { pausedTurns.insert(sessionID) }
                phasesAbandon(vm, reason: "Stopped before finishing.", completed: false)
                vm.endStreaming()
                vm.note("Stopped.")
                log.recordItem(sessionID, kind: "notice", text: "Stopped.", toolName: nil, argSummary: nil, output: nil, isError: false)
                return
            }
            let message = PlanCatalog.explainChatError(error, route: config.provider(for: sessionID)) ?? Self.describe(error)
            Log.session.error("chat \(sessionID, privacy: .public): turn failed: \(message, privacy: .private)")
            phasesAbandon(vm, reason: message, completed: false)
            vm.endStreaming()
            vm.note(message, role: .error)
            log.recordItem(sessionID, kind: "error", text: message, toolName: nil, argSummary: nil, output: nil, isError: true)
            noteUnseenError(vm)
            banner = message
            awsSignInProfile = Self.expiredAWSProfile(for: error, route: config.provider(for: sessionID))
        }
    }

    /// What a turn with `text` has to do with the chat's plan.
    private func planPart(_ vm: SessionVM, text: String, isGoal: Bool, resumingGoal: Bool,
                          automatic: Bool) -> SessionVM.PlanPart {
        if automatic {
            // (Its background agents finished. They may have been the user's side question: a plan nobody has said yes to
            // yet isn't begun because of them.)
            return vm.planMayBeMeant ? .carriesOn : .takesUp
        }
        if resumingGoal { return .carriesOn }
        return !isGoal && Compaction.isGoAhead(text) ? .takesUp : .setsAside
    }

    /// The turn is over: what it leaves of a plan it wasn't about. A picture changes nothing about it, and neither does a
    /// question in between; other work does.
    private func settlePlan(_ vm: SessionVM, since began: Date, finished: Bool, tookPicture: Bool, wasCurrent: Bool) {
        if tookPicture {
            if wasCurrent { vm.beginPlan(.takesUp) }
        } else if let edit = vm.fileEdits.last, edit.at >= began {
            vm.workedBesidePlan(finished: finished)
        }
    }

    /// A step list with every step done.
    static func stepListDone(_ todos: [TodoItem]) -> Bool {
        !todos.isEmpty && todos.allSatisfy { $0.status == .completed }
    }

    /// Why the queue won't start on the main model.
    static func interactiveOnlyQueueMessage(_ route: ProviderProfile) -> String {
        "\(routeLabel(route)) is for interactive use only under its plan's terms, so the queue won't run on it. Make another model primary for unattended work."
    }

    /// Why `/goal` won't start on the main model (a goal keeps working without the user).
    static func interactiveOnlyGoalMessage(_ route: ProviderProfile) -> String {
        "\(routeLabel(route)) is for interactive use only under its plan's terms, so /goal — which keeps working without you — won't run on it. Make another model primary for unattended work."
    }

    /// The AWS CLI profile to sign in again when `error` means a Bedrock route's sign-in ran out or was
    /// refused; nil for anything else. A Bedrock client marks exactly those refusals permanent with a
    /// 401/403 (a missing model or a busy service are not), so on a route that signs in with an AWS
    /// profile the remedy is always "sign in again" — and one click, not a cryptic error.
    static func expiredAWSProfile(for error: Error, route: ProviderProfile?) -> String? {
        guard let route, route.kind == .bedrock, let profile = route.awsProfile, !profile.isEmpty,
              case LLMError.rejected(let status, _, _, let permanent) = error,
              permanent, status == 401 || status == 403 else { return nil }
        return profile
    }

    /// `/loopuntil`: keep making and checking improvements until an absolute wall-clock deadline. Unlike a goal, the
    /// model's completion/blocked markers never finish it. The deadline also cancels the round already in flight.
    private func runLoopUntil(_ vm: SessionVM, request: LoopUntilRequest, generation: Int) async throws {
        guard isCurrentRun(vm, generation) else { throw CancellationError() }
        let startedAt = loopNow()
        var state = SessionVM.GoalState(text: request.task, round: 1, started: startedAt, deadline: request.deadline)
        vm.goal = state
        defer {
            if isCurrentRun(vm, generation) {
                vm.goal = nil
                vm.activity = nil
                vm.retry = nil
                vm.clearReasoning()
                vm.endStreaming()
            }
        }
        func notice(_ text: String, error: Bool = false) {
            vm.note(text, role: error ? .error : .notice)
            log.recordItem(vm.id, kind: error ? "error" : "notice", text: text, toolName: nil,
                           argSummary: nil, output: nil, isError: error)
        }
        notice("🔁 Improving until \(request.deadline.formatted(date: .omitted, time: .shortened)) "
               + "(\(request.timeExpression)). The model saying it is done does not end the loop; ⌘. stops it.")

        var round = 1
        var kickedOff = false
        var hitLimit = false
        var lastError: String?
        var circles: CircleWatch?
        var errorsInARow = 0
        var emptyInARow = 0
        while loopNow() < request.deadline {
            if Task.isCancelled { throw CancellationError() }
            guard sessions.contains(where: { $0 === vm }), isCurrentRun(vm, generation) else { throw CancellationError() }
            if let route = config.interactiveOnlyRoute(for: vm.id) {
                // A route changed mid-loop can't silently become unattended work under an interactive-only plan.
                throw LoopUntilRouteError(reason: Self.interactiveOnlyGoalMessage(route)
                    .replacingOccurrences(of: "/goal", with: "/loopuntil"))
            }
            let now = loopNow()
            let modelText = kickedOff
                ? LoopUntilProtocol.continuation(request, round: round, now: now,
                                                 hitIterationLimit: hitLimit, error: lastError)
                : LoopUntilProtocol.kickoff(request)
            let displayText = kickedOff
                ? "↻ loop round \(round) · \(LoopUntilProtocol.remaining(request.deadline, now: now)) left"
                : request.command
            do {
                let result = try await timedTurn(vm, generation: generation, modelText: modelText,
                                                 displayText: displayText, attachments: [], circles: circles,
                                                 plan: kickedOff ? .carriesOn : .setsAside, deadline: request.deadline)
                // The timer cancelled the current engine run and its partial transcript was salvaged by `turn`.
                guard let result else { break }
                kickedOff = true
                hitLimit = result.hitIterationLimit
                circles = result.hitIterationLimit ? result.circles : nil
                lastError = nil
                errorsInARow = 0
                if result.lastReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    emptyInARow += 1
                } else {
                    emptyInARow = 0
                }
                if emptyInARow >= 2 {
                    let wait = min(max(0, goalErrorBackoff(emptyInARow - 1)),
                                   max(0, request.deadline.timeIntervalSince(loopNow())))
                    if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if loopNow() >= request.deadline { break }
                if error is CancellationError { throw CancellationError() }
                if !kickedOff, transcripts[vm.id]?.contains(where: { $0.role == .user && $0.content == modelText }) == true {
                    kickedOff = true
                }
                errorsInARow += 1
                lastError = Self.describe(error)
                let wait = min(max(0.02, goalErrorBackoff(errorsInARow)),
                               max(0, request.deadline.timeIntervalSince(loopNow())))
                notice("Loop round \(round) failed: \(lastError ?? "unknown error")\n"
                       + "Trying again until the requested time (\(Int(wait))s pause).", error: true)
                if case LLMError.overflow = error { _ = await compactSession(vm, focus: nil) }
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            }
            round += 1
            state.round = round
            vm.goal = state
        }
        let completed = max(0, round - 1)
        notice("🔁 Time is up after \(completed) round\(completed == 1 ? "" : "s") — the loop stopped at the requested deadline. "
               + "This is a time limit, not a claim that every improvement is complete.")
    }

    /// Run one round with a timer that cancels only that round's worker. The parent task is still the user's Stop:
    /// a deadline is a normal end, while Stop throws CancellationError through `runTurn`.
    private func timedTurn(_ vm: SessionVM, generation: Int, modelText: String, displayText: String,
                           attachments: [MessageAttachment], circles: CircleWatch?, plan: SessionVM.PlanPart,
                           deadline: Date) async throws -> RunResult? {
        let worker = Task { @MainActor [self] in
            try await turn(vm, generation: generation, modelText: modelText, displayText: displayText,
                           attachments: attachments, circles: circles, plan: plan)
        }
        let timer = Task { @MainActor in
            // Chunk very long deadlines: UInt64 nanoseconds cannot represent centuries, and a wake/sleep still checks
            // the wall clock rather than assuming the timer fired on time.
            while loopNow() < deadline {
                let wait = min(3_600, max(0, deadline.timeIntervalSince(loopNow())))
                do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                catch { return }
            }
            worker.cancel()
        }
        return try await withTaskCancellationHandler {
            do {
                let result = try await worker.value
                timer.cancel()
                return loopNow() >= deadline ? nil : result
            } catch {
                timer.cancel()
                if !Task.isCancelled, loopNow() >= deadline { return nil }
                throw error
            }
        } onCancel: {
            worker.cancel()
            timer.cancel()
        }
    }

    private struct LoopUntilRouteError: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// How a goal loop ends. There is no round cap: only the model's verdict,
    /// the user's Stop, or an error retrying can't fix (thrown) end it.
    public enum GoalOutcome: Equatable, Sendable {
        case complete
        case blocked(String)
        case stopped   // cancelled by the user
    }

    /// `/goal`: run rounds until the model writes GOAL_COMPLETE (or GOAL_BLOCKED),
    /// re-stating the goal every round so it survives compaction.
    @discardableResult
    private func runGoal(_ vm: SessionVM, goal: String, resuming: Bool, generation: Int) async throws -> GoalOutcome {
        vm.lastGoal = goal
        let outcome = try await goalLoop(vm, generation: generation, goal: goal, auto: false, resuming: resuming)
        if outcome == .complete { vm.lastGoal = nil }
        // Stopped between rounds: report it like a Stop mid-round.
        if outcome == .stopped { throw CancellationError() }
        return outcome
    }

    /// The goal loop, interactive (`/goal`) or unattended (`auto`, the task
    /// queue: "decide and move on" wording, and every round reports its
    /// tokens so the queue can log average speed).
    ///
    /// It keeps going round after round until the model declares the goal
    /// complete or blocked. Model outages never end it — the engine retries
    /// those until the server answers. Other errors (a request the server
    /// rejects, an overflow compaction couldn't fix) are retried as a fresh
    /// round after a pause; only `GoalProtocol.maxConsecutiveErrors` of them
    /// in a row end the goal (thrown). Cancellation throws `CancellationError`
    /// or returns `.stopped`.
    /// `generation` is the token of the run the goal belongs to (`beginRun`): once Force Stop has let that run go,
    /// nothing here touches the chat again. It is handed down rather than read here, because the run may already
    /// have been let go while it got this far.
    private func goalLoop(_ vm: SessionVM, generation: Int, goal: String, auto: Bool, resuming: Bool = false,
                          attachments: [MessageAttachment] = []) async throws -> GoalOutcome {
        // Let go before it started: no checkpoint, no round.
        guard isCurrentRun(vm, generation) else { return .stopped }
        // An interactive goal saves its progress every round; resumed, it starts from what it saved.
        let resumeFrom = !auto && resuming ? vm.goalCheckpoint.flatMap { $0.goal == goal ? $0 : nil } : nil
        var checkpoint = auto ? nil : goalCheckpointBegin(vm, goal: goal, from: resumeFrom)
        var checkpointEnd: (status: GoalCheckpoint.Status, reason: String?)? = (.stopped, nil)
        defer { if let checkpoint, isCurrentRun(vm, generation) { goalCheckpointEnd(vm, checkpoint, checkpointEnd) } }
        var state = SessionVM.GoalState(text: goal, round: (resumeFrom?.roundsDone ?? 0) + 1)
        vm.goal = state
        let goalStartedAt = Date()
        // (The Mac stays awake while the chat works: see `needsToStayAwake`.)
        // Queue turns run outside runTurn, so clean up the same flags it does.
        defer {
            if isCurrentRun(vm, generation) {
                vm.goal = nil
                vm.activity = nil
                vm.retry = nil
                vm.clearReasoning()
                vm.endStreaming()
            }
        }

        func report(_ r: Int, _ usage: LLMUsage?) {
            if auto, let taskID = queueSessions[vm.id] {
                queue.recordRound(taskID, round: r, prompt: usage?.promptTokens ?? 0,
                                  completion: usage?.completionTokens ?? 0)
            }
        }
        func notice(_ text: String, error: Bool = false) {
            vm.note(text, role: error ? .error : .notice)
            log.recordItem(vm.id, kind: error ? "error" : "notice", text: text, toolName: nil,
                           argSummary: nil, output: nil, isError: error)
        }

        var round = state.round
        var kickedOff = false        // the kickoff reached the model's transcript
        var hitLimit = false
        // What the last round had already repeated when it used up its steps: the next one goes on counting there, so
        // a circle that runs across rounds is noticed too.
        var circles: CircleWatch?
        var stalledInARow = 0        // rounds stopped for going in circles
        var lastError: String? = nil
        var errorsInARow = 0
        var emptyInARow = 0          // rounds with no reply at all
        var markerMisplaced = false
        while true {
            if Task.isCancelled { return .stopped }
            // The chat was deleted, or Force Stop let this run go, while the last round finished (a cancel can arrive
            // late): no more rounds for a chat that isn't there or isn't this run's any more.
            guard sessions.contains(where: { $0 === vm }), isCurrentRun(vm, generation) else { return .stopped }
            // The primary became an interactive-only plan while the goal ran (the user switched it): no more
            // unattended rounds on it.
            if let route = config.interactiveOnlyRoute(for: vm.id) {
                let why = auto ? Self.interactiveOnlyQueueMessage(route) : Self.interactiveOnlyGoalMessage(route)
                notice(why, error: true)
                checkpointEnd = (.blocked, why)
                return .blocked(why)
            }
            let modelText: String
            let displayText: String
            if !kickedOff {
                if auto {
                    modelText = resuming ? GoalProtocol.resumeAuto(goal) : GoalProtocol.kickoffAuto(goal)
                    displayText = resuming ? "🚀 queue (resuming): \(goal)" : Self.queueKickoffMarker + goal
                } else {
                    modelText = resuming ? (resumeFrom.map(GoalProtocol.resume(from:)) ?? GoalProtocol.resume(goal))
                        : GoalProtocol.kickoff(goal)
                    displayText = resuming ? "🎯 /goal (resuming) \(goal)" : "🎯 /goal \(goal)"
                }
            } else {
                modelText = auto
                    ? GoalProtocol.continuationAuto(goal, round: round, hitIterationLimit: hitLimit, error: lastError,
                                                    markerMisplaced: markerMisplaced, stalled: stalledInARow > 0)
                    : GoalProtocol.continuation(goal, round: round, hitIterationLimit: hitLimit, error: lastError,
                                                markerMisplaced: markerMisplaced, stalled: stalledInARow > 0)
                displayText = lastError == nil ? "↻ round \(round): keep going" : "↻ round \(round): recover and keep going"
            }

            do {
                let result = try await turn(vm, generation: generation, modelText: modelText, displayText: displayText,
                                            attachments: round == 1 ? attachments : [], circles: circles,
                                            plan: kickedOff || resuming ? .carriesOn : .setsAside)
                report(round, result.usage)
                if checkpoint != nil { goalCheckpointRound(vm, &checkpoint!, round: round, reply: result.lastReplyText) }
                kickedOff = true
                errorsInARow = 0
                lastError = nil
                hitLimit = result.hitIterationLimit
                circles = result.hitIterationLimit ? result.circles : nil
                // A message the user sent while the round ended outranks its verdict: they asked for more (or for
                // something else), so the goal goes another round, which reads the message first.
                let steered = steeringInboxes[vm.id]?.hasWaiting == true
                // A round that went in circles gets another go at it; several in a row need the user.
                stalledInARow = result.stalled ? stalledInARow + 1 : 0
                if stalledInARow >= GoalProtocol.maxStalledRounds, !steered {
                    let why = "the same calls kept giving the same result for \(stalledInARow) rounds"
                    if !auto {
                        notice("⏸ Goal paused after \(Date().timeIntervalSince(goalStartedAt).formattedDuration) — \(why).\nSay what to try instead, then send `/goal-resume` to pick it back up.")
                    }
                    checkpointEnd = (.blocked, why)
                    return .blocked(why)
                }
                // A run cut off by the step limit, or stopped going in circles, is mid-work whatever it said.
                let cutOff = result.hitIterationLimit || result.stalled
                if !cutOff, !steered {
                    switch GoalProtocol.status(of: result.lastReplyText) {
                    case .complete:
                        if !auto {
                            notice("✅ Goal complete after \(round) round\(round == 1 ? "" : "s") — elapsed \(Date().timeIntervalSince(goalStartedAt).formattedDuration).")
                        }
                        checkpointEnd = nil
                        // (All of the goal's work counts, also what it did before it was stopped and resumed. A
                        // queue task's chat holds nothing but the task.)
                        let began = resumeFrom?.startedAt ?? (auto && resuming ? .distantPast : goalStartedAt)
                        offerGoalScreenshot(vm, goal: goal, since: began, generation: generation)
                        return .complete
                    case .blocked(let why):
                        if !auto {
                            notice("⏸ Goal paused after \(Date().timeIntervalSince(goalStartedAt).formattedDuration) — the agent needs you: \(why)\nReply, then send `/goal-resume` to pick it back up.")
                        }
                        checkpointEnd = (.blocked, why)
                        return .blocked(why)
                    case .working:
                        break
                    }
                }
                // Named the marker but not where it counts: ask for it plainly.
                markerMisplaced = !steered && !cutOff && GoalProtocol.mentionsMarker(result.lastReplyText)
                // A model that keeps answering with nothing gets a growing
                // pause between rounds instead of a hot loop.
                if result.lastReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !cutOff {
                    emptyInARow += 1
                    if emptyInARow >= 2 {
                        try await Task.sleep(nanoseconds: UInt64(max(0, goalErrorBackoff(emptyInARow - 1)) * 1_000_000_000))
                    }
                } else {
                    emptyInARow = 0
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                // The failed kickoff may still have reached the transcript
                // (work was salvaged): carry on with continuations, not a restart.
                if !kickedOff, transcripts[vm.id]?.contains(where: { $0.role == .user && $0.content == modelText }) == true {
                    kickedOff = true
                }
                markerMisplaced = false
                circles = nil
                errorsInARow += 1
                let why = Self.describe(error)
                if errorsInARow >= GoalProtocol.maxConsecutiveErrors {
                    checkpointEnd = (.failed, why)
                    throw error
                }
                let wait = max(0, goalErrorBackoff(errorsInARow))
                notice("Round \(round) failed: \(why)\nThe goal carries on — trying again in \(Int(wait))s "
                       + "(\(errorsInARow) of \(GoalProtocol.maxConsecutiveErrors - 1) retries).", error: true)
                if let taskID = queueSessions[vm.id] {
                    queue.note(taskID, "Round \(round) failed (\(why.prefix(160))) — retrying.")
                }
                // Too long for the window even after in-run compaction: fold
                // the conversation now so the next round fits.
                if case LLMError.overflow = error { _ = await compactSession(vm, focus: nil) }
                lastError = why
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            round += 1
            state.round = round
            vm.goal = state
        }
    }

    /// One user message → one engine run (which may take many tool steps).
    /// Chats noted as chat-only this launch (see `turn`).
    @ObservationIgnored private var chatOnlyNoticed: Set<String> = []
    /// Agent threads whose last turn did enough to be worth a skill.
    @ObservationIgnored private var agentSkillNudge: Set<String> = []
    /// Automations are owned by the app model; the agent's tools reach them here.
    @ObservationIgnored public var scheduleFromAgent: (@MainActor (Automation) async -> Void)?
    @ObservationIgnored public var scheduledList: (@MainActor () async -> [Automation])?
    @ObservationIgnored public var scheduledCancel: (@MainActor (String) async -> Bool)?
    /// The harness's memory, ahead of the first message to a person. In the message, not the client, so it goes
    /// through the sensitive-data shield with everything else.
    private func guardianContext(for vm: SessionVM) -> String {
        guard vm.person != nil, vm.guardianChatID == nil else { return "" }
        let block = memory.promptBlock()
        return block.isEmpty ? "" : Compaction.notesOpener + "\n\n" + block + Compaction.contextEnd
    }

    private static var guardianHarnessBase: String {
        let address = AppSecrets.keychain.read(service: AppIdentity.KeychainService.guardian, account: "address") ?? ""
        let base = address.isEmpty ? GuardianService.defaultURL : address
        return base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/harness/v1"
    }

    private func personRoute(for vm: SessionVM) -> ProviderProfile? {
        guard let person = vm.person else { return nil }
        var profile = ProviderProfile(kind: .guardian, name: person.displayName,
                                      baseURL: Self.guardianHarnessBase,
                                      model: ProviderProfile.guardianPersonModel(person.id))
        let key = config.apiKey(for: profile)
        profile.apiKey = key.isEmpty ? nil : key
        return profile
    }

    private func bindGuardianChat(_ client: any ProviderClient, vm: SessionVM, profile: ProviderProfile) {
        guard let chat = ProviderClients.guardianChat(in: client) else { return }
        let sessionID = vm.id
        // A different route means a different Guardian chat; the first message recaps.
        let key = profile.model
        let existing = guardianChatRoute[sessionID] == key || guardianChatRoute[sessionID] == nil ? vm.guardianChatID : nil
        guardianChatRoute[sessionID] = key
        chat.bind(chatID: existing) { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self else { return }
                vm.guardianChatID = id
                self.log.updateMeta(sessionID) { $0.guardianChatID = id }
            }
        }
    }
    @ObservationIgnored private var guardianChatRoute: [String: String] = [:]

    /// A word to the agent on the turn after a long one, kept out of the transcript.
    private func agentNudge(for vm: SessionVM) -> String {
        guard vm.isAgent, agentSkillNudge.remove(vm.id) != nil else { return "" }
        return "\n\n[Harness note, not from the user: your previous turn took many tool calls. If that procedure is likely to come up again, capture it as a skill before or after answering this message.]"
    }

    /// The system prompt's Agent mode section.
    static let agentPrompt = """
    --- Agent mode ---
    You are the user's persistent personal agent, not a one-off coding session. This conversation \
    carries on indefinitely: old turns get summarized, so anything worth keeping belongs in memory or a skill.
    - Memory: you sit on top of the harness's general memory — durable facts about the user, the \
    people they work with, their projects and preferences — and it is yours in every conversation. \
    Call `save_memory` without asking whenever you learn a lasting fact. Before asking the user \
    anything, check `read_memory` (all: true reaches further back), and `chat_search` finds what \
    other conversations already established. Assume the memory is there; use it.
    - The harness itself: `harness_info` shows what it has (vault, automations, prompt history, \
    data folder); `vault_add`/`vault_update`/`vault_delete` manage credentials (the user may hand \
    you a secret or a file of them to import — never ask for one already stored); \
    `import_memory` pulls memories in from other installs (OpenClaw, Vision backups) into the \
    general memory so they're available everywhere; `automation_run` fires a scheduled job now.
    - Skills: after finishing a multi-step procedure you'd want to repeat, or when the user corrects how \
    something should be done, save it. Use `create_skill` if you have it, otherwise `propose_skill`. Improve \
    an existing skill rather than adding a near-duplicate. Mention what you saved in one line.
    - Time: use `schedule_task` when the user asks for a reminder or for work later or on a schedule. It \
    shows on their calendar. Never schedule anything they didn't ask for.
    - Be direct and take initiative on what they asked for. Your working folder is your own scratch space; \
    the user can add project folders to this thread.
    """

    // MARK: - Worktrees and per-chat folders

    /// Add folders to one chat, taking effect on its next turn (see `ChatFolders.merge`: one inside the project or a
    /// folder already listed is covered by it). A folder too wide to work in without asking — the whole disk, the home
    /// folder, the system's own — doesn't join, and the chat says why. Returns the folders that were accepted.
    @discardableResult
    public func addFolders(_ urls: [URL], to vm: SessionVM) -> [String] {
        var accepted: [String] = []
        for url in urls {
            if let reason = ChatFolders.refusal(url.path) {
                vm.note(reason)
                continue
            }
            let folder = ChatFolders.normalize(url.path)
            if !accepted.contains(folder) { accepted.append(folder) }
        }
        let folders = ChatFolders.merge(vm.additionalFolders, adding: accepted, project: vm.workspaceURL?.path)
        if folders != vm.additionalFolders {
            vm.additionalFolders = folders
            log.updateMeta(vm.id) { $0.additionalFolders = folders }
        }
        return accepted
    }

    public func removeFolder(_ path: String, from vm: SessionVM) {
        vm.additionalFolders.removeAll { $0 == path }
        let folders = vm.additionalFolders
        log.updateMeta(vm.id) { $0.additionalFolders = folders }
    }

    /// Start a chat in a new worktree cut from `project`.
    @discardableResult
    public func newWorktreeSession(project: URL, title: String) async throws -> SessionVM {
        let ref = try await worktrees.create(from: project, title: title)
        let vm = newSession(cwd: ref.worktreePath)
        vm.worktree = ref
        vm.title = title
        vm.titleSource = .user
        log.upsert(id: vm.id, cwd: ref.worktreePath, title: title, preset: vm.preset.rawValue)
        log.updateMeta(vm.id) {
            $0.worktree = ref
            $0.titleSource = TitleSource.user.rawValue
        }
        vm.worktreeStatus = WorktreeStatus()
        return vm
    }

    public func refreshWorktreeStatus(_ vm: SessionVM) async {
        guard let ref = vm.worktree else { return }
        vm.worktreeStatus = await worktrees.status(of: ref)
    }

    public let worktrees = GitWorktrees()

    /// Which projects give each new code chat its own worktree (tests use their own).
    @ObservationIgnored var worktreePreferences = WorktreePreferences.shared
    /// A chat moved into the worktree made for its first message (the app follows it there).
    @ObservationIgnored var onWorktreeAttached: ((SessionVM) -> Void)?

    /// This message is a code chat's first, and its project uses worktrees (see `AutoWorktree.shouldCreate`).
    func needsNewWorktree(_ vm: SessionVM) -> Bool {
        guard let cwd = vm.cwd else { return false }
        let facts = AutoWorktree.ChatFacts(
            isCodeChat: vm.historyBucket == .code, isAgent: vm.isAgent, hasProject: !cwd.isEmpty,
            inWorktree: vm.worktree != nil,
            hasMessages: vm.hasConversation || !(transcripts[vm.id] ?? []).isEmpty,
            optedOut: vm.worktreeOptOut)
        return AutoWorktree.shouldCreate(projectUsesWorktrees: worktreePreferences.usesWorktrees(cwd), chat: facts)
    }

    /// Make the chat's worktree in the background ("Creating worktree…" above the composer), move the chat into
    /// it, then run the message there. When git can't make one the message waits, with the reason, for the user
    /// to send it in the main checkout, try again, or take it back to edit: it never runs anywhere unasked.
    func sendInNewWorktree(_ vm: SessionVM, _ pending: PendingWorktreeSend) {
        guard let project = vm.workspaceURL else { return }
        let sessionID = vm.id
        vm.worktreeSetup = .creating
        keepWaitingSend(pending, in: vm)
        let git = worktrees
        let branchPrompt = pending.branchPrompt
        runTasks[sessionID] = Task { [weak self] in
            let made: Result<WorktreeRef, Error>
            do { made = .success(try await git.create(from: project, prompt: branchPrompt)) } catch { made = .failure(error) }
            guard let self else { return }
            switch made {
            case .failure(let error):
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                vm.worktreeSetup = .failed(reason: reason, pending: pending)
                runTasks[sessionID] = nil
                // A chat started from Siri, a link or the menu bar isn't on screen: say so, or the message would wait
                // there unseen.
                if selectedID != sessionID {
                    banner = "“\(vm.title)” hasn't started: couldn't create its worktree. \(reason) Open the chat to send it in your checkout, try again, or edit it."
                }
            case .success(let ref):
                vm.worktreeSetup = nil
                guard sessions.contains(where: { $0.id == sessionID }) else {
                    // Deleted or archived while git worked: the fresh worktree holds nothing, so it goes too.
                    // (Archiving leaves the task's entry behind; nothing else would clear it.)
                    runTasks[sessionID] = nil
                    forgetWaitingSend(sessionID)
                    try? await git.cleanUp(ref)
                    return
                }
                attachWorktree(ref, to: vm)
                forgetWaitingSend(sessionID)
                if Task.isCancelled {
                    // Stopped while git worked: the message goes back to the box, its pictures and files included.
                    returnToBox(pending.draft, attachments: pending.attachments, in: vm)
                    runTasks[sessionID] = nil
                    return
                }
                await runTurn(vm, text: pending.text, attachments: pending.attachments, goal: pending.goal,
                              loopUntil: pending.loopUntil, modelText: pending.modelText)
            }
        }
    }

    /// Where the first message waiting on its worktree is kept (see `keepWaitingSend`).
    private func waitingSendURL(_ sessionID: String) -> URL {
        draftsDirectory.appendingPathComponent("\(sessionID).waiting.txt")
    }

    /// Keep the first message waiting on its worktree on disk, beside the chat's draft, until it runs or goes back to
    /// the box. Nothing of it is in the chat's log yet and the composer has let it go, so a quit (or crash) while
    /// "Creating worktree…" shows, or while it waits after a failure, would otherwise lose it. The next launch puts it
    /// back in the chat's box (`restoreWaitingSends`), its pictures and files as their kept lines.
    private func keepWaitingSend(_ pending: PendingWorktreeSend, in vm: SessionVM) {
        let url = waitingSendURL(vm.id)
        let directory = draftsDirectory
        let store = attachments
        let items = pending.attachments
        let draft = pending.draft
        Task { [weak vm] in
            let kept = items.isEmpty ? [] : await Task.detached(priority: .utility) { items.map { store.reference($0) } }.value
            // It ran, or came back to the box, while its pictures were being kept: there is nothing to keep.
            guard let vm, vm.worktreeSetup != nil else { return }
            let text = ComposerLinks.recallText(draft, attachments: kept)
            guard !text.isEmpty else { return }
            // On the drafts' queue, so a `forgetWaitingSend` asked for after this lands after it.
            Self.draftIO.async {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    private func forgetWaitingSend(_ sessionID: String) {
        let url = waitingSendURL(sessionID)
        Self.draftIO.async { try? FileManager.default.removeItem(at: url) }
    }

    /// What a chat says whose first message never went out.
    static let waitingSendNotice = "Not sent: the app quit while the worktree for your message was being made. It is back in the box."

    /// At launch: first messages that were still waiting on their worktree when the app quit go back into their chats'
    /// boxes, ahead of anything the draft held.
    private func restoreWaitingSends() {
        let suffix = ".waiting.txt"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: draftsDirectory.path) else { return }
        for name in names where name.hasSuffix(suffix) {
            let id = String(name.dropLast(suffix.count))
            if let vm = sessions.first(where: { $0.id == id }),
               let text = try? String(contentsOf: waitingSendURL(id), encoding: .utf8), !text.isEmpty {
                let draft = savedDraft(id)
                saveDraft(id, draft.isEmpty ? text : text + "\n\n" + draft)
                // Said in the chat, which is then a used one: it stays, with its message, rather than going as an
                // empty chat does.
                recordNote(Self.waitingSendNotice, in: vm)
            }
            forgetWaitingSend(id)
        }
    }

    /// The chat now works in `ref`: its folder, the stored record, and an engine made afresh for the new folder.
    private func attachWorktree(_ ref: WorktreeRef, to vm: SessionVM) {
        vm.cwd = ref.worktreePath
        vm.worktree = ref
        vm.worktreeStatus = WorktreeStatus()
        log.updateMeta(vm.id) {
            $0.cwd = ref.worktreePath
            $0.worktree = ref
        }
        engines[vm.id] = nil
        engineKeys[vm.id] = nil
        systemPrompts[vm.id] = nil
        onWorktreeAttached?(vm)
    }

    /// After a worktree couldn't be made: run the waiting message in the project folder itself.
    func sendInMainCheckout(_ vm: SessionVM) {
        guard case .failed(_, let pending) = vm.worktreeSetup, runTasks[vm.id] == nil else { return }
        vm.worktreeSetup = nil
        vm.worktreeOptOut = true
        forgetWaitingSend(vm.id)
        runTasks[vm.id] = Task { await runTurn(vm, text: pending.text, attachments: pending.attachments, goal: pending.goal,
                              loopUntil: pending.loopUntil, modelText: pending.modelText) }
    }

    func retryWorktreeSend(_ vm: SessionVM) {
        guard case .failed(_, let pending) = vm.worktreeSetup, runTasks[vm.id] == nil else { return }
        sendInNewWorktree(vm, pending)
    }

    /// Give the waiting message back to the composer: its words, and its pictures and files as their kept lines
    /// (`returnToBox`). A picture the words already name by a line ("Attached image: /…") comes back once, not as a
    /// line and a card.
    func cancelWorktreeSend(_ vm: SessionVM) {
        guard case .failed(_, let pending) = vm.worktreeSetup else { return }
        vm.worktreeSetup = nil
        forgetWaitingSend(vm.id)
        returnToBox(pending.draft, attachments: pending.attachments, in: vm)
    }

    // MARK: - Archive

    /// Move a chat out of the sidebar and into the archive on disk.
    public func archiveSession(_ id: String, reason: String) {
        // Not loaded first: the archive takes the file as it is on disk, with any changes still in memory written
        // ahead of the move (`ConversationLog.releaseForArchive`).
        guard let vm = sessions.first(where: { $0.id == id }), !vm.running else { return }
        let wasAgent = vm.isAgent
        // (What was typed in it and its pinned skills stay with its id: a chat brought back from the archive has them
        // again.)
        boxReturned(vm)
        if boxesInUse[id] != nil { saveBox(for: id) } else { writeBox(id) }
        forgetSessionState(id)
        queue.detachSession(id)
        archive.archive(id, from: log, reason: reason)
        sessions.removeAll { $0.id == id }
        if selectedID == id {
            selectedID = sessions.first { $0.isAgent == wasAgent }?.id
            if let next = selected {
                hydrateAsync(next)
                noteOpened(next)
            }
        }
    }

    /// Bring an archived chat back. Its worktree is gone, so it reopens in the
    /// project it came from.
    public func restoreArchived(_ id: String) {
        guard archive.restore(id, into: log) != nil else { return }
        reload()
        selectedID = id
        if let vm = selected { hydrate(vm) }
        // Archiving kept its unfinished goal (if any): bring the Resume Goal banner back with it.
        loadGoalCheckpoint(for: id)
    }

    public let archive: ChatArchive

    // MARK: - Sending to Guardian

    /// This chat as Markdown, as stored.
    func transcriptMarkdown(of vm: SessionVM) -> String {
        hydrate(vm)
        log.flush()
        return ChatArchive.render(
            title: vm.title, project: vm.projectPath, branch: vm.worktree?.branch,
            rows: log.loadItems(vm.id).map { (kind: $0.kind, text: $0.text, tool: $0.toolName, args: $0.argSummary, output: $0.output) })
    }

    /// Show and keep a line in this chat's transcript.
    func recordNote(_ text: String, in vm: SessionVM, error: Bool = false) {
        // A chat whose timeline isn't in memory (never opened, or let go) shows the line from its log when it is
        // opened; adding it here as well would show it twice then.
        if vm.loaded { vm.note(text, role: error ? .error : .notice) }
        log.recordItem(vm.id, kind: error ? "error" : "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: error)
    }

    /// Deliver a task to a person and bring their answer back to this chat.
    /// Keeps reading after the sheet closes: Guardian's chat streams its reply
    /// on the same request.
    func followGuardianReply(client: GuardianClient, chatID: String, content: String, attachmentIDs: [String],
                             person: GuardianPerson, in vm: SessionVM) {
        Task { [weak self] in
            var reply = ""
            do {
                for try await event in client.sendChatMessage(chatID: chatID, content: content,
                                                              attachmentIDs: attachmentIDs, intent: "task") {
                    switch event {
                    case .text(let delta): reply += delta
                    case .failed(let message): throw GuardianError.server(message)
                    default: break
                    }
                }
                let answer = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                self?.recordNote(answer.isEmpty ? "\(person.displayName) took the task in Guardian." : "\(person.displayName) replied in Guardian:\n\n\(answer)", in: vm)
            } catch {
                self?.recordNote("Sending to \(person.displayName) failed: \((error as? GuardianError)?.errorDescription ?? error.localizedDescription)", in: vm, error: true)
            }
        }
    }

    /// `circles` is what an earlier part of the same work had already repeated (a goal's last round). `plan`: what the turn
    /// has to do with the chat's to-do list.
    private func turn(_ vm: SessionVM, generation: Int, modelText: String, displayText: String,
                      attachments: [MessageAttachment], kept: [AttachmentReference]? = nil,
                      circles: CircleWatch? = nil, plan: SessionVM.PlanPart) async throws -> RunResult {
        let sessionID = vm.id
        // `generation` is the token of the run this turn belongs to. Force Stop lets a stuck run go: what the turn
        // brings back after that (its engine, its transcript, its events) is dropped instead of landing in whatever
        // the chat does next — and a run let go before it even got here doesn't put its prompt in the chat at all.
        guard isCurrentRun(vm, generation) else { throw CancellationError() }
        // A chat whose timeline was released (archived queue chat) or never
        // loaded: bring it back first, so the model keeps its history and a
        // later log resync can't overwrite what's on disk. (A long one is read
        // off the main thread: the other chats keep streaming meanwhile.)
        await hydrateAwaited(vm)
        vm.beginPlan(plan)   // (again: a timeline just read brought the plan back with it)
        // While the run goes, the log gathers this chat's changes for longer when its file is big; its end writes them.
        log.beginTurn(sessionID)
        defer { log.endTurn(sessionID) }
        // Prime the transcript from the display timeline when it's missing: a
        // brand-new session (no entries → empty) or an *archived* queue task
        // whose in-memory transcript was evicted but whose compacted timeline
        // still lives on disk. This happens before the user entry is appended
        // so the current turn's text is not sent twice.
        if transcripts[sessionID] == nil {
            transcripts[sessionID] = vm.entries.isEmpty ? [] : Self.replayMessages(vm.entries)
        }
        let userEntryID = vm.appendMessage(.user, displayText)
        // Already kept for the prompt history (`runTurn`): show those, not a second copy hashed again.
        if let kept, !kept.isEmpty {
            vm.setAttachments(id: userEntryID, kept)
        } else {
            showAttachments(attachments, onMessage: userEntryID, in: vm)
        }
        log.recordItem(sessionID, kind: "user", text: displayText, toolName: nil, argSummary: nil, output: nil, isError: false)
        // A working title immediately (the first line), then the model names
        // the chat properly once it replies — unless the user renamed it.
        if vm.title == "New chat", titleSource(of: vm) == .auto {
            let first = displayText.split(separator: "\n").first.map(String.init) ?? displayText
            let title = String(first.prefix(48))
            if !title.isEmpty { renameSession(sessionID, to: title, source: .auto) }
        }

        // Keep the branch level with origin before work begins (unless the
        // user or the prompt asked us not to).
        await syncGitIfNeeded(vm, prompt: modelText)
        // Fresh adjacent-chats snapshot for the peer tools this turn.
        chatBoxes[sessionID]?.set(chatDirectory(excluding: sessionID))

        // What the turn reads from disk (skills, agent files, the phone-app
        // probe), read on a background thread while the route is resolved.
        async let preparedTurn = prepareTurn(for: vm)
        // Re-read what the server serves right now: the Spark can swap models
        // between turns, and the window/model id must follow.
        // A thread with a Guardian person goes to that person, whatever the main model is.
        let route = vm.person != nil ? personRoute(for: vm) : await resolveRoute(sessionID: sessionID)
        let prepared = await preparedTurn
        guard isCurrentRun(vm, generation) else { throw CancellationError() }
        guard let profile = route else { throw LLMError.noModel }
        // Remembered for the turn's whole run: the Active Agents list says which model this chat is on even if
        // its engine is forgotten mid-run (the main model changing, an idle eviction). See `runRoute`.
        noteRunRoute(vm, generation, profile)
        let window = vm.person != nil ? (profile.contextWindow ?? contextLimit(for: sessionID)) : contextLimit(for: sessionID)
        let thinking = vm.thinking
        let skillState = prepared.skills
        // These routes run on Guardian's side, so this app's tools don't reach them. Once per chat.
        if profile.isGuardianChatOnly, !chatOnlyNoticed.contains(sessionID), vm.person == nil {
            chatOnlyNoticed.insert(sessionID)
            let notice = "`\(profile.name) · \(profile.friendlyModel)` runs through Guardian's chat: it can talk, but it can't use this app's tools, so it won't edit files or run commands here."
            vm.note(notice)
            log.recordItem(sessionID, kind: "notice", text: notice, toolName: nil, argSummary: nil, output: nil, isError: false)
        }
        let unattended = isUnattended(vm)
        // Guardian holds a chat-only route's conversation, so it has nothing to fail over to.
        let backups = profile.isGuardianChatOnly ? [] : backupProfiles(unattended: unattended, excluding: profile.routeID)
        let key = EngineKey(profile: profile, window: window, thinking: thinking, preset: vm.preset,
                            skills: skillState.signature, computerTools: config.computerToolsEnabled,
                            browser: config.browserToolsEnabled && ludworksBrowser != nil,
                            vision: visionOn(for: profile), vault: vault.revision, agents: prepared.agentsStamp,
                            backups: backups, servers: subagentServerEntries,
                            subagentPlaces: min(2, fleet.places(unattended: unattended)), unattended: unattended,
                            folders: vm.additionalFolders, agentMode: vm.isAgent,
                            agentSkills: config.agentSavesSkills, imageLimit: imageLimit(for: profile),
                            devices: deviceBlock(for: vm), integrations: config.configuredIntegrations,
                            waitsOutUsageLimits: config.waitOutUsageLimits,
                            periscope: PeriscopeEngine.discover() != nil,
                            knowledge: config.knowledgeRoots.map(\.path) + [config.knowledgeDefaultPack],
                            stepCap: stepCap(for: vm), shows: showingMeans(for: vm), acts: mayActUnasked(vm))
        if let previous = engineKeys[sessionID], previous.profile.model != profile.model {
            vm.note("The server is now serving `\(profile.model)` (was `\(previous.profile.model)`) — switched to it, \(window.formatted())-token window.")
        }
        let engine: Engine
        if let existing = engines[sessionID], engineKeys[sessionID] == key {
            engine = existing
        } else {
            let client = mainClient(profile, backups: backups, sessionID: sessionID)
            bindGuardianChat(client, vm: vm, profile: profile)
            engine = self.engine(for: sessionID, vm: vm, client: client,
                                 window: window, thinking: thinking, skillState: skillState, unattended: unattended)
            engineKeys[sessionID] = key
        }
        // (The run's remembered route — `runRoute` — stays for the turn's whole run: the engine holding it now
        // doesn't make it redundant, because `resetRouteCache` forgets every engine mid-run and the Active
        // Agents list must still say which model this chat is on. It is cleared when the turn ends.)
        retryRoute[sessionID] = nil
        failoverNoticed.remove(sessionID)
        let input = transcripts[sessionID] ?? []

        // Engine events arrive on a pool thread; hop to main so the
        // timeline is only ever mutated from one place. They go through one
        // ordered buffer that batches the streamed chunks (~30 deliveries a
        // second, not one per token — see `EventCoalescer`).
        let sink = self
        let events = EventCoalescer<EngineEvent>()
        let progress = RunProgress()
        // How the work looks when this is done (see AppTransport+WorkPictures). From here on, so that what the sync above
        // brought in isn't taken for the agent's. (A chat that carries on by itself has what came before to show as well: its
        // background agents did their work then, and nobody has seen it. Not when the user has said Not Now to that.)
        let unseen = autoTurns.contains(sessionID) ? vm.screenshotOffer?.goal ?? plainGoals[sessionID]?.goal : nil
        let before = unseen == nil ? nil : vm.workBegan
        vm.workBegan = before ?? Date()
        let watch = watchWork(vm, generation: generation, request: vm.goal?.text ?? unseen ?? displayText, since: before)
        defer { stopWatching(vm, watch) }
        var toShow: ShowWork.Check?
        if let watch {
            toShow = ShowWork.Check {
                await sink.workOwed(watch, events: events, sessionID: sessionID, generation: generation)
            }
        }
        let result: RunResult
        do {
            let nudged = guardianContext(for: vm) + knowledgeContext(for: vm, text: modelText) + modelText + agentNudge(for: vm)
            result = try await engine.run(messages: input, userText: nudged,
                                          userAttachments: attachments, circles: circles,
                                          plan: vm.todos, carriesOnPlan: vm.planIsCurrent,
                                          mayCarryOnPlan: vm.planMayBeMeant && shotRuns[sessionID] == nil,
                                          progress: progress, toShow: toShow) { event in
                guard let delay = events.push(event) else { return }
                Task { @MainActor in
                    if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                    sink.deliver(events, sessionID: sessionID, generation: generation)
                }
            }
            guard isCurrentRun(vm, generation) else { throw CancellationError() }
            // What the run said last is on screen before the turn is wrapped up.
            deliver(events, sessionID: sessionID, generation: generation)
        } catch {
            guard isCurrentRun(vm, generation) else { throw CancellationError() }
            deliver(events, sessionID: sessionID, generation: generation)
            // Keep what the run already did — tool calls that ran and their
            // results — so the model's memory matches the files on disk and
            // the timeline, instead of rolling back to before the run. (Not for a chat deleted meanwhile: that
            // would hold its whole transcript in memory for nothing.)
            if let salvaged = progress.salvaged {
                if isLive(vm) { transcripts[sessionID] = salvaged }
            } else {
                // The model never saw this message: say so, and keep it out of
                // the replayed conversation (and compaction's counting).
                markUndelivered(vm, entryID: userEntryID)
                // Nor the finished background agents' reports that rode on it: announce them with the next message.
                backgroundPools[sessionID]?.requeue(progress.takenReports)
            }
            vm.endStreaming()
            // A server overflow that still surfaced tells us the real window is
            // smaller than we budgeted — learn it so the gauge and future
            // compaction use the true number.
            if case LLMError.overflow(let limit, _) = error, limit > 0,
               let provider = config.provider(for: sessionID) {
                let ceiling = min(limit, overflowCeiling[provider.routeID] ?? limit)
                if overflowCeiling[provider.routeID] != ceiling {
                    overflowCeiling[provider.routeID] = ceiling
                    routeRevision &+= 1
                }
            }
            vm.retry = nil
            throw error
        }
        vm.retry = nil
        if isLive(vm) { transcripts[sessionID] = result.messages }
        periscopeRecord(vm, profile: profile, result: result)
        vm.lastUsage = result.usage
        // A mask report still waiting for an answer to sit on goes on the turn's last answer.
        if let pending = vm.pendingMask, let answer = vm.currentAnswerID {
            vm.masked[answer] = pending
            vm.pendingMask = nil
        }
        // The footer under the turn's last answer: tokens, speed, timing — kept with it in the log.
        if let stats = result.generation, let answer = vm.currentAnswerID {
            vm.setStats(stats, on: answer)
            log.updateLast(sessionID, kind: "assistant") { $0.stats = stats }
        }
        // How full the context is now: server-reported prompt tokens when
        // available, otherwise a character-based estimate of the whole
        // request (system prompt + transcript).
        let systemPrompt = engines[sessionID]?.systemPrompt ?? basePrompt
        vm.contextUsed = result.lastPromptTokens
            ?? Self.estimateTokens(systemPrompt: systemPrompt, messages: result.messages)
        if result.deniedCount > 0 {
            vm.note("\(result.deniedCount) tool call(s) were denied.")
        }
        if result.hitIterationLimit, vm.goal == nil, let cap = engine.config.maxIterations {
            if shotRuns[sessionID] != nil {
                // (Its limit is its own: see `stepCap`.)
                vm.note("Paused after \(cap) steps. Say “continue” to keep going.")
            } else {
                vm.note("Paused after \(cap) steps, the turn cap in Settings ▸ General. " + (config.turnStepCap == nil
                    ? "It is off now: say “continue” to carry on until it's done."
                    : "Say “continue” to keep going, or turn the cap off there to let chats run until they're done."))
            }
        }
        if result.stalled, vm.goal == nil {
            vm.note("Stopped: the same calls kept giving the same result, with nothing new in between. Say what to try instead, or “continue” to let it try again.")
        }
        // Without this the chat would just stop there, looking done. (A goal's next round follows by itself.)
        if let gap = result.unfinished, vm.goal == nil {
            switch gap {
            case .cutOff:
                vm.note("The reply hit the model's output limit several times in a row. Say “continue” to carry on.")
            case .announced, .unreadableToolCall:
                vm.note("The agent said what it would do next but didn't do it. Say “continue” to carry on.")
            case .silent:
                vm.note("The model stopped answering in the middle of the work. Say “continue” to carry on.")
            }
        }
        if vm.isAgent, vm.person == nil, config.agentSavesSkills {
            // A long turn is the moment a procedure is worth writing down.
            let toolsThisTurn = vm.entries.suffix(from: vm.entries.firstIndex { $0.id == userEntryID } ?? vm.entries.startIndex)
                .filter { $0.tool != nil }.count
            if toolsThisTurn >= 6 { agentSkillNudge.insert(sessionID) }
        }
        if let watch {
            await showWork(vm, watch)
            guard isCurrentRun(vm, generation) else { throw CancellationError() }
        }
        return result
    }

    /// A run is about to end: what it is still to show of its work, by all it has done up to its closing reply.
    private func workOwed(_ watch: WorkWatch, events: EventCoalescer<EngineEvent>, sessionID: String,
                          generation: Int) async -> ShowWork? {
        deliver(events, sessionID: sessionID, generation: generation)
        guard let vm = sessions.first(where: { $0.id == sessionID }), isCurrentRun(vm, generation) else { return nil }
        guard let work = await workToShow(vm, watch) else { return nil }
        if isCurrentRun(vm, generation) { goalCheckpointVerdict(vm) }
        return work
    }

    /// What a turn reads from disk before it starts, read together on a background thread: every skill file the
    /// chat can see (the user's, the project's, Claude's and Cursor's folders, the built-in ones), the agent files'
    /// stamp — and the agent catalog itself when they changed — and, when the minute-old answer has run out, which
    /// phone apps the project holds. All of it used to be read on the main thread at the start of every turn.
    private func prepareTurn(for vm: SessionVM) async -> (skills: SkillState, agentsStamp: String) {
        let workspace = vm.workspaceURL
        let locations = skillLocations
        let sources = config.skillSources
        let agentKey = workspace?.path ?? ""
        let knownAgents = agentCatalogs[agentKey]
        let mobileRoot: URL? = workspace.flatMap { root in
            guard !vm.isAgent else { return nil }
            let cached = mobileProjectCache[root.standardizedFileURL.path]
            return cached.map({ Date().timeIntervalSince($0.at) >= 60 }) ?? true ? root : nil
        }
        let read = await Task.detached(priority: .userInitiated) {
            let skills = SkillCatalog.loadAll(project: workspace, locations: locations, sources: sources)
            let stamp = AgentCatalog.stamp(workspace: workspace)
            let agents = knownAgents?.stamp == stamp ? nil : AgentCatalog.load(workspace: workspace)
            return (skills: skills, stamp: stamp, agents: agents, mobile: mobileRoot.map(MobileProjects.detect))
        }.value
        if let agents = read.agents { agentCatalogs[agentKey] = (agents, read.stamp) }
        agentStampsChecked[agentKey] = (read.stamp, Date())
        if let root = mobileRoot, let found = read.mobile {
            mobileProjectCache[root.standardizedFileURL.path] = (Date(), found)
        }
        return (skillState(for: vm, all: read.skills), read.stamp)
    }

    /// Turn a user entry the model never received into a notice.
    private func markUndelivered(_ vm: SessionVM, entryID: String) {
        guard let index = vm.entries.lastIndex(where: { $0.id == entryID }),
              case .message(let body) = vm.entries[index].kind, body.role == .user else { return }
        vm.entries[index].kind = .message(.init(role: .notice, text: "Not delivered to the model: \(body.text)"))
        if vm.loaded { log.resync(vm.id, rows: Self.logRows(for: vm.entries, sessionID: vm.id)) }
    }

    /// Apply everything an engine run has sent since the last delivery, in order — or drop it, once the run it came
    /// from is no longer the chat's (Force Stop let it go).
    private func deliver(_ events: EventCoalescer<EngineEvent>, sessionID: String, generation: Int) {
        let drained = events.drain()
        guard let vm = sessions.first(where: { $0.id == sessionID }), isCurrentRun(vm, generation) else { return }
        for event in drained { apply(event, sessionID: sessionID) }
    }

    private func apply(_ event: EngineEvent, sessionID: String) {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return }
        // Anything the run sends is a sign of life (a delta, a tool starting or ending, a retry, a place in a server's
        // line): the "model quiet" line and Active Agents' "no activity" go by when the last one came.
        vm.noteProgress()
        switch event {
        case .textDelta(let chunk):
            if vm.retry != nil { vm.retry = nil }
            vm.clearReasoning()
            vm.appendDelta(chunk)
            // The planning draft streams live: the first chunk of a turn's
            // answer is the plan being written in real time.
            if var state = vm.turnPhase, state.phase == .planning {
                state.draft += chunk
                if state.draft.utf8.count > 8_000, state.draft.count > 8_000 { state.draft = String(state.draft.suffix(6_000)) }
                vm.turnPhase = state
            }

        case .reasoningDelta(let chunk):
            if vm.retry != nil { vm.retry = nil }
            vm.appendReasoning(chunk)

        case .retrying(let attempt, let delay, let reason):
            // The failed attempt's partial reply is void — the retry streams
            // the whole reply again — so drop its bubble.
            if let streaming = vm.streamingID,
               let index = vm.entries.lastIndex(where: { $0.id == streaming }) {
                vm.entries.remove(at: index)
            }
            vm.streamingID = nil
            vm.clearReasoning()
            vm.retry = .init(attempt: attempt, reason: reason, nextAttempt: Date().addingTimeInterval(delay))
            Log.network.info("chat \(sessionID, privacy: .public): model call retrying (attempt \(attempt), in \(Int(delay))s): \(reason, privacy: .private)")
            if attempt == 1 {
                let text = RequestRetry.isUsageReason(reason)
                    ? "⏸ Paused: \(reason). Waiting it out — the chat picks up where it stopped as soon as the limit resets (press Stop to give up)."
                    : "⚠️ The model didn't answer (\(reason)). Retrying automatically until it's available — press Stop to give up."
                vm.note(text)
                log.recordItem(sessionID, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
                if let taskID = queueSessions[sessionID] {
                    queue.note(taskID, "Model unavailable (\(reason)) — retrying until it answers.")
                }
            }

        case .recovered(let attempts):
            vm.retry = nil
            let text = "✓ The model is answering again (after \(attempts) retr\(attempts == 1 ? "y" : "ies"))."
            vm.note(text)
            log.recordItem(sessionID, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
            if let taskID = queueSessions[sessionID] { queue.note(taskID, text) }

        case .assistantMessage(_, let text, let calls):
            vm.noteToolCalls(calls)
            // A plan-mode run's proposed plan goes to the plan panel.
            if let plan = calls.last(where: { $0.name == ExitPlanModeTool.name }).flatMap({ JSONArgs.string($0.arguments, "plan") }),
               !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                vm.proposedPlan = plan
                markPlanned(vm)
                planAppeared(in: vm)
            }
            // Fold a turn's complete text if deltas never arrived, then close
            // the bubble so any tool calls render after it.
            if vm.streamingID == nil, !text.isEmpty {
                vm.appendMessage(.assistant, text)
            }
            if !text.isEmpty {
                log.recordItem(sessionID, kind: "assistant", text: text,
                               toolName: nil, argSummary: nil, output: nil, isError: false)
            }
            vm.endStreaming()

        case .toolStarted(let id, let name, let preview):
            if vm.retry != nil { vm.retry = nil }
            vm.clearReasoning()
            vm.startTool(id: id, name: name, preview: preview)
            // A computer-use tool is on the machine: light the glow.
            if Self.machineTools.contains(name) { machineInUse = true }
            // A tool call means the plan is settled (the model has moved to
            // work); a question-only turn settles on its prose instead.
            phasesPlanSettled(vm)

        case .toolFinished(let id, let name, let ok, let summary, let output):
            vm.finishTool(id: id, ok: ok, summary: summary, output: output)
            phasesStep(vm, text: "\(Theme.toolLabel(name)) \(vm.entries.last(where: { $0.id == id })?.tool?.preview ?? summary)"
                           + (ok ? "" : " — failed"))
            // The machine tool ended: if no other one is running, dim the glow.
            // (By the tools' names kept as they start and finish, rather than walking every chat's transcript.)
            if Self.machineTools.contains(name), vm.runningToolName == nil,
               !sessions.contains(where: { $0.id != vm.id && $0.runningToolName.map(Self.machineTools.contains) == true }) {
                machineInUse = false
            }
            if name == "propose_skill", ok, output.contains("Saved draft") {
                refreshDrafts()
                vm.note("📝 The agent drafted a skill. It is not active until you approve it — open **Skills** under the composer (or Settings ▸ Skills) to review it.")
            }
            let edits = vm.finishFileEdits(toolID: id, name: name, ok: ok, output: output, base: workingFolder(of: vm).path)
            log.recordItem(sessionID, kind: "tool", text: summary, toolName: name,
                           argSummary: vm.entries.last(where: { $0.id == id })?.tool?.preview,
                           output: output, isError: !ok, edits: edits)

        case .toolImages(let id, let images):
            // A picture of the work is made from what was captured, not from the small copy the tool card shows.
            collectShots(vm, toolID: id, images: images)
            // The small copies are made off the main thread: decoding and re-encoding a Retina screenshot takes tens
            // of milliseconds, which every chat on screen would feel each time a background agent took one.
            Task { [weak vm] in
                let small = await Task.detached(priority: .utility) {
                    images.compactMap { ImageThumbnails.card(from: $0.data) }
                }.value
                vm?.attachImages(id: id, small)
            }

        case .toolClips(let id, let clips):
            collectClips(vm, toolID: id, clips: clips)
            vm.attachClips(id: id, clips.map(\.file))
            Task.detached(priority: .utility) { [workFiles] in workFiles.trimTakes() }

        case .filesChanged(let changes):
            vm.recordFileChanges(changes)
            vm.noteFileChanges(changes)
            phasesFilesChanged(vm, count: vm.changedFiles.count)
            onFilesChanged?(changes)

        case .finished(let usage):
            vm.lastUsage = usage
            vm.endStreaming()
            // A question-only turn settles its plan on the prose it streamed.
            phasesPlanFromProse(vm)

        case .permissionQuestion(let id, let name, let detail):
            if !vm.pendingGates.contains(where: { $0.id == id }) {
                vm.pendingGates.append(.init(id: id, name: name, detail: detail))
            }

        case .todos(let todos):
            // Kept as it is now, for when the chat is opened again; the steps it ticks off have a line of their own.
            if let ticks = vm.setTodos(todos) {
                log.recordItem(sessionID, kind: "ticks", text: "✓ \(ticks.line)", toolName: nil, argSummary: nil,
                               output: ticks.stored, isError: false)
            }
            log.recordItem(sessionID, kind: "todos", text: nil, toolName: nil, argSummary: nil,
                           output: WorkPlan.stored(todos), isError: false)
            // One item is a note, not a plan.
            if todos.count > 1 { markPlanned(vm) }
            if !todos.isEmpty { planAppeared(in: vm) }
            // The todo list is the plan: settle (or refine) the estimate on it.
            if vm.turnPhase?.phase == .planning {
                phasesPlanSettled(vm)
            } else if vm.turnPhase?.phase == .execution {
                phasesRefineIfGrew(vm)
            }

        case .failed(let message):
            vm.note(message, role: .error)
            banner = message

        case .steered(let messages):
            steered(messages, sessionID: sessionID)

        case .waitingForModelSlot(let ahead):
            // The route's server is out of request slots (its `maxParallelRequests`): say so in the status line,
            // so a queued chat doesn't look hung, and clear it when the request goes out.
            let prefix = SessionVM.modelSlotActivityPrefix
            if let ahead {
                vm.activity = ahead == 0 ? "\(prefix) (next in line)…" : "\(prefix) (\(ahead) ahead)…"
            } else if vm.activity?.hasPrefix(prefix) == true {
                vm.activity = nil
            }
        }
    }

    // MARK: - The plan panel

    /// The agent wrote a todo list or proposed a plan: the first time in the chat the user is looking at, the
    /// plan panel opens by itself (when they want that).
    private func planAppeared(in vm: SessionVM) {
        // A chat that just talks keeps the panel shut: the to-do list is a line in the transcript.
        guard !vm.planAutoOpened, vm.turnPlanned else { return }
        vm.planAutoOpened = true
        if vm.id == selectedID, config.planPanelAutoOpen, !config.planPanelOpen {
            config.planPanelOpen = true
        }
    }

    // MARK: - Images

    /// Routes whose server rejected an image (learned at runtime).
    @ObservationIgnored private var noVisionRoutes: Set<String> = []

    /// How many pictures a request to this route may carry: the route's own "Images per request" (0 = none),
    /// else the app's setting — either lowered to what its server said it takes.
    func imageLimit(for profile: ProviderProfile?) -> Int {
        let setting = Self.imageSetting(route: profile?.imagesPerRequest, app: config.maxImagesPerRequest)
        guard setting > 0 else { return 0 }
        guard let learned = profile.flatMap({ config.learnedImageLimits[$0.routeID] }) else { return setting }
        return min(setting, max(0, learned))
    }

    /// The picture limit before anything is learned: the route's own setting when it has one (0 = none), else the
    /// app's (at least one).
    nonisolated static func imageSetting(route: Int?, app: Int) -> Int {
        if let route { return max(0, route) }
        return max(1, app)
    }

    /// A server refused a request for carrying too many pictures (or any picture) and the engine carried on with
    /// fewer: keep the number for the route, and say so once in the chats that use it.
    func learnImageLimit(_ limit: Int, routeID: String) {
        guard config.learnedImageLimits[routeID] != limit else { return }
        config.learnedImageLimits[routeID] = limit
        let name = routeID.split(separator: "|").last.map(String.init) ?? routeID
        let text = ImageLimit.notice(limit: limit, model: name)
        for vm in sessions where vm.running && engineKeys[vm.id]?.profile.routeID == routeID {
            recordNote(text, in: vm)
        }
    }

    func visionOn(for profile: ProviderProfile?) -> Bool {
        guard let profile else { return true }
        if noVisionRoutes.contains(profile.routeID) { return false }
        // Set to send no pictures, or its server said it takes none: the model works from text.
        if imageLimit(for: profile) == 0 { return false }
        return profile.vision ?? true
    }

    // MARK: - Skills

    /// Reload the approval queue (and tell open views to reload).
    public func refreshDrafts() {
        // Assigned only when the queue changed, so the composer's skills badge in every chat doesn't redraw.
        let drafts = SkillDrafts.list(locations: skillLocations)
        if drafts != pendingDrafts { pendingDrafts = drafts }
        skillsRevision += 1
    }

    /// Every skill visible from a chat's project (shadowed ones included). A chat without a project has the user's
    /// own and the built-in skills — no project's. (With no chat, the open project's.)
    public func skills(for vm: SessionVM?) -> [Skill] {
        SkillCatalog.loadAll(project: vm.map(\.workspaceURL) ?? projectContext?.root,
                             locations: skillLocations, sources: config.skillSources)
    }

    public func selection(for sessionID: String) -> SkillSelection {
        let chosen = config.sessionSkills[sessionID]
        return SkillSelection(pinned: Set(chosen?.pinned ?? []), auto: chosen?.auto ?? true,
                              disabled: config.disabledSkills)
    }

    fileprivate func skillState(for vm: SessionVM) -> SkillState {
        skillState(for: vm, all: skills(for: vm))
    }

    /// The same, from skills already read (see `prepareTurn`).
    fileprivate func skillState(for vm: SessionVM, all: [Skill]) -> SkillState {
        let selection = selection(for: vm.id)
        let result = SkillPrompt.build(skills: all, selection: selection)
        let active = SkillPrompt.active(all, selection)
        var hasher = Hasher()
        hasher.combine(result.text)
        hasher.combine(active.map(\.id))
        return SkillState(all: all, active: active, result: result, signature: hasher.finalize())
    }

    public func isPinned(_ skill: Skill, in vm: SessionVM) -> Bool {
        config.sessionSkills[vm.id]?.pinned.contains(skill.id) ?? false
    }

    public func setPinned(_ skill: Skill, _ on: Bool, in vm: SessionVM) {
        var chosen = config.sessionSkills[vm.id] ?? SessionSkillSelection()
        chosen.pinned.removeAll { $0 == skill.id }
        if on { chosen.pinned.append(skill.id) }
        config.sessionSkills[vm.id] = chosen
    }

    public func setAutoSkills(_ on: Bool, in vm: SessionVM) {
        var chosen = config.sessionSkills[vm.id] ?? SessionSkillSelection()
        chosen.auto = on
        config.sessionSkills[vm.id] = chosen
    }

    public func clearPinnedSkills(in vm: SessionVM) {
        var chosen = config.sessionSkills[vm.id] ?? SessionSkillSelection()
        chosen.pinned = []
        config.sessionSkills[vm.id] = chosen
    }

    /// `/skills`: what exists and what this chat uses.
    private func skillsSummary(for vm: SessionVM) -> String {
        let all = skills(for: vm).filter { !$0.shadowed }
        guard !all.isEmpty else {
            return "No skills yet. Create one in Settings ▸ Skills, import from Claude/Cursor, or try `/skill new <what it should do>`."
        }
        let sel = selection(for: vm.id)
        let lines = all.prefix(40).map { s -> String in
            let mark = sel.pinned.contains(s.id) ? "📌" : (sel.disabled.contains(s.id) ? "○ off" : "•")
            let tags = [s.origin.label, s.kind == .skill ? nil : s.kind.label.lowercased(), s.alwaysApply ? "always" : nil]
                .compactMap { $0 }.joined(separator: ", ")
            return "\(mark) **\(s.name)** (\(tags)) — \(String(s.description.prefix(90)))"
        }
        var text = "Skills (\(all.count)):\n" + lines.joined(separator: "\n")
        if all.count > 40 { text += "\n… and \(all.count - 40) more (see the Skills button)." }
        text += "\n\nAuto-pick by the model: **\(sel.auto ? "on" : "off")**. `/skill <name>` selects one for this chat, `/<name>` runs it, `/skill new <what>` writes a new one."
        if !pendingDrafts.isEmpty { text += "\n📝 \(pendingDrafts.count) draft\(pendingDrafts.count == 1 ? "" : "s") awaiting your approval." }
        return text
    }

    private func handleSkillCommand(_ arg: String?, vm: SessionVM) {
        guard let arg, !arg.isEmpty else {
            vm.note(skillsSummary(for: vm))
            return
        }
        let lower = arg.lowercased()
        for verb in ["new ", "generate ", "create "] where lower.hasPrefix(verb) {
            let goal = String(arg.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
            guard !goal.isEmpty else { break }
            runTasks[vm.id] = Task { await generateSkillFromChat(vm, goal: goal) }
            return
        }
        if ["off", "clear", "none"].contains(lower) {
            clearPinnedSkills(in: vm)
            vm.note("Cleared the skills selected for this chat.")
            return
        }
        if lower == "auto on" || lower == "auto off" {
            setAutoSkills(lower == "auto on", in: vm)
            vm.note("The model \(lower == "auto on" ? "can" : "can no longer") choose skills on its own in this chat.")
            return
        }
        let live = SkillPrompt.active(skills(for: vm), selection(for: vm.id))
        let key = SkillNaming.slug(arg)
        guard let skill = live.first(where: { $0.slug == key }) ?? live.first(where: { $0.slug.contains(key) && !key.isEmpty }) else {
            vm.note("No active skill matches “\(arg)”. `/skills` lists them.", role: .error)
            return
        }
        let now = !isPinned(skill, in: vm)
        setPinned(skill, now, in: vm)
        vm.note(now ? "📌 **\(skill.name)** is selected for this chat — its instructions are included from the next message."
                    : "**\(skill.name)** is no longer selected for this chat.")
    }

    /// `/name args`: the skill or command being run, if the text names one.
    private func matchSkillCommand(_ text: String, vm: SessionVM) -> (Skill, String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let head = trimmed.prefix { !$0.isWhitespace }
        let word = String(head.dropFirst())
        guard !word.isEmpty else { return nil }
        let args = trimmed.dropFirst(head.count).trimmingCharacters(in: .whitespacesAndNewlines)
        let live = SkillPrompt.active(skills(for: vm), selection(for: vm.id))
        let key = SkillBuiltin.resolve(SkillNaming.slug(word), available: Set(live.filter(\.userInvocable).map(\.slug)))
        guard let skill = live.first(where: { $0.userInvocable && ($0.slug == key || $0.name.lowercased() == word.lowercased()) })
        else { return nil }
        return (skill, args)
    }

    /// The message the model sees when the user runs a skill.
    private func invocationText(_ skill: Skill, arguments: String) -> String? {
        guard let doc = skill.document() else { return nil }
        var body = SkillArguments.expand(doc.body, arguments: arguments).trimmingCharacters(in: .whitespacesAndNewlines)
        if body.count > SkillPrompt.perSkillCap { body = String(body.prefix(SkillPrompt.perSkillCap)) + "\n[… truncated]" }
        let withArgs = arguments.isEmpty ? "" : " with: \(arguments)"
        return """
        The user ran the skill “\(skill.name)”\(withArgs). Follow it now.

        <skill name="\(skill.name)" directory="\(skill.directory.path)">
        \(body)
        </skill>
        """
    }

    /// Ask the model to write a skill (optionally from a chat, or improving one). `run` is the generation of the
    /// chat's `/skill new` run, when it is one: the route is remembered for that run (see `runRoute`), and only
    /// for it — a chat already working on a turn keeps the turn's own route.
    public func generateSkill(goal: String, from vm: SessionVM?, improving: String? = nil, run: Int? = nil) async throws -> GeneratedSkill {
        guard let profile = await resolveRoute(sessionID: vm?.id) else { throw LLMError.noModel }
        if let vm, let run { noteRunRoute(vm, run, profile) }
        if let vm, transcripts[vm.id] == nil { hydrate(vm) }
        let conversation = vm.flatMap { transcripts[$0.id] } ?? []
        let request = SkillGenerationRequest(goal: goal, conversation: conversation,
                                             existingNames: skills(for: vm).map(\.name), improving: improving)
        return try await SkillGenerator.generate(client: ProviderClients.make(profile),
                                                 model: profile.model, request: request)
    }

    /// `/skill new …`: write a skill from this chat and queue it for approval.
    private func generateSkillFromChat(_ vm: SessionVM, goal: String) async {
        let generation = beginRun(vm, turn: false)
        vm.activity = "Writing a skill…"
        defer {
            if isCurrentRun(vm, generation) {
                vm.running = false
                vm.activity = nil
                runTasks[vm.id] = nil
                reconcileKeepAwake()
                if !Task.isCancelled { continueAfterBackgroundAgents(vm) }
            }
        }
        do {
            let generated = try await generateSkill(goal: goal, from: vm, run: generation)
            if Task.isCancelled { return }
            let scope: SkillScope = vm.workspaceURL != nil ? .project : .user
            let draft = try SkillDrafts.create(text: generated.text, scope: scope, projectRoot: vm.workspaceURL,
                                               source: "chat", locations: skillLocations)
            refreshDrafts()
            let warn = generated.issues.filter { $0.severity >= .warning }.map(\.message)
            vm.note("📝 Drafted skill **\(draft.name)** — \(draft.description)\nIt is not active yet: open **Skills** under the composer to review, edit and approve it."
                    + (warn.isEmpty ? "" : "\nNotes: " + warn.joined(separator: " ")))
        } catch {
            vm.note("Couldn't write the skill: \(Self.describe(error))", role: .error)
        }
    }

    // MARK: - Adjacent chats

    /// The other conversations, as `list_chats`/`read_chat` show them. The
    /// current chat is excluded — an agent already knows what it said.
    func chatDirectory(excluding sessionID: String) -> ChatDirectory {
        let rows = sessions.filter { $0.id != sessionID }.map { vm -> ChatSummary in
            ChatSummary(id: vm.id, title: vm.title, project: vm.cwd, updatedAt: vm.updatedAt,
                        running: vm.running, lastMessage: vm.entries.last(where: { $0.message != nil })
                            .flatMap { entry -> String? in
                                guard case .message(let body) = entry.kind,
                                      body.role == .user || body.role == .assistant else { return nil }
                                return body.text
                            })
        }
        // Reader: replay a chat's entries to text without touching its model
        // transcript. A running chat is still readable — it is a snapshot.
        // `read_chat` calls this from the tool's pool thread, so it hops to the
        // main actor (asserting it was already there crashed the app).
        //
        // A chat whose timeline isn't in memory is read from its file off the main thread, and nothing of it is kept:
        // loading it as opening it does would stall the window for a long chat, and keep its timeline (and a model
        // transcript) for the life of the app.
        let reader: @Sendable (String) async -> ChatTranscript? = { [weak self] id in
            let source = await MainActor.run { () -> (title: String, entries: [ChatEntry]?, rows: [LogItemRow]?, file: URL)? in
                guard let self, let vm = self.sessions.first(where: { $0.id == id }) else { return nil }
                // (Just where the file is: `storedFile` also adds up the chat's blobs, a stat each, on the main thread.)
                if vm.loaded { return (vm.title, vm.entries, nil, self.log.storedURL(id)) }
                return (vm.title, nil, self.log.itemsInMemory(id), self.log.storedURL(id))
            }
            guard let source else { return nil }
            let entries = source.entries
                ?? AppTransport.replayEntries(source.rows ?? ConversationLog.readRows(at: source.file, sessionID: id) ?? [])
            var messages: [(role: String, text: String)] = []
            for entry in entries {
                switch entry.kind {
                case .message(let body) where body.role == .user || body.role == .assistant:
                    messages.append((body.role.rawValue, body.text))
                case .tool(let activity):
                    messages.append(("tool", "\(activity.name)(\(activity.preview)) → \(activity.summary ?? "?")"))
                default:
                    continue
                }
            }
            return ChatTranscript(id: id, title: source.title, messages: messages)
        }
        return ChatDirectory(chats: rows, reader: reader)
    }

    // MARK: - Git sync

    /// Keep the workspace's branch level with origin before work begins.
    /// Throttled to one attempt per workspace per few minutes; skipped when
    /// the setting is off, the chat declined, or the prompt asked to.
    func syncGitIfNeeded(_ vm: SessionVM, prompt: String) async {
        // Taking a picture of finished work must leave the work as it is: what to do with it is the user's to say.
        guard shotRuns[vm.id] == nil else { return }
        // A worktree's branch is local until the chat finishes. Syncing would
        // publish it to origin on the first turn.
        guard vm.worktree == nil else { return }
        guard config.gitAutoSync, !gitSyncDeclined.contains(vm.id),
              !GitSync.promptDeclinesSync(prompt),
              let workspace = vm.workspaceURL,
              FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".git").path),
              let gitSync else { return }
        let path = workspace.path
        if let last = lastGitSyncAt[path], Date().timeIntervalSince(last) < 300 { return }
        lastGitSyncAt[path] = Date()
        // A fetch can take a while; the chat says what it is waiting for rather than looking stuck.
        let status = "Syncing with origin…"
        if vm.activity == nil { vm.activity = status }
        let report = await gitSync.check(workspace: workspace)
        if vm.activity == status { vm.activity = nil }
        if let notice = report.notice {
            vm.note(notice)
            log.recordItem(vm.id, kind: "notice", text: notice, toolName: nil, argSummary: nil,
                           output: nil, isError: false)
        }
    }

    /// `/git-sync off|on` for this chat.
    public func setGitSync(_ on: Bool, in vm: SessionVM) {
        if on { gitSyncDeclined.remove(vm.id) } else { gitSyncDeclined.insert(vm.id) }
        vm.note("Automatic git sync with origin is **\(on ? "on" : "off")** for this chat"
                + (on ? "." : " — the branch will not be fetched, pulled or pushed before turns."))
    }

    // MARK: - Drafts

    /// Persist an unsent prompt so a restart (or an accidental window close)
    /// never loses typing. `sessionID` is a chat's id, or the key new chats share (see PromptBox.swift, which the
    /// composer goes through).
    ///
    /// The file is written on a queue of its own (in order), not on the main thread: sending a message clears the
    /// draft, and that write was part of the send. Until a write lands, `savedDraft` answers from memory.
    public func saveDraft(_ sessionID: String, _ text: String) {
        let url = draftsDirectory.appendingPathComponent("\(sessionID).txt")
        let directory = draftsDirectory
        // Numbered, so a write that lands only forgets the in-memory copy when nothing newer was asked for since
        // (the same text saved twice around a different one would otherwise be forgotten while the middle write
        // is still the one on disk).
        draftGeneration &+= 1
        let generation = draftGeneration
        draftsInFlight[sessionID] = (text, generation)
        Self.draftIO.async { [weak self] in
            var failure: String?
            if text.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else {
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try text.write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    failure = error.localizedDescription
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // (What couldn't be written stays here: it is the only copy.)
                if let failure {
                    self.reportSaveFailure("your unsent draft", failure)
                } else if self.draftsInFlight[sessionID]?.generation == generation {
                    self.draftsInFlight[sessionID] = nil
                }
            }
        }
    }

    public func savedDraft(_ sessionID: String) -> String {
        if let unwritten = draftsInFlight[sessionID] { return unwritten.text }
        let url = draftsDirectory.appendingPathComponent("\(sessionID).txt")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// When what is kept under `key` was last changed (long ago when nothing is).
    func unsentDate(_ key: String) -> Date {
        if heldBoxes[key]?.unsaved == true || draftsInFlight[key] != nil { return .now }
        let file = draftsDirectory.appendingPathComponent("\(key).txt").path
        return (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date ?? .distantPast
    }

    /// The prompt boxes in memory, by where they are kept: a chat's id, or the key the new chats of one mode and
    /// project share (see PromptBox.swift).
    @ObservationIgnored var heldBoxes: [String: HeldBox] = [:]
    /// Which of them each chat uses, from when its composer first opened.
    @ObservationIgnored var boxesInUse: [String: String] = [:]
    /// How many composers show each chat: one for the selected chat, for a moment still the one before it, and for a
    /// moment two for the same chat (code mode changing its layout).
    @ObservationIgnored var composers: [String: Int] = [:]

    /// Drafts handed to the writer and not yet on disk, by chat.
    @ObservationIgnored private var draftsInFlight: [String: (text: String, generation: UInt64)] = [:]
    @ObservationIgnored private var draftGeneration: UInt64 = 0
    /// Where draft files are written, one at a time.
    private nonisolated static let draftIO = DispatchQueue(label: "vision.drafts.io", qos: .utility)

    /// Wait until every draft handed to the writer is on disk (the app quitting: the last autosave must not be lost).
    public nonisolated static func waitForDraftWrites() {
        draftIO.sync {}
    }

    public func clearDraft(_ sessionID: String) {
        saveDraft(sessionID, "")
    }

    // MARK: - Automatic chat names

    /// Where a chat's title came from. A chat stored before that was kept has it worked out now, from its title and
    /// its first message (`ChatNaming.inferredSource`, in the safe direction), and kept.
    func titleSource(of vm: SessionVM) -> TitleSource {
        if let known = vm.titleSource { return known }
        hydrate(vm)
        let first = vm.entries.lazy.compactMap { $0.message }.first { $0.role == .user }?.text
        let inferred = ChatNaming.inferredSource(title: vm.title, firstPrompt: first, isAgent: vm.isAgent,
                                                 hasPerson: vm.person != nil)
        vm.titleSource = inferred
        log.updateMeta(vm.id) { $0.titleSource = inferred.rawValue }
        return inferred
    }

    /// A chat's turn finished: note what it did, and ask the model about the title if it is time (see
    /// `ChatNaming.decide`). Queue tasks' chats keep the names their tasks gave them.
    private func chatTurnFinished(_ vm: SessionVM, editsBefore: Int, goal: String?, goalCompleted: Bool,
                                  planCompleted: Bool) {
        guard queueSessions[vm.id] == nil else { return }
        // What the turn did still counts below; only the asking waits out a recent cut-off request.
        let backingOff = namingBackoffUntil[vm.id].map { Date() < $0 } ?? false
        vm.namingActivity.turns += 1
        let edits = vm.fileEdits.count > editsBefore ? vm.fileEdits[editsBefore...].map { $0.edit.path } : []
        vm.namingActivity.add(files: edits.map { URL(fileURLWithPath: $0).lastPathComponent })
        if goalCompleted {
            vm.namingActivity.goalCompleted = true
            periscopeGoalCompleted(vm)
        }
        if planCompleted { vm.namingActivity.planCompleted = true }
        if let goal { vm.namingActivity.goal = goal }
        let decision = ChatNaming.decide(mode: config.chatNaming, source: titleSource(of: vm),
                                         lastChecked: vm.titleCheckedAt, activity: vm.namingActivity, rule: namingRule)
        switch decision {
        case .none:
            return
        case .name:
            // A first name wants a reply that says something ("Hi!" names nothing); a later turn tries again.
            guard Self.latestReply(of: vm).count > 40 else { return }
        case .rename:
            break
        }
        guard !backingOff else { return }
        namingBackoffUntil[vm.id] = nil
        scheduleNaming(vm, manual: false)
    }

    /// Rename with AI (the sidebar): name the chat from what it is about now, whoever named it before. The new title
    /// is the harness's, so it keeps up with the chat from then on.
    public func renameWithAI(_ id: String) {
        guard let vm = sessions.first(where: { $0.id == id }) else { return }
        cancelNaming(id)
        scheduleNaming(vm, manual: true)
    }

    /// Start a chat's naming request unless one is already waiting or under way. It waits for the chat to be idle
    /// first (a naming request never runs beside the chat's own turn), and goes when the chat is deleted or archived.
    private func scheduleNaming(_ vm: SessionVM, manual: Bool) {
        let id = vm.id
        guard namingTasks[id] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] in
            await self?.runNaming(id, manual: manual, token: token)
            guard let self, self.namingTasks[id]?.token == token else { return }
            self.namingTasks[id] = nil
            if self.namingAsking[id] == token { self.namingAsking[id] = nil }
        }
        namingTasks[id] = (token, task)
    }

    /// Stop a chat's naming request (the chat went, or its turn started while the model was being asked). What the
    /// chat did since the last look is kept, so the next turn that finishes asks again.
    private func cancelNaming(_ id: String, onlyIfAsking: Bool = false) {
        guard !onlyIfAsking || namingAsking[id] != nil else { return }
        if onlyIfAsking {
            // Cut off by the chat's own next turn: a chat this busy isn't asked again for a while, so it doesn't spend
            // a request (and a connection) per turn that never gets answered.
            namingBackoffUntil[id] = Date().addingTimeInterval(namingCancelBackoff)
            Log.session.debug("chat \(id, privacy: .public): naming request cut off by the next turn")
        }
        namingTasks.removeValue(forKey: id)?.task.cancel()
        namingAsking[id] = nil
    }

    /// One naming request: wait until the chat is idle, ask the chat's own model (through the same client — and so
    /// the same sensitive-data shield — its turns use), and apply the answer if the title is still the harness's.
    /// Best-effort: a failure leaves the title as it is.
    private func runNaming(_ id: String, manual: Bool, token: UUID) async {
        guard let vm = await waitUntilSettled(id) else { return }
        if !manual {
            // The setting may have changed while it waited: Off names nothing, From the first reply names once.
            guard config.chatNaming != .off, titleSource(of: vm) == .auto else { return }
            if config.chatNaming == .firstReply, vm.titleCheckedAt != nil { return }
        }
        guard let profile = namingRoute(for: vm) else {
            if manual { banner = "Couldn't name “\(vm.title)”: it has no model to ask." }
            return
        }
        hydrate(vm)
        let canKeep = !manual && vm.titleCheckedAt != nil
        let context = ChatNaming.Context(
            currentTitle: vm.title, prompts: Self.recentPrompts(of: vm), reply: Self.latestReply(of: vm),
            files: vm.namingActivity.files, goal: vm.namingActivity.goal ?? vm.lastGoal)
        let request = ChatNaming.request(context, canKeep: canKeep, model: profile.model)
        // What the title was when the model was asked: if anything renames the chat meanwhile (the user's Rename…,
        // a queue task taking it over), that title stands — Rename with AI included.
        let askedTitle = vm.title
        let askedSource = titleSource(of: vm)
        namingAsking[id] = token
        var answer = ""
        var failed = false
        do {
            for try await event in ProviderClients.make(profile).stream(request) {
                if case .text(let delta) = event { answer += delta }
            }
        } catch {
            failed = true
        }
        if namingAsking[id] == token { namingAsking[id] = nil }
        guard !Task.isCancelled, sessions.contains(where: { $0 === vm }) else { return }
        // Renamed while the model was thinking (by the user, or by what took the chat over): that title stands.
        guard vm.title == askedTitle, titleSource(of: vm) == askedSource else { return }
        if !manual, titleSource(of: vm) != .auto { return }
        // Asked and answered (or failed): the counting starts again, so a model that can't name the chat isn't
        // asked after every turn.
        vm.titleCheckedAt = Date()
        vm.namingActivity = ChatNaming.Activity()
        let checkedAt = vm.titleCheckedAt
        log.updateMeta(id) { $0.titleCheckedAt = checkedAt }
        switch failed ? .unusable : ChatNaming.read(answer, current: vm.title) {
        case .title(let title):
            renameSession(id, to: title, source: .auto)
        case .keep:
            if manual, vm.titleSource != .auto { renameSession(id, to: vm.title, source: .auto) }
        case .unusable:
            if manual { banner = "Couldn't name “\(vm.title)”: the model didn't answer with a title." }
        }
    }

    /// Wait until the chat has been idle for `namingIdleDelay` (no turn, no run about to start), and return it; nil
    /// when the wait was cancelled or the chat went. A busy chat's wait sleeps until a run ends (`runTasks` wakes it)
    /// rather than looking every fraction of a second — twenty busy chats used to wake the main thread dozens of
    /// times a second for hours. The long timeout is only a safety net for a chat whose `running` flag outlived its
    /// run.
    private func waitUntilSettled(_ id: String) async -> SessionVM? {
        while true {
            guard !Task.isCancelled, let current = sessions.first(where: { $0.id == id }) else { return nil }
            if isBusy(current) {
                await idleWaiters.wait(for: id, timeout: 30)
                continue
            }
            if namingIdleDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(namingIdleDelay * 1_000_000_000))
                // Busy again (or gone) meanwhile: wait for that run to end, then for the chat to settle again.
                guard !Task.isCancelled, let again = sessions.first(where: { $0.id == id }), !isBusy(again) else { continue }
                return again
            }
            return current
        }
    }

    /// A run ended somewhere: wake the waits for chats that are idle now (or gone).
    private func wakeIdleWaiters() {
        for id in idleWaiters.waitingIDs {
            if let vm = sessions.first(where: { $0.id == id }), isBusy(vm) { continue }
            idleWaiters.resumeAll(id)
        }
    }

    /// The model a chat's naming request goes to: the route its turns use (so nothing goes anywhere the
    /// conversation doesn't already go). None for a person's thread or a route Guardian holds the conversation of.
    private func namingRoute(for vm: SessionVM) -> ProviderProfile? {
        guard vm.person == nil else { return nil }
        // The route as it is set up now (its privacy — and so whether the shield masks — and its key), not the copy
        // the chat's engine was built with: a route made masked since the last turn is masked here too. A route
        // that is gone falls back to the active one, where the chat's next turn would go.
        var route = config.provider(for: vm.id).map(effective)
        if let last = engineKeys[vm.id]?.profile,
           let stored = config.providers.first(where: { $0.routeID == last.routeID || effective($0).routeID == last.routeID }) {
            var resolved = stored
            let key = config.apiKey(for: stored)
            resolved.apiKey = key.isEmpty ? nil : key
            route = effective(resolved)
        }
        guard let route, !route.isGuardianChatOnly else { return nil }
        return route
    }

    /// The last few things the user asked in a chat, oldest first (goal rounds' "keep going" lines left out).
    static func recentPrompts(of vm: SessionVM, limit: Int = 3) -> [String] {
        var prompts: [String] = []
        for entry in vm.entries.reversed() {
            guard let body = entry.message, body.role == .user, body.steer == nil, !body.text.hasPrefix("↻ round") else { continue }
            prompts.append(body.text)
            if prompts.count == limit { break }
        }
        return prompts.reversed()
    }

    /// The chat's latest reply.
    static func latestReply(of vm: SessionVM) -> String {
        vm.entries.reversed().lazy.compactMap { $0.message }
            .first { $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text ?? ""
    }

    // MARK: - Automations

    /// Run one automation now, in its own chat, like a queue task. Called by
    /// the scheduler when a schedule is due and by a manual "Run now".
    ///
    /// The run is registered like any other: the chat shows as working, Stop,
    /// Stop All and deleting the chat reach it, the box sends nothing beside it,
    /// and a permission prompt nobody answers is denied after a few minutes.
    public func runAutomation(_ automation: Automation) {
        guard !runningAutomations.contains(automation.id) else { return }
        runningAutomations.insert(automation.id)
        let vm = newSession(cwd: automation.projectPath, select: false)
        renameSession(vm.id, to: "⏰ \(automation.name)", source: .fixed)
        // The durable prompt ledger: an automation run is a prompt from the
        // Automations surface, with its outcome and duration stamped after.
        let ledgerRecord = promptHistory.add(.init(
            chatID: vm.id, chatTitle: vm.title, mode: .automation, text: automation.prompt,
            attachments: (automation.attachments ?? []).map { $0.name },
            attachmentFiles: keep(automation.attachments ?? [])))
        automationRuns[vm.id] = ActiveAutomationRun(automationID: automation.id, ledgerID: ledgerRecord.id, startedAt: Date())
        let generation = beginRun(vm)
        // Stored before the body can run (a main-actor task starts after this returns), so the run's own end, which
        // clears it, always comes after.
        runTasks[vm.id] = Task { [weak self] in
            guard let self else { return }
            defer {
                // Whatever way it ended, recorded once (a no-op when an outcome below, or Force Stop, already did).
                self.endAutomationRun(vm, outcome: .stopped, status: "stopped", detail: nil)
                self.finishTaskSession(vm, taskID: nil, generation: generation)
                // Every run is a new chat: let this one's memory go now it's done (it reads back from disk when
                // opened), and keep only the newest runs of this automation in the sidebar.
                self.evictIdle(vm.id)
                self.archiveOldAutomationRuns(named: automation.name)
            }
            do {
                let outcome = try await self.goalLoop(vm, generation: generation, goal: automation.prompt, auto: true,
                                                      attachments: automation.attachments ?? [])
                switch outcome {
                case .complete:
                    self.endAutomationRun(vm, outcome: .completed(evidence: vm.turnPhase?.evidence.count ?? 0),
                                          status: "complete", detail: nil)
                case .blocked(let why):
                    self.endAutomationRun(vm, outcome: .blocked(reason: why), status: "blocked", detail: why)
                case .stopped:
                    self.endAutomationRun(vm, outcome: .stopped, status: "stopped", detail: nil)
                }
            } catch {
                if error is CancellationError || Task.isCancelled {
                    // Stopped (Stop, Stop All, the chat deleted): not a failure.
                    self.endAutomationRun(vm, outcome: .stopped, status: "stopped", detail: nil)
                    return
                }
                let detail = Self.describe(error)
                self.endAutomationRun(vm, outcome: .failed(reason: detail), status: "failed", detail: detail)
                if self.isCurrentRun(vm, generation) {
                    vm.note(detail, role: .error)
                    self.log.recordItem(vm.id, kind: "error", text: detail, toolName: nil, argSummary: nil, output: nil,
                                        isError: true)
                    self.noteUnseenError(vm)
                }
            }
        }
    }

    /// An automation's run is over (it ended, was stopped, or its chat let it go): stamp its ledger row and its run
    /// record, and let the automation run again. Once per run — whoever gets here first records how it ended.
    private func endAutomationRun(_ vm: SessionVM, outcome: PromptHistoryRecord.Outcome, status: String, detail: String?) {
        guard let run = automationRuns.removeValue(forKey: vm.id) else { return }
        runningAutomations.remove(run.automationID)
        let duration = Date().timeIntervalSince(run.startedAt)
        promptHistory.finishRecord(id: run.ledgerID, outcome: outcome, duration: duration,
                                   changedFiles: vm.changedFiles.map { $0.url.lastPathComponent })
        schedulerRecord(run.automationID, status, duration, vm.id, detail)
    }

    /// The chats running an automation now.
    var automationSessionIDs: Set<String> { Set(automationRuns.keys) }

    /// How many of one automation's run chats stay in the sidebar; older ones go to the archive (where they can be
    /// searched and brought back). An automation every 15 minutes made about a hundred chats a day.
    static let automationRunsKept = 20
    /// At most this many go to the archive per run, oldest first. Archiving reads each chat from disk on the main
    /// thread, and an app that ran an automation for weeks before the cap existed has hundreds waiting: they drain
    /// a few per run instead of freezing the window on the first one.
    static let automationRunsArchivedPerRun = 5

    /// Archive the runs of the automation called `name` beyond the newest `automationRunsKept` (a few at a time,
    /// see `automationRunsArchivedPerRun`). A run is a chat the automation named (`⏰ <name>`, a fixed title the user
    /// hasn't changed); one that is working, waiting on the user, or open on screen stays.
    func archiveOldAutomationRuns(named name: String) {
        let title = "⏰ \(name)"
        let runs = sessions.filter { $0.title == title && $0.titleSource == .fixed }
            .sorted { $0.updatedAt > $1.updatedAt }
        guard runs.count > Self.automationRunsKept else { return }
        let oldestFirst = runs.dropFirst(Self.automationRunsKept).reversed()
            .filter { $0.id != selectedID && isIdleForEviction($0) }
        for vm in oldestFirst.prefix(Self.automationRunsArchivedPerRun) {
            archiveSession(vm.id, reason: "An older run of the automation “\(name)” (the newest \(Self.automationRunsKept) stay in the sidebar).")
        }
    }

    private func automationDidRecord(_ id: String, _ status: String,
                                     _ duration: TimeInterval, _ sessionID: String, _ detail: String?) {
        schedulerRecord(id, status, duration, sessionID, detail)
    }

    /// `automation_run`: find a scheduled automation by id or name and run it
    /// now. False when nothing matches.
    private func runAutomationByIdOrName(_ id: String, _ name: String) async -> Bool {
        let list = await scheduledList?() ?? []
        let match = list.first { $0.id == id }
            ?? list.first { !name.isEmpty && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard let automation = match else { return false }
        runAutomation(automation)
        return true
    }

    /// The scheduler calls back here to persist a run record; the app layer
    /// sets this after constructing the scheduler (keeps VisionMacApp decoupled).
    @ObservationIgnored public var schedulerRecord: (String, String, TimeInterval, String, String?) -> Void = { _, _, _, _, _ in }

    // MARK: - Stopping

    public func stopSession(_ id: String) {
        if let vm = sessions.first(where: { $0.id == id }), vm.running {
            if !vm.stopping { vm.stopRequestedAt = Date() }
            vm.stopping = true
        }
        resolveAllGates(for: id, with: false)
        runTasks[id]?.cancel()
        // Stop means everything the agent is doing in this chat.
        backgroundPools[id]?.stopAll()
    }

    // MARK: - Health: memory pressure and wake

    /// What watches the app as a whole (sleep and wake, memory pressure, a stuck main thread, hang reports). Started
    /// once by the app at launch (`startHealthMonitoring`); tests and the screenshot mode don't.
    @ObservationIgnored private var health: AppHealth?

    /// Start watching sleep and wake, memory pressure and the main thread (once; the app model does this at launch).
    public func startHealthMonitoring() {
        guard health == nil else { return }
        let health = AppHealth()
        health.start(onLongWake: { [weak self] slept in self?.didWakeFromLongSleep(slept) },
                     onMemoryPressure: { [weak self] critical in self?.relieveMemoryPressure(critical: critical) })
        self.health = health
    }

    /// The Mac slept for a while: a stream that was open then may be on a socket the server gave up on long ago, and
    /// nothing would tell it so for up to ten minutes. Cancel the model requests in flight (each after a short random
    /// delay, so twenty chats don't reconnect at once); every chat's engine retries at once, as after any dropped
    /// connection. And a Keychain read that failed before the sleep (a locked Keychain) may well work now.
    func didWakeFromLongSleep(_ slept: TimeInterval) {
        let running = runningSessions.count
        Log.lifecycle.notice("woke after \(Int(slept))s asleep; \(running) chat(s) running, cancelling model requests in flight")
        ModelRequests.cancelAllInFlight()
        (AppSecrets.keychain as? CachedSecretStore)?.forgetFailures()
    }

    /// macOS says memory is getting tight: give back what rebuilds on demand. Every idle chat but the one on screen
    /// lets its timeline, transcript and engine go (`evictIdle`), and the parsed-Markdown and thumbnail caches empty.
    /// Nothing that is working or waiting on the user is touched.
    func relieveMemoryPressure(critical: Bool) {
        var evicted = 0
        for vm in sessions where vm.id != selectedID {
            guard vm.loaded || transcripts[vm.id] != nil || engines[vm.id] != nil else { continue }
            if evictIdle(vm.id, persistTimeline: false) { evicted += 1 }
        }
        Markdown.clearCaches()
        ToolThumbnailCache.removeAll()
        CardThumbnails.cache.removeAllObjects()
        Log.lifecycle.notice("memory pressure (\(critical ? "critical" : "warning", privacy: .public)): let go of \(evicted) idle chat(s) and the caches")
    }

    public func stopAll() {
        stopQueue()
        for id in Array(namingTasks.keys) { cancelNaming(id) }
        for id in runTasks.keys { stopSession(id) }
        for pool in backgroundPools.values { pool.stopAll() }
        // Stop All means everything, so unlike one chat's Stop it ends the servers the chats started too.
        for vm in sessions { ProcessManager.shared.stopAll(owner: vm.id) }
    }

    /// How long a run has to wind down after Stop before Force Stop is offered.
    static let forceStopDelay: TimeInterval = 10

    /// Force Stop: the last resort for a run that Stop couldn't end (something in it ignores cancellation), offered
    /// once it has been stopping for `forceStopDelay`. The chat is let go of now — ready for the next message, with a
    /// fresh engine and its model memory rebuilt from the timeline — and the stuck run is left to finish by itself in
    /// the background. Its token no longer matches the chat's (`isCurrentRun`), so nothing it does afterwards reaches
    /// the chat: not its results, not its clean-up.
    public func forceStopSession(_ id: String) {
        guard let vm = sessions.first(where: { $0.id == id }), vm.running else { return }
        vm.runGeneration &+= 1
        resolveAllGates(for: id, with: false)
        runTasks[id]?.cancel()
        backgroundPools[id]?.stopAll()
        // Unattended work ends here, so what it started goes too, as when it ends by itself (`finishTaskSession`).
        if queueSessions[id] != nil || automationRuns[id] != nil { ProcessManager.shared.stopAll(owner: id) }
        phasesAbandon(vm, reason: "Force-stopped.", completed: false)
        if let checkpoint = vm.goalCheckpoint, checkpoint.status == .running {
            goalCheckpointEnd(vm, checkpoint, (.stopped, nil))
        }
        endAutomationRun(vm, outcome: .stopped, status: "stopped", detail: "Force-stopped.")
        // Whatever the stuck run had in hand is gone: the next turn builds its engine afresh and replays the timeline
        // (which shows everything the run did) as the model's memory.
        engines[id] = nil
        engineKeys[id] = nil
        transcripts[id] = nil
        retryRoute[id] = nil
        endRun(vm)
        vm.acceptsSteering = false
        log.touch(id)
        vm.updatedAt = .now
        resortSessions()
        let text = "Force-stopped. Whatever was stuck may still finish in the background; nothing it does now reaches this chat."
        vm.note(text)
        log.recordItem(id, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
        settleLeftoverSteering(vm, sendNow: false)
        // The stuck engine still holds the chat's inbox: the next run gets one of its own, so a message sent into it
        // can't be taken by the old engine (whose events no longer reach the chat) and vanish.
        steeringInboxes[id] = nil
        // Letting a run go is the user's own doing too: nothing it had to offer comes up later, and the chat waits.
        askedRuns[id] = vm.runGeneration
        pausedTurns.insert(id)
        // A queue task waiting on this run goes back in line now (see `work`).
        runEnds.removeValue(forKey: id)?.finish()
    }

    /// What quitting now would cut off, for the quit question: chats working (turns, queue tasks, automations), and
    /// background agents working in chats that aren't.
    public var workAtRisk: (chats: Int, backgroundAgents: Int) {
        var chats = 0
        var agents = 0
        for vm in sessions {
            if vm.running { chats += 1 } else { agents += vm.runningBackgroundJobs.count }
        }
        return (chats, agents)
    }

    /// Anything working — a turn, a queue task, or a background agent.
    public var anythingRunning: Bool {
        !runningSessions.isEmpty || sessions.contains { !$0.runningBackgroundJobs.isEmpty }
    }

    /// `anythingRunning`, kept: it changes only when the answer flips. The menu-bar icon and the menus read this,
    /// so a background agent's job list updating doesn't rebuild the menu bar (or the app's scene) each time.
    /// Follows a moment after the change (one main-actor hop); code that needs the answer right now reads
    /// `anythingRunning`.
    public private(set) var anyWorkRunning = false
    @ObservationIgnored private var watchingWork = false

    /// Start keeping `anyWorkRunning` (once; the app model does this at launch).
    public func watchAnyWorkRunning() {
        guard !watchingWork else { return }
        watchingWork = true
        trackAnyWorkRunning()
    }

    private func trackAnyWorkRunning() {
        let now = withObservationTracking { anythingRunning } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackAnyWorkRunning() }
        }
        if anyWorkRunning != now { anyWorkRunning = now }
        // The one clock behind every "for N s" line (the working row's "model quiet", Active Agents' elapsed time and
        // "no activity"): it ticks only while something works.
        progressClock.setTicking(now)
    }

    // MARK: - Chats that need the user

    /// Whether a chat needs the user: a permission prompt waiting for an answer, or a turn that ended in an error
    /// they haven't looked at yet.
    nonisolated static func needsAttention(waitingForPermission: Bool, unseenError: Bool) -> Bool {
        waitingForPermission || unseenError
    }

    /// How many chats need the user right now.
    public var chatsNeedingAttention: Int {
        sessions.reduce(0) { $0 + (Self.needsAttention(waitingForPermission: !$1.pendingGates.isEmpty,
                                                       unseenError: $1.unseenError) ? 1 : 0) }
    }

    /// `chatsNeedingAttention`, kept: it changes only when the count does. The Dock badge, the menu-bar icon and the
    /// one bounce of the Dock icon follow it (see `AttentionSignal`), so a chat waiting on the user is seen with the
    /// window hidden or closed, instead of looking like it is still working.
    public private(set) var attentionCount = 0
    /// Told the old and new count whenever `attentionCount` changes (the app model shows it in the Dock).
    @ObservationIgnored public var onAttentionChanged: ((_ old: Int, _ new: Int) -> Void)?
    @ObservationIgnored private var watchingAttention = false
    /// Whether the user can see this chat right now (it is the open one and the app is in front): an error there
    /// needs no badge. Set in `init`; tests replace it.
    @ObservationIgnored var userIsLooking: @MainActor (String) -> Bool = { _ in false }

    /// Start keeping `attentionCount` (once; the app model does this at launch).
    public func watchAttention() {
        guard !watchingAttention else { return }
        watchingAttention = true
        trackAttention()
    }

    private func trackAttention() {
        let now = withObservationTracking { chatsNeedingAttention } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackAttention() }
        }
        guard attentionCount != now else { return }
        let old = attentionCount
        attentionCount = now
        onAttentionChanged?(old, now)
    }

    /// A turn in this chat ended in an error: unless the user is looking at it, it counts until the chat is opened.
    private func noteUnseenError(_ vm: SessionVM) {
        if !userIsLooking(vm.id) { vm.unseenError = true }
    }

    /// The clock the progress lines read (see `ProgressClock`). One for the app; tests may give a transport its own.
    @ObservationIgnored var progressClock: ProgressClock = .shared

    /// The model a chat is running on: what its turn is running on (`runningModel`), else a retry's backup, else
    /// the active route's. For the sidebar's Active Agents list.
    public func modelInUse(for sessionID: String) -> String? {
        runningModel(for: sessionID) ?? (retryRoute[sessionID] ?? config.storedRoute(for: sessionID).map(effective))?.model
    }

    /// The model the session's turn is running on right now, if a turn is in flight: the route the turn resolved
    /// at its start (`runRoute`, kept for the turn's whole run), else the engine's or a retry's — resolved
    /// against what the server serves, so a Spark swap between the turn beginning and now is followed. A chat
    /// that shows as running with no route of its own yet (a turn still resolving, or a chat marked running
    /// without one) gets the active route's, as before; nil only when nothing of this session's is running.
    ///
    /// The Active Agents list reads this rather than `modelInUse(for:)`'s fallback: a chat running a turn keeps
    /// showing its own model when the main model changes in the middle of it. Picking a model for another chat
    /// switches the app-wide main route and `resetRouteCache` forgets every chat's engine; falling back to the
    /// new main model there relabelled an ongoing agent with the model it isn't on.
    @MainActor
    func runningModel(for sessionID: String) -> String? {
        guard sessions.contains(where: { $0.id == sessionID && $0.running }) else { return nil }
        // The run's own record first (it survives `resetRouteCache` forgetting the engine), then the engine's,
        // then a retry's; a running chat with none of those yet is answered with the active route's.
        guard let profile = runRoute[sessionID]?.profile ?? engineKeys[sessionID]?.profile
              ?? retryRoute[sessionID] ?? config.storedRoute(for: sessionID).map(effective) else { return nil }
        return effective(profile).model
    }

    /// Active Agents: the nickname of the route this specific chat is actually running on, then its live model id.
    public func routeLabelInUse(for sessionID: String) -> String? {
        guard let profile = runRoute[sessionID]?.profile ?? engineKeys[sessionID]?.profile
                ?? retryRoute[sessionID] ?? config.storedRoute(for: sessionID) else { return nil }
        return profile.displayLabel(resolvedModel: effective(profile).model).combined
    }

    public func note(_ message: String) { banner = message }

    // MARK: - The fleet's routes

    /// How a route is named next to a subagent: the route's own name (e.g. "Spark 2").
    public static func routeLabel(_ route: ProviderProfile) -> String { AppConfig.routeLabel(route) }

    /// The routes subagents currently run on (see `AppConfig.workerRoutes`).
    public var workerRoutes: [ProviderProfile] { config.workerRoutes }

    // MARK: - Context window

    /// The selected chat's context budget, in tokens. Other entry points pass a session id explicitly so a
    /// background chat never measures itself against whichever chat happens to be on screen.
    @MainActor
    public func contextLimit() -> Int { contextLimit(for: selectedID) }

    /// Precedence: a user-set override wins, then a value learned by probing the server, then the model table,
    /// then a conservative default. Read-only; `ensureContextProbe` owns the network side effect.
    @MainActor
    public func contextLimit(for sessionID: String?) -> Int {
        _ = routeRevision
        guard let provider = config.storedRoute(for: sessionID) else { return FallbackContextWindow.defaultLimit }
        if let override = provider.contextWindow, override > 0 { return override }
        let learned: Int
        if let probed = probedContext[provider.routeID] {
            learned = probed
        } else {
            let model = effective(provider).model
            learned = FallbackContextWindow.limit(for: model) ?? FallbackContextWindow.defaultLimit
        }
        // The server said "too long" below the advertised window: believe it.
        if let ceiling = overflowCeiling[provider.routeID] { return min(learned, ceiling) }
        return learned
    }

    /// Wanda owns a route independently of any chat. Measure its context against that exact stored route, not whichever
    /// chat or global primary model happens to be selected.
    @MainActor
    public func contextLimit(forRouteID routeID: String?) -> Int {
        guard let routeID, let provider = config.providers.first(where: { $0.routeID == routeID }) else {
            return contextLimit(for: Optional<String>.none)
        }
        if let override = provider.contextWindow, override > 0 { return override }
        let learned: Int
        if let probed = probedContext[provider.routeID] {
            learned = probed
        } else {
            learned = FallbackContextWindow.limit(for: effective(provider).model) ?? FallbackContextWindow.defaultLimit
        }
        if let ceiling = overflowCeiling[provider.routeID] { return min(learned, ceiling) }
        return learned
    }

    @MainActor
    public func contextSource(forRouteID routeID: String?) -> String {
        guard let routeID, let provider = config.providers.first(where: { $0.routeID == routeID }) else {
            return contextSource()
        }
        if let override = provider.contextWindow, override > 0 { return "set manually in Settings" }
        if probedContext[provider.routeID] != nil { return "detected from the server" }
        if FallbackContextWindow.limit(for: effective(provider).model) != nil { return "from the built-in model table (server did not report one)" }
        return "a conservative default (server did not report one — set it in Settings)"
    }

    /// Where the current window figure came from, for `/context` and the gauge tooltip.
    @MainActor
    public func contextSource(for sessionID: String? = nil) -> String {
        _ = routeRevision
        guard let provider = config.storedRoute(for: sessionID) else { return "default" }
        if let override = provider.contextWindow, override > 0 { return "set manually in Settings" }
        if probedContext[provider.routeID] != nil { return "detected from the server" }
        if FallbackContextWindow.limit(for: effective(provider).model) != nil { return "from the built-in model table (server did not report one)" }
        return "a conservative default (server did not report one — set it in Settings)"
    }

    /// The model id actually in use for the active route (follows a swap).
    @MainActor
    public var activeModelID: String? {
        config.storedRoute(for: selectedID).map(effective)?.model
    }

    /// The user's nickname-first label for this chat's next turn, with the live model only as secondary detail.
    public func routeLabel(for sessionID: String?) -> String {
        guard let route = config.storedRoute(for: sessionID) else { return "No model" }
        return route.displayLabel(resolvedModel: effective(route).model).title
    }

    /// Select a route for one session. A running turn keeps its client and retry route; the choice applies next turn.
    @discardableResult
    public func selectRoute(_ routeID: String, for sessionID: String) -> Bool {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return false }
        guard config.selectRoute(routeID, for: sessionID) else { return false }
        if !vm.running {
            engines[sessionID] = nil
            engineKeys[sessionID] = nil
            retryRoute[sessionID] = nil
        }
        routeRevision &+= 1
        if let route = config.storedRoute(for: sessionID) {
            vm.note("This chat will use **\(route.displayLabel(resolvedModel: effective(route).model).combined)**"
                    + (vm.running ? " on its next turn; the current turn stays on its existing model." : "."))
        }
        ensureContextProbe(for: sessionID)
        return true
    }

    /// The active route as stored, without its key. What the composer reads on every redraw (the model, the window,
    /// where the window came from) needs only the route and its model; `config.activeProvider` also reads the key
    /// from the Keychain, a round trip to `securityd` on the main thread each time.
    private var activeStoredRoute: ProviderProfile? {
        guard let route = config.activeRoute else { return nil }
        return config.providers.first { $0.routeID == route }
    }

    /// The profile with the model the server actually serves.
    @MainActor
    func effective(_ provider: ProviderProfile) -> ProviderProfile {
        _ = routeRevision
        var p = provider
        if let served = routeInfo[provider.routeID]?.servedModel, !served.isEmpty { p.model = served }
        return p
    }

    /// The models a route's server listed when it was last asked (empty: not asked, or it didn't say).
    func servedModels(of route: ProviderProfile) -> [String] {
        _ = routeRevision
        return routeInfo[route.routeID]?.servedModels ?? []
    }

    /// Ask the server what it serves and how big its window is, then return the
    /// profile to use. Cached for a few seconds so `/goal` rounds don't re-ask;
    /// a failed probe keeps whatever we knew.
    @MainActor
    @discardableResult
    func resolveRoute(force: Bool = false) async -> ProviderProfile? {
        await resolveRoute(force: force, sessionID: Optional<String>.none)
    }

    @MainActor
    @discardableResult
    func resolveRoute(force: Bool = false, sessionID: String?, pinnedRouteID: String? = nil) async -> ProviderProfile? {
        let provider: ProviderProfile?
        if let pinnedRouteID, let stored = config.providers.first(where: { $0.routeID == pinnedRouteID }) {
            var resolved = stored
            let key = config.apiKey(for: stored)
            resolved.apiKey = key.isEmpty ? nil : key
            provider = resolved
        } else if pinnedRouteID != nil {
            provider = nil
        } else {
            provider = config.provider(for: sessionID)
        }
        guard let provider else { return nil }
        let routeID = provider.routeID
        let fresh = routeInfo[routeID].map { Date().timeIntervalSince($0.at) < 15 } ?? false
        if force || !fresh {
            if let info = await ProviderClients.make(provider).modelInfo(nil), !info.servedModels.isEmpty {
                let old = routeInfo[routeID]
                routeInfo[routeID] = RouteInfo(servedModel: info.id, servedModels: info.servedModels,
                                               context: info.contextWindow, at: .now)
                var changed = old?.servedModel != info.id || old?.servedModels != info.servedModels
                    || old?.context != info.contextWindow
                if let limit = info.contextWindow, limit > 0, probedContext[routeID] != limit {
                    probedContext[routeID] = limit
                    changed = true
                }
                if changed { routeRevision &+= 1 }
            }
        }
        return effective(provider)
    }

    /// Between retries of a failed model call: ask the server again what it
    /// serves (a Spark swap changes the model id; the user may have fixed the
    /// provider in Settings). Returns a client for the new route when it
    /// differs from the one the session's engine was built with.
    @MainActor
    func rerouteForRetry(sessionID: String) async -> (client: any LLMClient, model: String)? {
        // A thread with a Guardian person stays with that person whatever the main model is (see `turn`): moving
        // it would send the person's conversation, with this app's tools, to another model. (Before the probe, so
        // its retries don't ask the main route's server anything either.)
        if sessions.first(where: { $0.id == sessionID })?.person != nil { return nil }
        guard let vm = sessions.first(where: { $0.id == sessionID }),
              let pinned = runRouteIDs[sessionID], pinned.generation == vm.runGeneration else { return nil }
        guard let profile = await resolveRoute(force: true, sessionID: sessionID,
                                               pinnedRouteID: pinned.routeID) else { return nil }
        // Compare with the route the run is on now (a retry may have moved it).
        guard profile != (retryRoute[sessionID] ?? engineKeys[sessionID]?.profile) else { return nil }
        retryRoute[sessionID] = profile
        let unattended = sessions.first(where: { $0.id == sessionID }).map(isUnattended) ?? false
        return (mainClient(profile, backups: backupProfiles(unattended: unattended, excluding: profile.routeID),
                           sessionID: sessionID), profile.model)
    }

    // MARK: - Backups

    /// The routes that take over when the main model fails before answering, with their keys. Unattended work
    /// leaves out the ones whose plans allow interactive use only.
    func backupProfiles(unattended: Bool = false, excluding routeID: String? = nil) -> [ProviderProfile] {
        config.backupRoutes.filter { $0.routeID != routeID && (!unattended || !$0.isInteractiveOnly) }.map { route in
            var profile = route
            let key = config.apiKey(for: route)
            profile.apiKey = key.isEmpty ? nil : key
            return profile
        }
    }

    /// Whether a chat is doing unattended work: a queue task, a `/goal` that keeps going without the user, or
    /// carrying on by itself after its background agents finished.
    func isUnattended(_ vm: SessionVM) -> Bool {
        vm.goal != nil || queueSessions[vm.id] != nil || autoTurns.contains(vm.id)
    }

    /// A chat's client for the main model: with the backups, which take over a request the main model fails
    /// before it answers. A turn that ran on a backup says so in the chat (once per turn).
    func mainClient(_ profile: ProviderProfile, backups: [ProviderProfile], sessionID: String) -> any ProviderClient {
        ProviderClients.make(profile, backups: backups, events: ClientEvents(failover: { [weak self] notice in
            Task { @MainActor [weak self] in self?.noteFailover(notice, sessionID: sessionID) }
        }, shield: { [weak self] report in
            Task { @MainActor [weak self] in self?.noteMasked(report, sessionID: sessionID) }
        }))
    }

    /// What the shield masked for a request in this chat: a chip on the turn's answer (and, the first time a
    /// picture or a file that isn't plain text goes to a model that isn't private, a word that those can't be
    /// checked).
    private func noteMasked(_ report: ShieldReport, sessionID: String) {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return }
        if report.unchecked, !vm.toldAboutUnchecked {
            vm.toldAboutUnchecked = true
            let text = Self.uncheckedNotice
            vm.note(text)
            log.recordItem(sessionID, kind: "notice", text: text, toolName: nil, argSummary: nil, output: nil, isError: false)
        }
        guard !report.isEmpty else { return }
        // Each request masks the whole conversation, so the newest report covers the earlier ones.
        if let answer = vm.currentAnswerID {
            vm.masked[answer] = report
            vm.pendingMask = nil
        } else {
            vm.pendingMask = report
        }
    }

    static let uncheckedNotice =
        "Pictures and files that aren't plain text are sent as they are — Vision can't check them for sensitive details."

    private func noteFailover(_ notice: FailoverNotice, sessionID: String) {
        guard !failoverNoticed.contains(sessionID), let vm = sessions.first(where: { $0.id == sessionID }) else { return }
        failoverNoticed.insert(sessionID)
        vm.note(notice.text)
        log.recordItem(sessionID, kind: "notice", text: notice.text, toolName: nil, argSummary: nil, output: nil, isError: false)
    }

    /// Fire the server probe for the active route so `contextLimit` fills in a
    /// learned value. Safe to call repeatedly: one in flight at a time, and a
    /// recent answer is reused.
    @MainActor
    public func ensureContextProbe() { ensureContextProbe(for: selectedID) }

    public func ensureContextProbe(for sessionID: String?) {
        guard let provider = config.provider(for: sessionID) else { return }
        let routeID = provider.routeID
        guard !probingContext.contains(routeID) else { return }
        if let info = routeInfo[routeID], Date().timeIntervalSince(info.at) < 60 { return }
        probingContext.insert(routeID)
        Task { [weak self] in
            await self?.resolveRoute(force: true, sessionID: sessionID)
            self?.probingContext.remove(routeID)
        }
    }

    /// Forget cached probes (Settings changed the route, or the user asked).
    @MainActor
    public func resetRouteCache() {
        routeInfo.removeAll()
        resetWorkerProbes()
        probedContext.removeAll()
        overflowCeiling.removeAll()
        routeRevision &+= 1
        engines.removeAll()
        engineKeys.removeAll()
        // A running chat's retry route was resolved against the cache that was just forgotten: forget it too, so
        // its next retry re-resolves instead of comparing against a route that no longer exists. (What the run
        // is on is remembered separately — `runRoute` — and survives this.) An *idle* chat's engine key is gone
        // with the rest, and its retry route stays: `rerouteForRetry` still compares against it, and the next
        // turn's `resolveRoute` rebuilds the engine either way.
        for id in retryRoute.keys where sessions.contains(where: { $0.id == id && $0.running }) {
            retryRoute[id] = nil
        }
        ensureContextProbe()
    }

    /// How much of the context a session is using right now, in tokens.
    ///
    /// After any real turn this is the figure recorded at the end of that turn
    /// (server-reported prompt tokens when the model gives them, otherwise the
    /// character estimate of system prompt + transcript). The live draft adds
    /// on top, so the gauge tracks typing before the next send.
    @MainActor
    public func contextUsed(for sessionID: String, draft: String) -> Int {
        contextUsed(sessionID: sessionID, recorded: sessions.first { $0.id == sessionID }?.contextUsed, draft: draft)
    }

    /// `contextUsed(for:draft:)` for a chat the caller already holds: it doesn't look the chat up in `sessions`, so a
    /// view showing the gauge isn't redrawn every time the list of chats changes (a turn ending anywhere re-sorts it).
    @MainActor
    public func contextUsed(for vm: SessionVM, draft: String) -> Int {
        contextUsed(sessionID: vm.id, recorded: vm.contextUsed, draft: draft)
    }

    @MainActor
    private func contextUsed(sessionID: String, recorded: Int?, draft: String) -> Int {
        var used: Int
        if let recorded {
            used = recorded
        } else {
            // Fresh session: no turn has run, so estimate from the (empty)
            // transcript plus whatever the user is about to send. The estimate
            // is cached until the transcript actually changes — recomputing it
            // per keystroke would walk the whole transcript while the user types.
            let prompt = systemPrompts[sessionID] ?? basePrompt
            let messages = transcripts[sessionID] ?? []
            let stamp = messages.count * 1_000_003 + messages.reduce(0) { $0 + ($1.content?.count ?? 0) }
            if cachedEstimate?.0 == sessionID && cachedEstimate?.1 == stamp, let value = cachedEstimate?.2 {
                used = value
            } else {
                used = Self.estimateTokens(systemPrompt: prompt, messages: messages)
                cachedEstimate = (sessionID, stamp, used)
            }
        }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            used += max(1, trimmed.count / 4)
        }
        return used
    }

    /// (sessionID, transcript stamp, estimate) — see `contextUsed`.
    @ObservationIgnored private var cachedEstimate: (String, Int, Int)?

    /// Rough token count for a system prompt + message list.
    ///
    /// Character-based (≈ 4 chars/token) is the standard heuristic when the
    /// server won't report prompt tokens. It's a lower-ish bound for code and
    /// a good enough gauge for "how full is the context", which is all the UI
    /// needs — the exact figure arrives the moment a real turn runs.
    nonisolated static func estimateTokens(systemPrompt: String, messages: [LLMMessage]) -> Int {
        TokenEstimate.request(systemPrompt: systemPrompt, messages: messages)
    }

    // MARK: - Compaction
    //
    // When the model transcript grows toward the context window, the older
    // messages are replaced by a summary the model writes, and the recent tail
    // is kept verbatim. The engine calls this on every model call (in-loop), so
    // it also fires mid-run when tool output accumulates, and again on a server
    // overflow as a second line of defence.

    /// The engine's compaction hook: given the current request size and the full
    /// transcript, return a smaller transcript (older part summarized). No-op
    /// when under the trigger or when there's nothing old enough to fold.
    @MainActor
    public func compactTranscript(sessionID: String, used: Int, messages: [LLMMessage]) async -> [LLMMessage] {
        let limit = engineKeys[sessionID]?.window ?? contextLimit(for: sessionID)
        guard let plan = Compaction.plan(usedTokens: used, limit: limit, transcript: messages) else {
            return messages
        }
        let vm = sessions.first { $0.id == sessionID }
        vm?.activity = "Compacting conversation to fit the context window…"
        defer { vm?.activity = nil }
        guard let summary = await summarize(sessionID: sessionID, plan: plan), !Task.isCancelled else {
            // No summarizer available (no client, or it failed): keep the
            // transcript as-is; the server may still accept it, and an overflow
            // is surfaced rather than silently dropped.
            return messages
        }
        let newMessages = [LLMMessage(role: .system, content: Compaction.summaryHeader + summary)] + plan.toKeep
        applyCompaction(sessionID: sessionID, plan: plan, summary: summary, newMessages: newMessages)
        return newMessages
    }

    /// Ask the model for a continuity summary of the older part of the conversation.
    ///
    /// The summary request must fit comfortably inside the same window it is
    /// meant to protect — `Compaction.summarize` budgets it at ~40% of the
    /// limit so the input (clipped transcript) + the summary output stay well
    /// under the trigger.
    @MainActor
    private func summarize(sessionID: String, plan: Compaction.Plan) async -> String? {
        await resolveRoute(sessionID: sessionID)
        guard let profile = engineKeys[sessionID]?.profile ?? config.provider(for: sessionID).map(effective) else { return nil }
        return await Compaction.summarize(client: ProviderClients.make(profile), plan: plan, model: profile.model)
    }

    /// Rewrite the session's display + persisted log so the summarized part is
    /// replaced by a compaction divider, and point the model transcript at the
    /// new (shorter) list.
    @MainActor
    private func applyCompaction(sessionID: String, plan: Compaction.Plan,
                                 summary: String, newMessages: [LLMMessage]) {
        guard let vm = sessions.first(where: { $0.id == sessionID }) else { return }
        hydrate(vm)
        transcripts[sessionID] = newMessages
        // The summary's "Key facts" go to the harness's memory — what one long
        // conversation learned about the user or project outlives it, and is
        // offered to every later chat (never written into the code folder).
        let facts = Compaction.keyFacts(from: summary)
        if !facts.isEmpty {
            // Off the main thread (file writes, and the timeline's lock a timeline read may hold), like save_memory.
            let memory = memory, source = MemorySource(chatID: sessionID, chatTitle: vm.title)
            Task.detached(priority: .utility) { memory.recordKeyFacts(facts, source: source) }
        }
        // Reset the gauge: the model now carries a small context.
        let prompt = systemPrompts[sessionID] ?? basePrompt
        vm.contextUsed = TokenEstimate.request(systemPrompt: prompt, messages: newMessages)

        // The transcript's user messages map 1:1 onto the display's user
        // entries *since the last divider* (the transcript starts from that
        // divider's summary), so the cut is "the Nth+1 user entry after the
        // last divider", N = user messages summarized. The engine's own
        // "[Automatic message: images]" user messages have no display entry
        // and don't count. Counting (instead of matching text) keeps repeats
        // like "hi" from cutting at the wrong spot.
        let summarizedUsers = plan.toSummarize.count(where: { $0.role == .user && $0.imageSource == nil })
        let note = CompactionNote(removed: plan.toSummarize.count, summary: summary)
        let start = (vm.entries.lastIndex { $0.compaction != nil }).map { $0 + 1 } ?? 0
        var seenUsers = 0
        var cut: Int? = nil
        for i in start..<vm.entries.count {
            if case .message(let body) = vm.entries[i].kind, body.role == .user {
                if seenUsers == summarizedUsers { cut = i; break }
                seenUsers += 1
            }
        }
        // Earlier messages stay visible above the divider (replay starts from
        // the divider, so they are not sent to the model again). A cut inside
        // one long turn has no later user entry: the divider goes at the end.
        let marker = ChatEntry(kind: .compaction(note))
        vm.entries.insert(marker, at: cut ?? vm.entries.count)
        // Re-sync the persisted log so a restart reloads the compacted conversation.
        if vm.loaded { log.resync(sessionID, rows: Self.logRows(for: vm.entries, sessionID: sessionID)) }
    }

    /// Rebuild persisted log rows from the current display entries. This is the
    /// single place that turns a (possibly compacted) session into storage.
    static func logRows(for entries: [ChatEntry], sessionID: String) -> [LogItemRow] {
        var out: [LogItemRow] = []
        var seq = 0
        // A message sent into a running turn reaches the timeline on disk when the agent reads it (see `steered`).
        for entry in entries where entry.message?.steer != .waiting {
            let (kind, text, toolName, argSummary, output, isError) = logRowFields(for: entry)
            out.append(LogItemRow(sessionID: sessionID, seq: seq, kind: kind, text: text,
                                  toolName: toolName, argSummary: argSummary, output: output,
                                  isError: isError, at: entry.at, stats: entry.message?.stats,
                                  edits: entry.tool.flatMap { $0.edits.isEmpty ? nil : $0.edits },
                                  steered: entry.message?.steer != nil))
            seq += 1
        }
        return out
    }

    /// Map one display entry to its persisted-row fields.
    private static func logRowFields(for entry: ChatEntry)
        -> (kind: String, text: String?, toolName: String?, argSummary: String?, output: String?, isError: Bool) {
        switch entry.kind {
        case .message(let body):
            switch body.role {
            case .user: return ("user", body.text, nil, nil, nil, false)
            case .assistant: return ("assistant", body.text, nil, nil, nil, false)
            case .notice: return ("notice", body.text, nil, nil, nil, false)
            case .error: return ("error", body.text, nil, nil, nil, true)
            }
        case .tool(let a):
            return ("tool", a.summary, a.name, a.preview, a.output, a.isOk == false)
        case .todos(let items):
            return ("todos", nil, nil, nil, WorkPlan.stored(items), false)
        case .ticks(let ticks):
            return ("ticks", "✓ \(ticks.line)", nil, nil, ticks.stored, false)
        case .compaction(let note):
            // The removed count rides in argSummary so a reloaded divider still
            // says how much was folded away.
            return ("compaction", note.summary, "compaction", String(note.removed), nil, false)
        case .shots(let shots):
            return ("shots", shots.goal, nil, shots.subject, shots.stored, false)
        }
    }

    public static func describe(_ error: Error) -> String {
        if let llm = error as? LLMError {
            return llm.errorDescription ?? "\(llm)"
        }
        return error.localizedDescription
    }
}

/// The per-chat outcome chip and the durable ledger's outcome are the same
/// vocabulary; the ledger's shape is Codable (its file outlives the app).
extension PromptHistoryRecord.Outcome {
    init(_ outcome: SessionVM.PromptRecord.Outcome) {
        switch outcome {
        case .none: self = .working
        case .completed(let evidence): self = .completed(evidence: evidence)
        case .blocked(let reason): self = .blocked(reason: reason)
        case .failed(let reason): self = .failed(reason: reason)
        case .stopped: self = .stopped
        }
    }
}