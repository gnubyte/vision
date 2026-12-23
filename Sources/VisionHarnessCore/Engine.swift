import Foundation

// MARK: - Engine events (observed by the UI)

public enum EngineEvent: Sendable {
    /// A chunk of assistant text arrived.
    case textDelta(String)
    /// A chunk of the model's reasoning arrived (shown live, not kept).
    case reasoningDelta(String)
    /// The assistant's message for this turn is complete (text + any tool calls).
    case assistantMessage(id: String, text: String, calls: [ToolCall])
    /// A tool call is about to execute.
    case toolStarted(id: String, name: String, preview: String)
    /// A tool call finished. `summary` is a one-line headline; `output` is the
    /// full (already length-capped) result the UI reveals on demand.
    case toolFinished(id: String, name: String, ok: Bool, summary: String, output: String)
    /// Images a tool produced (screenshots, frames); the UI shows them on the tool card. At the size they were
    /// captured when the tool kept that (`ToolResult.originals`): the model's copies are smaller.
    case toolImages(id: String, images: [MessageAttachment])
    /// Clips a tool made for the user to play (`record_video`), kept on disk.
    case toolClips(id: String, clips: [RecordedClip])
    /// Files a tool created, modified, or deleted — the editor reloads on these.
    case filesChanged([FileChange])
    /// The whole run finished cleanly.
    case finished(usage: LLMUsage?)
    /// The model asked for something the policy flagged; `id` pairs with toolFinished
    /// once the user's decision lands (approved: executes; denied: recorded as denial).
    case permissionQuestion(id: String, name: String, detail: String)
    /// A tool pushed a todo list for the UI.
    case todos([TodoItem])
    /// The run failed (network error, provider error, …).
    case failed(String)
    /// A model call failed for a reason that can fix itself (timeout, server
    /// down/restarting/swapping, overloaded); the engine waits `delay` seconds
    /// and tries again. Any text streamed by the failed attempt is void — the
    /// retry streams the reply from the start.
    case retrying(attempt: Int, delay: TimeInterval, reason: String)
    /// A model call succeeded after `attempts` failed tries.
    case recovered(attempts: Int)
    /// Messages the user sent mid-run reached the model (see `SteeringInbox`), oldest first. They went as one
    /// user message.
    case steered([SteerMessage])
    /// The route's server runs only a few requests at a time and all are busy: the model call waits its turn in
    /// the app (see `ModelRequestGate`). `ahead` is how many requests are in line before it (0 = next); nil once
    /// it has its slot and the request goes out.
    case waitingForModelSlot(ahead: Int?)
}

/// Everything a run returns to its caller.
public struct RunResult: Sendable {
    /// Full message list, ready to feed back next run.
    public let messages: [LLMMessage]
    public let usage: LLMUsage?
    public let deniedCount: Int
    /// The assistant text of the final turn (empty if the run was cut off mid-tools).
    public let finalText: String
    /// Prompt tokens on the final model call — a good measure of how full the
    /// context is now. Nil when the server didn't report per-request usage.
    public let lastPromptTokens: Int?
    /// True when the run stopped because it used its whole iteration budget
    /// while the model still wanted to call tools (it did not finish).
    public let hitIterationLimit: Bool
    /// The last non-empty assistant text of the run. Usually `finalText`, but
    /// when the model wrote its conclusion alongside a last tool call and then
    /// ended with an empty message, this still carries the conclusion.
    public let lastReplyText: String
    /// True when the run was ended for going in circles (the same calls giving
    /// the same result, over and over, see `CircleWatch`) rather than for
    /// finishing. A subagent whose run stalled reports it as a failure.
    public let stalled: Bool
    /// What the last reply stopped short of, when the run ended there anyway: the model had been asked to follow
    /// through as often as it may be in a row (see `FollowThrough`). Nil when the reply reads as a finished one.
    public let unfinished: FollowThrough.Gap?
    /// Which calls had only been repeating themselves when the run used up its steps: hand it to the run that carries
    /// on with the same work (`Engine.run(circles:)`), so a circle longer than one run is still noticed. Nil unless
    /// `hitIterationLimit`.
    public let circles: CircleWatch?
    /// Tokens, decode speed and timing over the run's model calls, for the reply's footer. Nil when no call
    /// finished.
    public let generation: GenerationStats?

    public init(messages: [LLMMessage], usage: LLMUsage?, deniedCount: Int,
                finalText: String, lastPromptTokens: Int? = nil, hitIterationLimit: Bool = false,
                lastReplyText: String? = nil, stalled: Bool = false, generation: GenerationStats? = nil,
                unfinished: FollowThrough.Gap? = nil, circles: CircleWatch? = nil) {
        self.messages = messages
        self.usage = usage
        self.deniedCount = deniedCount
        self.finalText = finalText
        self.lastPromptTokens = lastPromptTokens
        self.hitIterationLimit = hitIterationLimit
        self.lastReplyText = lastReplyText ?? finalText
        self.stalled = stalled
        self.generation = generation
        self.unfinished = unfinished
        self.circles = circles
    }
}

/// A live copy of the transcript while a run is in flight. When a run throws
/// or is cancelled part-way, the caller keeps the work that already happened
/// (tool calls that ran and their results) instead of rolling the model's
/// memory back to before the run while the files on disk moved on.
public final class RunProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [LLMMessage]?
    /// Something beyond the run's own user message happened (a reply, a tool
    /// result, a compaction) — tracked as a flag, not by length, because an
    /// in-run compaction shrinks the list below where it started.
    private var progressed = false
    /// Background agents' reports this run took to give the model. If the run dies before the model
    /// has seen them, the host puts them back (`BackgroundAgents.requeue`) so they are not lost.
    private var taken: [BackgroundAgents.Job] = []

    public init() {}

    func begin(baseCount: Int) {
        lock.lock(); defer { lock.unlock() }
        latest = nil
        progressed = false
        taken = []
    }

    func noteReports(_ jobs: [BackgroundAgents.Job]) {
        guard !jobs.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        taken.append(contentsOf: jobs)
    }

    /// The finished background agents' reports this run took for the model (see `noteReports`).
    public var takenReports: [BackgroundAgents.Job] {
        lock.lock(); defer { lock.unlock() }
        return taken
    }

    func update(_ messages: [LLMMessage], progressed: Bool = true) {
        lock.lock(); defer { lock.unlock() }
        latest = messages
        if progressed { self.progressed = true }
    }

    /// The transcript to keep after an interrupted run, or nil when the run got
    /// no further than its own user message (nothing worth keeping — and two
    /// user messages in a row upset strict chat templates). Tool calls left
    /// without a result are closed with a stub so the transcript stays a valid
    /// request.
    public var salvaged: [LLMMessage]? {
        lock.lock(); defer { lock.unlock() }
        guard let latest, progressed else { return nil }
        return Engine.closingDanglingToolCalls(latest)
    }
}


public struct EngineConfig: Sendable {
    /// The most steps (model calls) one run may take. Nil: no cap — the run goes on until the model is done, the
    /// user stops it, or an error ends it.
    public var maxIterations: Int?
    public var toolTimeout: TimeInterval
    public var model: String
    public var temperature: Double?
    public var maxOutputTokens: Int?
    /// The model's context window in tokens. When set, the run auto-compacts
    /// the transcript as it approaches the limit (see `Engine.compaction`).
    /// Nil disables in-run compaction.
    public var contextWindow: Int?
    /// The most times one run may compact, as a runaway guard (0 = never). Nil = automatic: a run keeps compacting
    /// for as long as compacting works (see `CompactionBudget`), up to a fifth of its step budget when it has one.
    public var maxCompactions: Int?
    /// Thinking level sent with every model call; nil = the provider default.
    public var thinking: ThinkingLevel?
    /// How many tool-image messages (screenshots, frames) stay in the request;
    /// older ones are replaced by a short note so a long debugging session
    /// doesn't fill the window with stale pictures.
    public var maxToolImageMessages: Int
    /// False when the model can't take images: tool images go to the user only,
    /// and the tool result says so, so the agent falls back to text (logs, ui_tree).
    public var visionEnabled: Bool
    /// How model calls that fail transiently (timeouts, server down, overloaded)
    /// are retried. Standard: indefinitely, with backoff, until cancelled.
    public var retry: RetryPolicy
    /// At the step limit, ask the model for a final report with no further work,
    /// so a subagent that ran out of steps still hands back what it found.
    public var wrapUpAtLimit: Bool = false
    /// 0 for a chat's own engine, 1 for a subagent (handed to the tools as
    /// `ToolContext.depth`, which is what stops a subagent spawning subagents).
    public var depth: Int = 0
    /// Unattended work (a queue task, `/goal`): handed to the tools as `ToolContext.unattended`.
    public var unattended = false
    /// The chat that owns the background processes this run starts (handed to the tools as
    /// `ToolContext.processOwner`; a subagent keeps its parent's).
    public var processOwner: String?
    /// Who this run is to the other agents in the folder (see `WorkspaceClaims`). Set for a subagent's run; nil = the
    /// chat's own agent.
    var claimant: Claimant?
    /// How many pictures one request may carry, and how much of the window they may take. Older pictures roll
    /// off (see `ImageRollOff`); a server that names a lower limit corrects this for the rest of the run.
    public var imageBudget: ImageBudget = .standard
    /// The server reads attached files itself (OpenAI's own API, Amazon Bedrock): they are sent as files.
    /// Everywhere else — every local server — a file is turned into text or page pictures first.
    public var nativeFileAttachments = false
    /// Where rolled-off pictures are kept so the model can be pointed back at them. Nil: they are only named.
    public var attachmentStore: AttachmentStore?
    /// Where the clips `record_video` makes are kept (see `WorkFiles`). Nil: with the pictures above.
    public var clipStore: AttachmentStore?
    /// The server said how many pictures it really takes: the host remembers it for the route.
    public var onImageLimit: (@Sendable (Int) -> Void)?

    public init(maxIterations: Int? = 30, toolTimeout: TimeInterval = 300,
                model: String, temperature: Double? = nil, maxOutputTokens: Int? = nil,
                contextWindow: Int? = nil, maxCompactions: Int? = nil,
                thinking: ThinkingLevel? = nil,
                maxToolImageMessages: Int = 3, visionEnabled: Bool = true,
                retry: RetryPolicy = .standard) {
        self.maxIterations = maxIterations
        self.toolTimeout = toolTimeout
        self.model = model
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
        self.contextWindow = contextWindow
        self.maxCompactions = maxCompactions
        self.thinking = thinking
        self.maxToolImageMessages = maxToolImageMessages
        self.visionEnabled = visionEnabled
        self.retry = retry
    }
}

// MARK: - The engine

/// Agent engine: one `run` takes the current transcript and returns the
/// extended one, emitting events along the way. The transcript stays with the
/// caller, which keeps persistence trivial.
public struct Engine: Sendable {
    /// Puts a question to the user: which call it is about, its tool, and what it would do.
    public typealias PermissionGate = @Sendable (_ id: String, _ name: String, _ detail: String) async -> Bool

    public let client: any LLMClient
    public let registry: ToolRegistry
    public let systemPrompt: String
    public let config: EngineConfig
    /// Workspace + policy for the run.
    public let workspace: URL
    public let policy: PermissionPolicy
    /// Ask the user whether a flagged tool call may proceed.
    /// Return `true` to approve, `false` to deny.
    public let permissionGate: PermissionGate
    /// Where structured todos are pushed for UI rendering.
    public let onTodos: @Sendable ([TodoItem]) -> Void
    /// Optional auto-compaction hook: given the current request size and the
    /// transcript, returns a smaller transcript (older messages replaced by a
    /// summary) when it is over budget. When nil, or when it throws/returns the
    /// input unchanged, the run proceeds as-is.
    public let compaction: (@Sendable (_ used: Int, _ transcript: [LLMMessage]) async throws -> [LLMMessage])?
    /// Screen/computer approvals for this chat (persist across engine rebuilds).
    public let computerGrants: ComputerGrants
    /// Called before each retry of a failed model call: the host re-resolves
    /// the route (the server may have swapped models, or the user fixed the
    /// provider in Settings) and returns the client + model id to use from now
    /// on, or nil to keep the current ones.
    public let reroute: (@Sendable () async -> (client: any LLMClient, model: String)?)?
    /// Credentials the agent can use as `{{vault:NAME}}` (substituted when a
    /// tool runs, scrubbed from every tool result), and this chat's approvals.
    public let vault: CredentialVault?
    public let vaultGrants: VaultGrants
    /// Background subagents launched from this chat; their results are handed
    /// to the model automatically when they finish.
    public let backgroundAgents: BackgroundAgents?
    /// The model servers subagents run on (see `AgentFleet`); nil = this
    /// engine's own client.
    public let fleet: AgentFleet?
    /// Where this chat's subagent runs are recorded for the UI.
    public let roster: AgentRoster?
    /// The kinds of subagent this chat offers.
    public let agentTypes: AgentCatalog?
    /// What this chat's agent has read and written (persists across engine rebuilds when the host passes one in).
    public let fileLedger: FileLedger
    /// Messages the user sends while this engine runs: read before each model call, so the model can change course
    /// mid-run instead of the message waiting for the run to end. Nil: no steering.
    public let steering: SteeringInbox?
    /// Which files agents are changing right now, shared by every chat of the app. Nil = nobody keeps track.
    public let claims: WorkspaceClaims?

    public init(client: any LLMClient,
                registry: ToolRegistry,
                systemPrompt: String,
                config: EngineConfig,
                workspace: URL,
                policy: PermissionPolicy,
                permissionGate: @escaping @Sendable (String, String, String) async -> Bool,
                onTodos: @escaping @Sendable ([TodoItem]) -> Void = { _ in },
                compaction: (@Sendable (Int, [LLMMessage]) async throws -> [LLMMessage])? = nil,
                computerGrants: ComputerGrants = ComputerGrants(),
                reroute: (@Sendable () async -> (client: any LLMClient, model: String)?)? = nil,
                vault: CredentialVault? = nil,
                vaultGrants: VaultGrants = VaultGrants(),
                backgroundAgents: BackgroundAgents? = nil,
                fleet: AgentFleet? = nil,
                roster: AgentRoster? = nil,
                agentTypes: AgentCatalog? = nil,
                fileLedger: FileLedger = FileLedger(),
                steering: SteeringInbox? = nil,
                claims: WorkspaceClaims? = nil) {
        self.fileLedger = fileLedger
        self.steering = steering
        self.claims = claims
        self.client = client
        self.registry = registry
        self.systemPrompt = systemPrompt
        self.config = config
        self.workspace = workspace
        self.policy = policy
        // Full access means nothing asks: not the shell, not a plugin, not a device, not an "ask first" vault
        // credential, not a paid integration. Every tool's question goes through this gate, and so does every
        // subagent's (they inherit it), so answering here covers them all. Plan mode's refusals are denials, not
        // questions, and still apply under the plan preset.
        self.permissionGate = PermissionPolicy.gate(permissionGate, for: policy.preset)
        self.onTodos = onTodos
        self.compaction = compaction
        self.computerGrants = computerGrants
        self.reroute = reroute
        self.vault = vault
        self.vaultGrants = vaultGrants
        self.backgroundAgents = backgroundAgents
        self.fleet = fleet
        self.roster = roster
        self.agentTypes = agentTypes
    }

    /// Convenience for tests / subagents with auto-approval.
    public static func autoApproving(client: any LLMClient,
                                     registry: ToolRegistry,
                                     systemPrompt: String,
                                     config: EngineConfig,
                                     workspace: URL,
                                     policy: PermissionPolicy) -> Engine {
        Engine(client: client, registry: registry, systemPrompt: systemPrompt,
               config: config, workspace: workspace, policy: policy,
               permissionGate: { _, _, _ in true })
    }

    // MARK: - Run

    /// Drive one user turn to completion, executing tool calls along the way.
    /// Emits events to `sink` as they happen. `progress`, when given, tracks
    /// the transcript as it grows so a caller whose run throws can keep the
    /// work already done (see `RunProgress.salvaged`). `circles` is what an
    /// earlier part of the same work had already repeated (`RunResult.circles`).
    /// `plan` is the chat's step list as it stands, for `todo_write` to change;
    /// `carriesOnPlan` says the run goes on with the work it was made for, and
    /// `mayCarryOnPlan` that it may well do so (the user didn't say).
    /// `toShow` is asked when the run is about to end: what the user should
    /// still be shown of it, nil for nothing (see `ClosingAsk`).
    @discardableResult
    public func run(messages input: [LLMMessage],
                    userText: String,
                    userAttachments: [MessageAttachment] = [],
                    circles earlierCircles: CircleWatch? = nil,
                    plan: [TodoItem] = [],
                    carriesOnPlan: Bool = false,
                    mayCarryOnPlan: Bool = false,
                    progress: RunProgress? = nil,
                    toShow: ShowWork.Check? = nil,
                    sink: @escaping @Sendable (EngineEvent) -> Void) async throws -> RunResult {
        // The chat's own agent is at work in the folder for as long as it runs. It claims no files. (A subagent is
        // entered by whoever started it, for its whole task.)
        // (An id for each run: one that Force Stop let go of may end while the chat's next one is at work.)
        let claimant = config.claimant ?? Claimant(id: "chat:" + UUID().uuidString, name: "the main agent",
                                                   chat: config.processOwner, isSubagent: false)
        if config.claimant == nil { claims?.begin(claimant, in: workspace) }
        defer { if config.claimant == nil { claims?.end(claimant) } }

        var messages = input
        progress?.begin(baseCount: input.count)
        if !userText.isEmpty || !userAttachments.isEmpty {
            // Files become text and scanned pages become pictures here, once: a model server reads nothing else.
            // (A server that reads files itself — OpenAI, Bedrock — gets them as they are.)
            let digest = config.nativeFileAttachments
                ? AttachmentDigest.Result(text: userText, attachments: userAttachments.map {
                    $0.kind == .image ? AttachmentDigest.downscaled($0, longEdge: 1_568) : $0 })
                : AttachmentDigest.prepare(text: userText, attachments: userAttachments,
                                           options: .init(vision: config.visionEnabled))
            messages.append(.user(digest.text,
                                  attachments: digest.attachments.isEmpty ? nil : digest.attachments))
        }
        // Background agents that finished since the last turn report in.
        // (Taken first, then noted: `progress?.noteReports(take…())` would not take them at all without a tracker.)
        let reports = Self.takeBackgroundResults(&messages, from: backgroundAgents, workspace: workspace)
        progress?.noteReports(reports)
        progress?.update(messages, progressed: false)
        var usage: LLMUsage? = nil
        // Tokens, speed and timing for the reply's footer.
        var meter = GenerationMeter()
        var denied = 0
        var finalText = ""
        var lastReplyText = ""
        var lastPromptTokens: Int? = nil
        // How many more times this run may compact (see `CompactionBudget`).
        var compactions = CompactionBudget(ceiling: config.maxCompactions ?? CompactionBudget.ceiling(steps: config.maxIterations))
        // The same call made again and again with the same result (the same edit that doesn't match, the same
        // command that fails, the same file read once more): from the third time the result says so, which is
        // usually what it takes for a model to change course. One that never does is stopped (see `CircleWatch`).
        var circles = earlierCircles ?? CircleWatch()
        // A model that has been working with tools and then sends back nothing at all (reasoning only, or a tool
        // call so malformed it didn't parse) hasn't finished: it is asked once or twice to carry on or to say
        // what it did, instead of the run ending as if a blank were the answer.
        var ranTools = false
        var emptyRepliesInARow = 0
        // A reply that stops short — it says what it will do next and calls nothing, writes its tool call as text
        // that didn't parse, or runs into the output limit — is asked to follow through rather than ending the run
        // (see `FollowThrough`), a bounded number of times in a row. A tool call starts these counts again: there is
        // no total, which would end a long run over stops that each led to more work.
        var followUpsInARow = 0
        var cutOffsInARow = 0
        // The step list, and whether the work has got ahead of it (see `PlanKeeper`).
        var keeper = PlanKeeper(plan: plan, carriedOn: carriesOnPlan, maybeCarriedOn: mayCarryOnPlan)
        // (A subagent's plan is on no screen, and plan mode ends on its plan.)
        let keepsPlan = config.depth == 0 && policy.preset != .plan
        // What the run was asked about when it was about to end, once (see `ClosingAsk`).
        var closing: ClosingAsk?
        // Whether the user has turned something down in this run, since they last wrote. Every question goes through
        // here, also those a tool or a subagent asks.
        let refusals = Refusals()
        let askUser = refusals.noting(permissionGate)
        // How far the rough size estimate (characters / 4) is under what the server counts. Code and JSON run
        // nearer three characters a token, and the tool list isn't in the estimate at all: every reply's real
        // prompt size corrects it, so compaction starts before the window is full rather than after.
        var estimateScale = 1.0
        // The route can change under a long run: a retry after the Spark
        // swapped models continues on whatever it serves now.
        var client = self.client
        var model = config.model
        // The picture budget for this run; lowered when the server names a smaller limit than the route's.
        var imageBudget = config.imageBudget
        var imageLimitCorrections = 0

        // The transcript's size by the same (corrected) estimate that sets compaction off.
        func estimatedUse() -> Int {
            Int(Double(TokenEstimate.request(systemPrompt: systemPrompt, messages: messages)) * estimateScale)
        }
        // Gives the model the reports of the background agents that have finished. One that failed is a failure like any
        // other call's: a model that starts it again each time is going in circles.
        func handOverReports() -> [BackgroundAgents.Job] {
            let reports = Self.takeBackgroundResults(&messages, from: backgroundAgents, workspace: workspace)
            guard !reports.isEmpty else { return [] }
            progress?.noteReports(reports)
            progress?.update(messages)
            for job in reports where job.status == .failed {
                circles.note(ToolCall(id: job.id, name: AgentTool.name, arguments: job.description),
                             output: job.report ?? "", failed: true)
            }
            closing?.interrupted(byUser: false)
            return reports
        }
        // What a run that is about to end left open and should be asked about. Every reason goes in one message
        // (`ClosingAsk.message`), and a run is asked once: whatever else is to be asked at the end belongs in here.
        func closingReasons() async -> [ClosingReason] {
            guard keepsPlan else { return [] }
            // Not when somebody else has the next word: the user, or background agents that are still at it.
            if FollowThrough.handsTurnBack(lastReplyText) { return [] }
            if case .blocked = GoalProtocol.status(of: lastReplyText) { return [] }
            if let pool = backgroundAgents, pool.hasUnreported || !pool.running.isEmpty { return [] }
            var reasons: [ClosingReason] = []
            if keeper.hasOpenSteps, keeper.hasBegun {
                if !refusals.any {
                    reasons.append(.openPlan(keeper.plan, settling: keeper.isAGuess ? .ifItIsForThis : .doTheRest))
                } else if !keeper.isAGuess {
                    reasons.append(.openPlan(keeper.plan, settling: .tickOnly))
                }
            }
            // (Last: what is still to be done comes before the picture of it.)
            if var work = await toShow?.owed() {
                work.sees = config.visionEnabled
                reasons.append(.showWork(work))
            }
            return reasons
        }
        // Whether what the run was asked about has been seen to.
        func isSettled(_ reason: ClosingReason) -> Bool {
            switch reason {
            case .openPlan: !keeper.hasOpenSteps
            // (It takes tools that are seen, and so ends as `showing` does.)
            case .showWork: false
            }
        }
        // Whether the user may be asked for what a tool needs. Not about a picture nobody asked for, and not over what a run
        // left open once they have said no to part of it.
        func mayAsk(for tool: String) -> Bool {
            guard let ask = closing else { return true }
            return !refusals.any && ask.mayAsk(for: tool)
        }
        // Where a call's question goes: to the user, or nowhere.
        func gate(for tool: String) -> PermissionGate {
            guard mayAsk(for: tool) else { return PermissionPolicy.gate({ _, _, _ in false }, for: policy.preset) }
            guard let ask = closing, tool == AgentTool.name || tool == DelegateTool.name else { return askUser }
            // (A subagent asks for its own tools through this one: about looking at the work, nobody is asked there either.)
            return PermissionPolicy.gate({ id, name, detail in
                guard ask.mayAsk(for: name) else { return false }
                return await askUser(id, name, detail)
            }, for: policy.preset)
        }
        // What the run ends with: its latest words, or those from before it was asked to settle something.
        func lastWords() -> (finalText: String, lastReplyText: String) {
            let said = (finalText: finalText, lastReplyText: lastReplyText)
            guard let ask = closing else { return said }
            return ask.ending(finalText: said.finalText, lastReplyText: said.lastReplyText, stepsOpen: keeper.hasOpenSteps)
        }
        // The result of a run that was asked, and only settled things: its closing reply is still its last word.
        func settledResult(_ ask: ClosingAsk) -> RunResult {
            messages = ask.settled(messages)
            progress?.update(messages)
            sink(.finished(usage: usage))
            return RunResult(messages: messages, usage: usage, deniedCount: denied,
                             finalText: ask.finalText, lastPromptTokens: lastPromptTokens,
                             lastReplyText: ask.lastReplyText, generation: meter.stats())
        }
        // Stop. A run that had its closing reply, and was only settling its plan or showing its work since, ends with that
        // reply and its verdict: it was finished before anyone pressed anything. Otherwise it is cut off as ever.
        func stopped() throws -> RunResult {
            guard let ask = closing, !ask.worked else { throw CancellationError() }
            messages = Self.closingDanglingToolCalls(messages)
            return settledResult(ask)
        }
        // Whether a compaction made room: the transcript is back under the trigger, or it fits the window and
        // the compaction freed a tenth of it. The second matters on a small window whose system prompt and tool
        // list alone sit near the trigger: there no compaction gets under it, yet each one still buys steps.
        func compactionMadeRoom(before: Int) -> Bool {
            guard let window = config.contextWindow, window > 0 else { return true }
            let after = estimatedUse()
            if after < Int(Double(window) * Compaction.triggerFraction) { return true }
            return after < window && before - after >= window / 10
        }

        // What a tool may touch while it runs — with the route as it stands now (a retry may have moved it).
        func makeContext(for tool: String) -> ToolContext {
            var context = ToolContext(
                        workspace: workspace, policy: policy,
                        client: client, registry: registry,
                        depth: config.depth, model: model,
                        contextWindow: config.contextWindow,
                        thinking: config.thinking,
                        requestPermission: gate(for: tool),
                        vault: vault, vaultGrants: vaultGrants,
                        backgroundAgents: backgroundAgents,
                        fleet: fleet, roster: roster, agentTypes: agentTypes,
                        retry: config.retry, visionEnabled: config.visionEnabled,
                        temperature: config.temperature, maxOutputTokens: config.maxOutputTokens,
                        unattended: config.unattended, fileLedger: fileLedger,
                        processOwner: config.processOwner,
                        claims: claims, claimant: claimant)
            context.todos = keeper.plan
            context.todosAreCurrent = keeper.isOurs
            context.todosAreAGuess = keeper.isAGuess
            context.attachments = config.clipStore ?? config.attachmentStore
            return context
        }

        // What the user sent while the run works joins the conversation here, between steps — never between a tool
        // call and its result: every call of the previous step has its answer by now.
        func deliverSteering() {
            guard let inbox = steering, inbox.hasWaiting else { return }
            let taken = inbox.deliver()
            guard !taken.isEmpty else { return }
            messages.append(steeringMessage(for: taken))
            // A new instruction is progress: the same call failing before it is not "again" after it.
            circles.startOver()
            closing?.interrupted(byUser: true)
            // (What they said no to before may be just what they want now.)
            refusals.forget()
            progress?.update(messages)
            sink(.steered(taken))
        }

        // Without a cap the run ends when the model is done (or is stopped, or fails), however many steps that takes.
        let stepLimit = config.maxIterations ?? Int.max
        for iteration in 0..<stepLimit {
            if Task.isCancelled { return try stopped() }
            deliverSteering()
            // The run is only settling what it left open: nothing of that goes in front of its closing reply.
            var settling = closing.map { !$0.goesOn } ?? false
            // It is bringing its work up to show it: that is seen, and its words are once they are known to be more than
            // the closing reply again.
            let showing = closing?.showing ?? false
            func tell(_ event: EngineEvent) { if !settling { sink(event) } }

            // -- Model turn (retried while the server is unavailable) --
            var text = ""
            var calls: [ToolCall] = []
            var turnUsage: LLMUsage? = nil
            var providerState: String? = nil
            var finishReason: String? = nil
            var estimatedAtCall = 0
            var failures = 0
            // HTTP 500s get a bounded number of tries of their own — counted
            // apart from outage retries, so a 500 after a long outage still
            // gets its full allowance.
            var limitedFailures = 0
            modelCall: while true {
                if Task.isCancelled { return try stopped() }

                // Auto-compaction: keep the request inside the context window.
                // Re-checked on every attempt — a retry after an outage may
                // still need it, and a failed summarizer gets another chance.
                if let window = config.contextWindow, window > 0,
                   compaction != nil, compactions.allowed {
                    let used = Int(Double(TokenEstimate.request(systemPrompt: systemPrompt, messages: messages)) * estimateScale)
                    if used >= Int(Double(window) * Compaction.triggerFraction) {
                        do {
                            let out = try await compaction!(used, messages)
                            if out.count < messages.count {
                                messages = out
                                compactions.record(fits: compactionMadeRoom(before: used))
                                progress?.update(messages)
                            }
                        } catch {
                            // Compaction failed: proceed as-is; a server overflow is
                            // the second line of defence below.
                        }
                    }
                }
                if Task.isCancelled { return try stopped() }

                Self.pruneToolImages(&messages, keep: config.maxToolImageMessages)
                // Keep the request inside the model's picture limit: the newest pictures travel, older ones
                // roll off to disk with a note saying where they are.
                if ImageRollOff.fit(&messages, budget: imageBudget, store: config.attachmentStore).rolledOff > 0 {
                    progress?.update(messages, progressed: false)
                }
                estimatedAtCall = TokenEstimate.request(systemPrompt: systemPrompt, messages: messages)

                let request = LLMRequest(
                    systemPrompt: systemPrompt,
                    messages: messages,
                    tools: registry.specs,
                    model: model,
                    temperature: config.temperature,
                    maxTokens: config.maxOutputTokens,
                    thinking: config.thinking
                )

                text = ""
                calls = []
                turnUsage = nil
                providerState = nil
                finishReason = nil
                meter.callStarted()
                do {
                    // A server that is out of request slots makes the call wait in the app; the chat hears where it
                    // stands.
                    for try await event in Self.stream(request, on: client, sink: sink) {
                        if Task.isCancelled { return try stopped() }
                        switch event {
                        case .text(let d):
                            text += d
                            meter.streamed(d)
                            if !showing { tell(.textDelta(d)) }
                        case .reasoning(let r):
                            meter.streamed(r)
                            sink(.reasoningDelta(r))
                        case .done(let c, let finish, let u, let state):
                            calls = c
                            finishReason = finish
                            turnUsage = u
                            providerState = state
                        }
                    }
                    // A stream cancelled by Stop ends quietly rather than
                    // throwing; its partial text must not pass as a reply.
                    if Task.isCancelled { return try stopped() }
                    meter.callFinished(usage: turnUsage,
                                       extraCharacters: calls.reduce(0) { $0 + $1.name.count + $1.arguments.raw.count })
                    // Only a reply that arrived whole counts as recovery — a
                    // stream that starts and is cut off again is another failure.
                    if failures > 0 { sink(.recovered(attempts: failures)) }
                    compactions.answered()
                    break modelCall
                } catch {
                    meter.callFailed()
                    if error is CancellationError || Task.isCancelled { return try stopped() }
                    // The server said the request overflowed its real window. If we
                    // can still compact, do it and retry this call.
                    if case LLMError.overflow = error,
                       compaction != nil, compactions.allowed {
                        // The server's word beats our estimate (which undercounts
                        // code and JSON): report at least a full window so the
                        // hook compacts even when the estimate looks fine.
                        let used = max(TokenEstimate.request(systemPrompt: systemPrompt, messages: messages),
                                       config.contextWindow ?? 0)
                        let before = estimatedUse()
                        if let out = try? await compaction!(used, messages), out.count < messages.count {
                            messages = out
                            // An overflow straight after a compaction means that compaction didn't make room,
                            // whatever the estimate says.
                            compactions.record(fits: !compactions.unanswered && compactionMadeRoom(before: before))
                            progress?.update(messages)
                            continue modelCall
                        }
                    }
                    // The server takes fewer pictures than were sent: learn its limit, roll the oldest
                    // off and ask again, instead of failing the turn (and every turn after it).
                    let sentImages = ImageRollOff.imageCount(messages)
                    if imageLimitCorrections < 4,
                       let limit = ImageLimit.learned(from: error, sent: sentImages), limit < sentImages {
                        imageLimitCorrections += 1
                        imageBudget.maxImages = limit
                        config.onImageLimit?(limit)
                        continue modelCall
                    }
                    // Timeouts, a server that is down/restarting/swapping/busy:
                    // wait and try again until it answers or the user stops.
                    failures += 1
                    // (Not to settle things or for a picture: the run has its closing reply, and ends with that.)
                    if settling || showing { break modelCall }
                    if case .limited = RequestRetry.disposition(for: error) { limitedFailures += 1 }
                    // A subagent on a fleet gives up early so its task can move to another server.
                    if let cap = config.retry.maxFailures, failures > cap { throw error }
                    guard config.retry.shouldRetry(error, attempt: max(1, limitedFailures)) else { throw error }
                    // The backoff, or what the server (or another chat on the route) asked for if longer, spread so
                    // chats that failed together don't retry together.
                    let delay = RequestRetry.wait(backoff: config.retry.delay(failures), after: error)
                    // Longer than this run is to wait on one server: another one may take the task now.
                    if let longest = config.retry.longestWait, delay > longest { throw error }
                    sink(.retrying(attempt: failures, delay: delay, reason: RequestRetry.reason(for: error)))
                    if let override = RequestRetry.sleepOverride {
                        override(delay)
                    } else if delay > 0 {
                        // By the wall clock, a minute at a time: a usage window's wait runs for hours, and a Mac that
                        // slept through part of it should try again when the reset has passed, not hours late.
                        let deadline = Date().addingTimeInterval(delay)
                        var left = deadline.timeIntervalSinceNow
                        while left > 0 {
                            try await Task.sleep(nanoseconds: UInt64(min(left, 60) * 1_000_000_000))
                            left = deadline.timeIntervalSinceNow
                        }
                    }
                    if Task.isCancelled { return try stopped() }
                    if let reroute, let route = await reroute() {
                        client = route.client
                        if !route.model.isEmpty { model = route.model }
                    }
                }
            }

            usage = LLMUsage.sum(usage, turnUsage)
            if let u = turnUsage { lastPromptTokens = u.promptTokens }
            estimateScale = Self.estimateScale(estimated: estimatedAtCall, counted: turnUsage?.promptTokens, current: estimateScale)
            let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            // What the chat is shown of the reply.
            var words = text
            if settling || showing, let ask = closing {
                if failures > 0 { return settledResult(ask) }
                closing?.called(calls.map(\.name))
                closing?.replies += 1
                let repeats = closing?.worked == false && !ask.isNews(text)
                if calls.isEmpty {
                    if FollowThrough.gap(in: text, finishReason: finishReason, workedWithTools: true) == nil {
                        // It had nothing to settle, has shown its work, or says why it can't.
                        guard !repeats else { return settledResult(ask) }
                        var answer = LLMMessage.assistant(text)
                        answer.providerState = providerState
                        messages.append(answer)
                        progress?.update(messages)
                        sink(.textDelta(text))
                        sink(.assistantMessage(id: "m\(iteration)", text: text, calls: []))
                        sink(.finished(usage: usage))
                        let ending = ask.ending(finalText: text, lastReplyText: text, stepsOpen: keeper.hasOpenSteps)
                        return RunResult(messages: messages, usage: usage, deniedCount: denied,
                                         finalText: ending.finalText, lastPromptTokens: lastPromptTokens,
                                         lastReplyText: ending.lastReplyText, generation: meter.stats())
                    }
                    // It says it goes on with a step: that is followed through as ever.
                    closing?.goesOn = true
                }
                if closing?.goesOn == true {
                    settling = false
                    if repeats { words = "" }
                    if !words.isEmpty { sink(.textDelta(words)) }
                }
            }
            if !settling {
                finalText = text
                if !blank { lastReplyText = text }
            }
            // A goal's verdict is already in: the blank after it is the end. Asking about it would only put another
            // reply over the verdict and send the goal round again.
            let concluded = blank && calls.isEmpty && GoalProtocol.status(of: lastReplyText) != .working
            // Nothing came back in the middle of the work. (One that ran into the output limit before it wrote a word
            // is told that instead, below.)
            let wentSilent = calls.isEmpty && blank && ranTools && !concluded
                && !FollowThrough.hitOutputLimit(finishReason) && Self.wasMidWork(messages)

            // Ask again (the blank itself is left out of the transcript — some servers refuse an empty assistant turn).
            if wentSilent, emptyRepliesInARow < FollowThrough.maxInARow {
                emptyRepliesInARow += 1
                messages.append(LLMMessage(role: .user, content: FollowThrough.nudge(for: .silent),
                                           imageSource: "empty reply"))
                progress?.update(messages)
                continue
            }

            // Arguments that are nearly JSON (a fence, a trailing comma, a raw line break in a string…) are fixed
            // before anything reads them — and before they go into the transcript, which some servers' chat
            // templates parse again on the next request.
            calls = calls.map { call in
                guard let fixed = ToolArguments.repaired(call.arguments.raw) else { return call }
                return ToolCall(id: call.id, name: call.name, arguments: fixed)
            }

            let assistantID = "m\(iteration)"
            // The provider's opaque state (signed reasoning) rides on the
            // message so the next request can send it back.
            var assistant = LLMMessage.assistant(text, calls: calls)
            assistant.providerState = providerState
            messages.append(assistant)
            progress?.update(messages)
            tell(.assistantMessage(id: assistantID, text: words, calls: calls))

            if calls.isEmpty {
                // Stopped short of what it said it would do (or cut off, or a call that didn't parse): one more
                // turn, asking for the call — or, if the work really is done, the result. An answer that is only
                // longer than one reply may be is let through more often than one that gets nowhere.
                let gap: FollowThrough.Gap? = concluded
                    ? nil : FollowThrough.gap(in: text, finishReason: finishReason, workedWithTools: ranTools)
                let longAnswer = gap == .cutOff && !blank
                let asksLeft = longAnswer ? FollowThrough.maxCutOffInARow - cutOffsInARow
                                          : FollowThrough.maxInARow - followUpsInARow
                if let gap, asksLeft > 0 {
                    if longAnswer { cutOffsInARow += 1 } else { followUpsInARow += 1 }
                    // A blank turn (the limit hit while it was still thinking) is left out, as above; then the
                    // note joins a trailing user message rather than stacking a second one after it.
                    if blank, messages.last?.role == .assistant { messages.removeLast() }
                    let note = FollowThrough.nudge(for: gap)
                    if let last = messages.indices.last, messages[last].role == .user {
                        messages[last].content = (messages[last].content ?? "") + "\n\n" + note
                    } else {
                        messages.append(LLMMessage(role: .user, content: note, imageSource: FollowThrough.source))
                    }
                    progress?.update(messages)
                    continue
                }
                // The user wrote while this answer streamed: answer that too before the run ends. (Not on the last
                // step the budget allows: the message then waits for the caller, who sends it as the next turn.)
                if steering?.hasWaiting == true, iteration + 1 < stepLimit { continue }
                // A background agent finished while this reply was being written: its report goes to the model now,
                // or nothing would wake the chat again. (Not on the last step the budget allows either: taking a
                // report marks it as seen, and no reply would follow. Nor over a goal's verdict: the reply to the
                // report would take its place and send the goal round again. The report waits for what comes next.)
                if iteration + 1 < stepLimit, backgroundAgents?.hasUnreported == true,
                   GoalProtocol.status(of: lastReplyText) == .working {
                    if blank, messages.last?.role == .assistant { messages.removeLast() }
                    if !handOverReports().isEmpty { continue }
                }
                var unfinished: FollowThrough.Gap? = wentSilent ? .silent : gap
                // Something was left open beside a good reply: the run is asked about it once before it ends. (Not on
                // the last step the budget allows, which would have to answer.)
                if closing == nil, unfinished == nil, iteration + 1 < stepLimit,
                   let last = messages.indices.last, messages[last].role == .assistant {
                    let reasons = await closingReasons()
                    if !reasons.isEmpty {
                        if blank { messages[last].content = "(No reply.)" }
                        closing = ClosingAsk(reasons: reasons, reply: messages[last],
                                             finalText: finalText, lastReplyText: lastReplyText)
                        // (Not in `progress`: stopped now, the run ends with its reply and not with a question.)
                        messages.append(LLMMessage(role: .user, content: ClosingAsk.message(for: reasons),
                                                   imageSource: ClosingAsk.source))
                        continue
                    }
                }
                // The chat can go on from here: some servers refuse an empty assistant turn (see above), and some two
                // user messages in a row, so a turn that says as much stays.
                if blank, unfinished != nil, let last = messages.indices.last, messages[last].role == .assistant {
                    messages[last].content = "(No reply.)"
                }
                // (Asked at its end, it had its closing reply before that.)
                if closing?.worked == false { unfinished = nil }
                let ending = lastWords()
                sink(.finished(usage: usage))
                return RunResult(messages: messages, usage: usage, deniedCount: denied,
                                 finalText: ending.finalText, lastPromptTokens: lastPromptTokens,
                                 lastReplyText: ending.lastReplyText, generation: meter.stats(),
                                 unfinished: unfinished)
            }

            // -- Tool turns --
            ranTools = true
            followUpsInARow = 0
            cutOffsInARow = 0
            emptyRepliesInARow = 0
            // (On a small window, one result may take only its share, and a step's results share too.)
            let resultBudget = Self.toolResultBudget(contextWindow: config.contextWindow, calls: calls.count)
            var toolImages: [(tool: String, images: [MessageAttachment])] = []

            // Everything that happens once a call has a result: todos, redaction, images, file
            // changes, and the transcript entry.
            func record(_ call: ToolCall, _ result: ToolResult) {
                let files = AgentTool.changes(by: call.name, args: call.arguments, result: result, in: makeContext(for: call.name))
                keeper.note(call.name, todos: result.todos, changedFiles: !files.isEmpty)
                // No vault value ever reaches the model, the timeline or the logs.
                let secrets = vault?.valuesForRedaction() ?? []
                var resultOutput = secrets.isEmpty ? result.output : VaultPlaceholders.redact(result.output, values: secrets)
                if !result.clips.isEmpty { sink(.toolClips(id: call.id, clips: result.clips)) }
                if !result.images.isEmpty {
                    // The user sees what was captured even when the model can't.
                    // (Of a clip the user gets the clip, not the frames the model is given of it.)
                    if result.clips.isEmpty {
                        sink(.toolImages(id: call.id, images: result.originals.isEmpty ? result.images : result.originals))
                    }
                    if config.visionEnabled {
                        toolImages.append((call.name, result.images))
                    } else {
                        // (A subagent's captures reach nobody: only the chat's own are on its cards.)
                        let whose = config.depth == 0 && result.clips.isEmpty ? "shown to the user but not to you" : "captured but not shown to you"
                        resultOutput += "\n(\(result.images.count) image(s) \(whose): the selected model can't take images. Use text tools — ui_tree, process_read, logs — to check them yourself.)"
                    }
                }
                if !result.files.isEmpty {
                    sink(.filesChanged(result.files))
                }
                let failed = result.failed || resultOutput.hasPrefix("Error:")
                switch call.name {
                case AgentTool.name:
                    // (The same subagent started once more is nothing new, though it has another number…)
                    circles.note(call, output: resultOutput.filter { !$0.isNumber }, failed: failed)
                case AgentStatusTool.name:
                    // (…and neither is asking after it.)
                    circles.note(ToolCall(id: call.id, name: call.name, arguments: call.arguments.raw.filter { !$0.isNumber }),
                                 output: resultOutput.filter { !$0.isNumber }, failed: failed)
                default:
                    circles.note(call, output: resultOutput, failed: failed)
                }
                // (Not about agent_status: several agents that failed alike look the same without their numbers.)
                if circles.sameFailureInARow >= 3, call.name != AgentStatusTool.name {
                    // (A command run again until something is up fails the same way each time, too.)
                    let waiting = call.name == RunShellCommandTool.name
                        ? " If it is waiting for something, use one command that loops until it's ready, or process_start and process_read."
                        : ""
                    resultOutput += "\n\n[This exact call has now failed \(circles.sameFailureInARow) times in a row with the same error. Making it again will not help: change the approach (re-read the file, use different arguments or another tool), or tell the user what is in the way.\(waiting)]"
                } else if circles.sameResultTimes >= 3 {
                    resultOutput += "\n\n[This exact call has returned the same result \(circles.sameResultTimes) times with nothing changed in between. Use what you have, or do something else.]"
                }
                // The start and the end, with the gap marked — never the end alone, which dropped the top of a
                // file or the first search hits without saying so.
                let truncated = OutputBudget.middleOut(resultOutput, head: resultBudget.head, tail: resultBudget.tail)
                messages.append(.toolResult(id: call.id, name: call.name, output: truncated))
                progress?.update(messages)
                tell(.toolFinished(id: call.id, name: call.name,
                                   ok: !resultOutput.hasPrefix("Error:"),
                                   summary: Self.summary(of: resultOutput),
                                   output: truncated))
                if let todos = result.todos {
                    onTodos(todos)
                    // Also in the event stream, so a UI that buffers events sees the list in order with the rest:
                    // behind the call that changed it.
                    sink(.todos(todos))
                }
            }

            // Subagents asked for in one reply run at the same time — that is what lets a fan-out
            // spread over the fleet's servers instead of queueing on one. They are announced together
            // and recorded in call order, as if they had run one after another.
            let sideBySide = calls.count > 1 && calls.allSatisfy(Self.runsSideBySide)
            if sideBySide {
                for call in calls {
                    if Task.isCancelled { return try stopped() }
                    sink(.toolStarted(id: call.id, name: call.name, preview: Self.preview(of: call)))
                }
                let context = makeContext(for: AgentTool.name)
                let results = await withTaskGroup(of: (Int, ToolResult).self) { group -> [ToolResult] in
                    for (index, call) in calls.enumerated() {
                        group.addTask { (index, await self.runTool(call, arguments: call.arguments, context: context)) }
                    }
                    var ordered = [ToolResult?](repeating: nil, count: calls.count)
                    for await (index, result) in group { ordered[index] = result }
                    return ordered.map { $0 ?? ToolResult(output: "Error: tool produced no result.") }
                }
                // (Also when the user pressed Stop: what the subagents had changed by then stays changed.)
                for (call, result) in zip(calls, results) { record(call, result) }
                if Task.isCancelled { return try stopped() }
            }

            for call in calls where !sideBySide {
                if Task.isCancelled { return try stopped() }
                let preview = Self.preview(of: call)
                tell(.toolStarted(id: call.id, name: call.name, preview: preview))

                // The reply ran into the output-token limit in the middle of this call: its arguments are half
                // a JSON object. Running it would fail with "x is required" and the model would send the same
                // oversized call again; say what happened instead, and run nothing.
                if finishReason == "length", call.id == calls.last?.id, Self.argumentsWereCutOff(call.arguments.raw) {
                    let msg = "Error: this tool call was cut off by the output-token limit before its arguments were complete, so nothing ran. Send a smaller call: write a large file in several parts, or use edit to change a file instead of rewriting it."
                    circles.note(call, output: msg, failed: true)
                    messages.append(.toolResult(id: call.id, name: call.name, output: msg))
                    progress?.update(messages)
                    tell(.toolFinished(id: call.id, name: call.name, ok: false,
                                       summary: "Cut off by the output limit", output: msg))
                    continue
                }

                // Arguments that are not a JSON object even after repair: every tool would read them as none,
                // and asking permission for "Run command: " would be no better. Say so, and run nothing.
                if let problem = ToolArguments.problem(call.arguments.raw) {
                    let msg = ToolArguments.message(tool: call.name, problem: problem)
                    record(call, ToolResult(output: msg))
                    continue
                }

                let asksUser = mayAsk(for: call.name)
                let (ok, denyReason) = await checkPermission(call: call, gate: gate(for: call.name))
                // Stop resolves a pending question as "no": that is not the
                // user declining, so don't record it as a refusal.
                if Task.isCancelled { return try stopped() }
                if !ok {
                    // (What the user wasn't asked doesn't count as something they declined.)
                    if asksUser { denied += 1 }
                    let msg = asksUser
                        ? "Permission denied: \(denyReason). Do not retry the same action; tell the user what you wanted to do and why, and stop."
                        : closing?.notAsked(saidNo: refusals.any) ?? "Not done: this needs the user's permission."
                    circles.note(call, output: msg, failed: true)
                    messages.append(.toolResult(id: call.id, name: call.name, output: msg))
                    progress?.update(messages)
                    tell(.toolFinished(id: call.id, name: call.name, ok: false,
                                       summary: asksUser ? "Denied by user" : "Needs permission", output: msg))
                    continue
                }

                // Credentials: {{vault:NAME}} becomes the real value only now,
                // after the permission check saw the placeholder.
                var arguments = call.arguments
                switch await resolveVault(for: call, gate: gate(for: call.name)) {
                case .none:
                    break
                case .substituted(let raw):
                    arguments = JSONString(raw)
                case .refused(let msg):
                    if Task.isCancelled { return try stopped() }
                    circles.note(call, output: msg, failed: true)
                    messages.append(.toolResult(id: call.id, name: call.name, output: msg))
                    progress?.update(messages)
                    tell(.toolFinished(id: call.id, name: call.name, ok: false,
                                       summary: Self.summary(of: msg), output: msg))
                    continue
                }
                if Task.isCancelled { return try stopped() }

                record(call, await runTool(call, arguments: arguments, context: makeContext(for: call.name)))
            }

            // The work has got ahead of the plan: a line under the last result says so. (It is for the model; the tool's
            // card has the result as it was.)
            if let note = keeper.stepEnded(), keepsPlan, let last = messages.indices.last,
               messages[last].role == .tool {
                messages[last].content = (messages[last].content ?? "") + "\n\n" + note
                progress?.update(messages)
            }

            // Chat-completion tool messages are text-only, so what the tools
            // captured goes back on one attached user message, after every
            // tool result of this turn (tool answers must stay contiguous).
            if !toolImages.isEmpty {
                let all = toolImages.flatMap(\.images)
                let names = Array(Set(toolImages.map(\.tool))).sorted().joined(separator: ", ")
                messages.append(LLMMessage(
                    role: .user,
                    content: "[Automatic message: \(all.count) image(s) captured by \(names). Not from the user — this is what the tool saw.]",
                    attachments: all,
                    imageSource: names))
                progress?.update(messages)
            }
            let reports = handOverReports()
            // Everything it was asked about is seen to, or it won't be: the run ends with the reply it had. (What the
            // user wrote in the meantime is the caller's, who sends it as the next turn.)
            if settling, let ask = closing, !ask.goesOn {
                let done = ask.reasons.allSatisfy { isSettled($0) }
                if done || ask.replies >= ClosingAsk.maxReplies || iteration + 1 >= stepLimit { return settledResult(ask) }
            }
            // Its work won't come up, or only after more than a picture is worth.
            if let ask = closing, ask.showing, ask.takesTooLong() || iteration + 1 >= stepLimit || circles.isStuck {
                return settledResult(ask)
            }
            // The same results over and over with nothing new in between: with no step cap, this is what ends a run
            // that will never finish. (Not over something the user or a background agent has just said, unless that is
            // only that it failed.)
            if circles.isStuck, reports.allSatisfy({ $0.status == .failed }), steering?.hasWaiting != true {
                let ending = lastWords()
                sink(.finished(usage: usage))
                return RunResult(messages: messages, usage: usage, deniedCount: denied,
                                 finalText: ending.finalText, lastPromptTokens: lastPromptTokens,
                                 lastReplyText: ending.lastReplyText, stalled: true, generation: meter.stats())
            }
        }

        // Iteration budget exhausted: stop rather than loop forever — but a subagent still owes its
        // caller a report, so ask for one.
        if config.wrapUpAtLimit,
           let report = try await wrapUp(&messages, client: client, model: model, sink: sink, progress: progress) {
            finalText = report
            lastReplyText = report
        }
        let ending = lastWords()
        sink(.finished(usage: usage))
        return RunResult(messages: messages, usage: usage, deniedCount: denied,
                         finalText: ending.finalText, lastPromptTokens: lastPromptTokens,
                         hitIterationLimit: true, lastReplyText: ending.lastReplyText, generation: meter.stats(),
                         circles: circles)
    }

    /// One user message for the steering messages taken at a step: their words wrapped (see `SteeringInbox.wrap`),
    /// their attachments made ready the way the run's own prompt's are (files to text, pictures scaled).
    private func steeringMessage(for taken: [SteerMessage]) -> LLMMessage {
        let words = taken.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let attachments = taken.flatMap(\.attachments)
        guard !attachments.isEmpty else { return .user(SteeringInbox.wrap([words])) }
        let digest = config.nativeFileAttachments
            ? AttachmentDigest.Result(text: words, attachments: attachments.map {
                $0.kind == .image ? AttachmentDigest.downscaled($0, longEdge: 1_568) : $0 })
            : AttachmentDigest.prepare(text: words, attachments: attachments,
                                       options: .init(vision: config.visionEnabled))
        return .user(SteeringInbox.wrap([digest.text]),
                     attachments: digest.attachments.isEmpty ? nil : digest.attachments)
    }

    private static let wrapUpNotice =
        "[Automatic message: you have used your whole step budget. Reply now with your final report — what you did, what you found or changed, and what is still unfinished. Do not call any tools.]"

    /// One last model call with no more work asked of it: the report of a run that hit its step budget.
    /// Nil when the model has nothing to say or the call fails (the caller keeps what it has).
    private func wrapUp(_ messages: inout [LLMMessage], client: any LLMClient, model: String,
                        sink: @escaping @Sendable (EngineEvent) -> Void, progress: RunProgress?) async throws -> String? {
        // Close any call the budget cut off, then ask. The tools stay in the request so the transcript
        // (which contains tool calls) remains a valid one for servers that insist on it.
        messages = Self.closingDanglingToolCalls(messages)
        messages.append(LLMMessage(role: .user, content: Self.wrapUpNotice, imageSource: "step limit"))
        let request = LLMRequest(systemPrompt: systemPrompt, messages: messages, tools: registry.specs, model: model,
                                 temperature: config.temperature, maxTokens: config.maxOutputTokens,
                                 thinking: config.thinking)
        var text = ""
        do {
            for try await event in Self.stream(request, on: client, sink: sink) {
                if Task.isCancelled { throw CancellationError() }
                if case .text(let delta) = event {
                    text += delta
                    sink(.textDelta(delta))
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
        if Task.isCancelled { throw CancellationError() }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        messages.append(.assistant(text))
        progress?.update(messages)
        sink(.assistantMessage(id: "wrap-up", text: text, calls: []))
        return text
    }

    /// Close tool calls that never got a result (the run was interrupted
    /// between the model asking and the tool answering) with a stub, so the
    /// transcript is a valid request again — servers reject an assistant
    /// tool call with no matching tool message.
    public static func closingDanglingToolCalls(_ messages: [LLMMessage]) -> [LLMMessage] {
        guard let last = messages.lastIndex(where: { $0.role == .assistant }),
              let calls = messages[last].toolCalls, !calls.isEmpty else { return messages }
        let after = messages[(last + 1)...]
        // Anything but tool results after it means the block was closed already.
        guard after.allSatisfy({ $0.role == .tool }) else { return messages }
        let answered = Set(after.compactMap(\.toolCallID))
        var out = messages
        for call in calls where !answered.contains(call.id) {
            out.append(.toolResult(id: call.id, name: call.name,
                                   output: "Not run — the turn was interrupted before this call executed."))
        }
        return out
    }

    // MARK: - Vault

    enum VaultResolution { case none, substituted(String), refused(String) }

    /// Resolve the `{{vault:NAME}}` placeholders in a call: unknown names and
    /// credentials the user withheld refuse the call; "ask first" asks once
    /// per chat; the rest are substituted into the arguments.
    func resolveVault(for call: ToolCall, gate: PermissionGate) async -> VaultResolution {
        guard let vault else { return .none }
        // Only tools that *execute* their arguments get real values. A
        // subagent prompt, a queued task, a skill draft or a todo would carry
        // the secret to a model or to disk, so those keep the placeholder.
        let nonExecuting: Set<String> = ["agent", "delegate", "queue_task", "propose_skill", "todo_write", "use_skill",
                                         "vault_search", "agent_status", "agent_stop", "exit_plan_mode"]
        // The browser tools never get one either: a vault value is never typed into a web page (BrowserTool refuses
        // the placeholder instead).
        guard !nonExecuting.contains(call.name), !BrowserCatalog.isBrowserTool(call.name) else { return .none }
        let names = VaultPlaceholders.names(in: call.arguments.raw)
        guard !names.isEmpty else { return .none }
        var values: [String: String] = [:]
        for name in names {
            switch vault.lookup(name) {
            case .missing:
                return .refused("Error: there is no credential named \(name) in the vault. Use vault_search to see what's there; if it's missing, ask the user to add it to the Credentials Vault (⌘⇧K) — never to paste it into chat.")
            case .value(let value, let access):
                switch access {
                case .never:
                    return .refused("Error: the user has made the credential \(name) unavailable to the agent. Tell them what you needed it for.")
                case .ask where !vaultGrants.has(name):
                    let approved = await gate(call.id, call.name, "Use the credential \(name) from the vault in \(call.name)")
                    guard approved else {
                        return .refused("Permission denied: the user did not allow \(name) to be used. Don't retry with it; say what you needed it for.")
                    }
                    vaultGrants.grant(name)
                case .ask, .allowed:
                    break
                }
                values[name] = value
            }
        }
        names.forEach { vault.noteUse($0) }
        return .substituted(VaultPlaceholders.substitute(in: call.arguments.raw, values: values))
    }

    // MARK: - Permission

    /// `gate` puts the question to the user when there is one (`mayAsk` in `run`).
    private func checkPermission(call: ToolCall, gate: PermissionGate) async -> (ok: Bool, reason: String) {
        switch call.name {
        case "write_file", "edit":
            let raw = JSONArgs.string(call.arguments, "file_path") ?? ""
            if case .proceed = policy.checkWrite(path: raw) { return (true, "") }
            if case .deny(let r) = policy.checkWrite(path: raw) { return (false, r) }
            let detail = "Write outside the project: \(policy.expand(raw))"
            let approved = await gate(call.id, call.name, detail)
            return (approved, approved ? "" : "user declined")
        case "run_shell_command":
            let cmd = JSONArgs.string(call.arguments, "command") ?? ""
            if case .proceed = policy.checkShell(command: cmd) { return (true, "") }
            if case .deny(let r) = policy.checkShell(command: cmd) { return (false, r) }
            let detail = "Run command: \(cmd)"
            let approved = await gate(call.id, call.name, detail)
            return (approved, approved ? "" : "user declined")
        case "process_start":
            // Starting a background process is running a shell command.
            let cmd = JSONArgs.string(call.arguments, "command") ?? ""
            return await shellGate(call: call, command: cmd, detailPrefix: "Start background process", gate: gate)
        case "process_write":
            // Input to a running process can be a command to its shell.
            let input = JSONArgs.string(call.arguments, "input") ?? ""
            return await shellGate(call: call, command: input, detailPrefix: "Send to background process", gate: gate)
        default:
            if let access = ComputerAccess.forCall(call, policy: policy) {
                return await computerGate(access, call: call, gate: gate)
            }
            return (true, "")
        }
    }

    private func shellGate(call: ToolCall, command: String, detailPrefix: String,
                           gate: PermissionGate) async -> (ok: Bool, reason: String) {
        if case .proceed = policy.checkShell(command: command) { return (true, "") }
        if case .deny(let r) = policy.checkShell(command: command) { return (false, r) }
        let approved = await gate(call.id, call.name, "\(detailPrefix): \(command)")
        return (approved, approved ? "" : "user declined")
    }

    private func computerGate(_ access: ComputerAccess, call: ToolCall,
                              gate: PermissionGate) async -> (ok: Bool, reason: String) {
        switch policy.checkComputer(access) {
        case .proceed: return (true, "")
        case .deny(let r): return (false, r)
        case .ask:
            if computerGrants.has(access) { return (true, "") }
            let approved = await gate(call.id, call.name, access.prompt)
            if approved { computerGrants.grant(access) }
            return (approved, approved ? "" : "user declined")
        }
    }

    // MARK: - Helpers

    /// Whether the model was still working when it last wrote something: its last message said nothing beside its
    /// calls, or said what it would do next. Only that message counts. What it said earlier in the run is no answer
    /// ("Found it, fixing that now" and then ten silent steps), and a conclusion written beside the last call is one.
    static func wasMidWork(_ messages: [LLMMessage]) -> Bool {
        let last = messages.last(where: { $0.role == .assistant })?.content ?? ""
        return last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || FollowThrough.announcement(in: last) != nil
    }

    /// Replace all but the newest `keep` tool-image messages with a short
    /// note. Images the user attached themselves are never touched.
    public static func pruneToolImages(_ messages: inout [LLMMessage], keep: Int) {
        var seen = 0
        for index in messages.indices.reversed() {
            guard messages[index].imageSource != nil, let atts = messages[index].attachments, !atts.isEmpty else { continue }
            seen += 1
            if seen > max(0, keep) {
                messages[index].attachments = nil
                messages[index].content = "[\(atts.count) earlier image(s) from \(messages[index].imageSource ?? "a tool") removed to save context — capture again if you need to see it.]"
            }
        }
    }

    /// Hand the model the reports of background agents that finished, as an
    /// automatic message (folded into a trailing user message so user turns
    /// never stack). Returns true when something was added.
    @discardableResult
    static func appendBackgroundResults(_ messages: inout [LLMMessage], from pool: BackgroundAgents?) -> Bool {
        !takeBackgroundResults(&messages, from: pool).isEmpty
    }

    /// Like `appendBackgroundResults`, returning the jobs whose reports were taken. The files they changed are named
    /// relative to `workspace`.
    @discardableResult
    static func takeBackgroundResults(_ messages: inout [LLMMessage], from pool: BackgroundAgents?,
                                      workspace: URL? = nil) -> [BackgroundAgents.Job] {
        guard let pool else { return [] }
        let finished = pool.takeUnreported()
        guard !finished.isEmpty else { return [] }
        let notice = BackgroundAgents.notice(for: finished, workspace: workspace)
        if let last = messages.indices.last, messages[last].role == .user {
            messages[last].content = (messages[last].content ?? "") + "\n\n" + notice
        } else {
            // Tagged like the tool-image message: an automatic user message
            // with no display entry (compaction's user-count mapping skips it).
            messages.append(LLMMessage(role: .user, content: notice, imageSource: "background agents"))
        }
        return finished
    }

    /// Tools with no permission prompt and no vault substitution that may run side by side when the
    /// model asks for several in one reply: subagents (each is its own model conversation, and on a fleet
    /// its own server).
    private static let sideBySideTools: Set<String> = [AgentTool.name]

    private static func runsSideBySide(_ call: ToolCall) -> Bool {
        // (Calls with a vault placeholder go one at a time: the side-by-side path does no substitution.)
        sideBySideTools.contains(call.name) && VaultPlaceholders.names(in: call.arguments.raw).isEmpty
    }

    /// Run one call's executor (after the permission and vault checks) with the timeout that fits it.
    private func runTool(_ call: ToolCall, arguments: JSONString, context: ToolContext) async -> ToolResult {
        guard let executor = registry.tool(named: call.name) else {
            return ToolResult(output: "Error: unknown tool '\(call.name)'. The tools are: \(registry.names.sorted().joined(separator: ", ")).")
        }
        if let problem = ToolArguments.problem(arguments.raw) {
            return ToolResult(output: ToolArguments.message(tool: call.name, problem: problem))
        }
        // A (foreground) subagent — or a batch of them — is a whole task, not a quick tool call.
        var timeout = call.name == AgentTool.name || call.name == DelegateTool.name
            ? max(config.toolTimeout, 3_600) : config.toolTimeout
        // A shell command has a timeout of its own, which the model may set as high as 600s: the watchdog waits
        // a little longer than that, so the command's real output comes back instead of a bare "timed out". And it may
        // wait first for a file another agent is changing.
        if call.name == RunShellCommandTool.name {
            let asked = min(600, max(5, JSONArgs.int(arguments, "timeout", default: 120)))
            timeout = max(timeout, TimeInterval(asked + 15) + (claims == nil ? 0 : WorkspaceClaims.longestWait))
        }
        // A Meshy model waits for Meshy as long as the call asked (up to 25 minutes), then downloads it: the watchdog
        // gives it that and room to save the file, so the model the user paid for isn't dropped at the default limit.
        if call.name == MeshyGenerate3DTool.name {
            timeout = max(timeout, TimeInterval(MeshyGenerate3DTool.timeout(arguments) + 120))
        }
        return await executeWithTimeout(executor, args: arguments, context: context, timeout: timeout)
    }

    /// The factor to multiply the rough estimate by, after a reply whose real prompt size the server reported.
    /// Only ever scales up (an estimate that is too high just compacts a little early), never past 1.6 (a short
    /// chat's ratio is dominated by the tool list, which doesn't grow with the conversation), and keeps the
    /// current factor when the server reported nothing.
    static func estimateScale(estimated: Int, counted: Int?, current: Double) -> Double {
        guard let counted, counted > 0, estimated > 0 else { return current }
        return min(1.6, max(1.0, Double(counted) / Double(estimated)))
    }

    /// `client.stream(request)`, with the chat told when the call waits for a model slot (see `ModelRequestGate`).
    /// The observer is a task-local, so it reaches the client's own request task (and any backup's) when that task
    /// is created, inside `stream`. Deliberately not async: only the synchronous `withValue` applies, whatever the
    /// compiler's overload ranking in an async context.
    static func stream(_ request: LLMRequest, on client: any LLMClient,
                       sink: @escaping @Sendable (EngineEvent) -> Void) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        ModelRequestGate.$waitObserver.withValue({ ahead in sink(.waitingForModelSlot(ahead: ahead)) }) {
            client.stream(request)
        }
    }

    /// The characters one tool result may keep (the start and the end, the middle cut): 40K, or about 12% of a
    /// small window (at roughly four characters a token), so on a 32K route a single big result can't take a third
    /// of the window and force a compaction every couple of steps. Never under 6K, which a useful result needs.
    ///
    /// The results of one step (`calls` of them) stay together through a compaction, so together they must fit too:
    /// they share 40% of the window, never under 2K each.
    static func toolResultBudget(contextWindow: Int?, calls: Int = 1) -> (head: Int, tail: Int) {
        var total = 40_000
        if let window = contextWindow, window > 0 {
            total = min(total, max(6_000, Int(Double(window) * 4 * 0.12)))
            if calls > 1 {
                total = min(total, max(2_000, Int(Double(window) * 4 * 0.4) / calls))
            }
        }
        let head = total * 13 / 20
        return (head, total - head)
    }

    /// Whether a tool call's arguments stop mid-way: not empty, and not JSON.
    static func argumentsWereCutOff(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) == nil
    }

    /// Runs the executor against the watchdog. Returns at the deadline or on Stop even when the tool ignores
    /// cancellation (see ToolWatchdog): one stuck tool must not wedge the chat.
    private func executeWithTimeout(_ executor: any ToolExecutor,
                                    args: JSONString,
                                    context: ToolContext,
                                    timeout: TimeInterval) async -> ToolResult {
        // A call that is given up on doesn't return its files any more, but it has left them here.
        let changed = FilesSoFar()
        var context = context
        context.filesSoFar = changed
        let watched = context
        var result = await ToolWatchdog.run(timeout: timeout) {
            await executor.execute(args: args, in: watched)
        }
        if result.files.isEmpty { result.files = changed.all }
        return result
    }

    public static func preview(of call: ToolCall) -> String {
        switch call.name {
        case "read_file": return JSONArgs.string(call.arguments, "file_path") ?? call.name
        case "write_file", "edit":
            return JSONArgs.string(call.arguments, "file_path") ?? call.name
        case "run_shell_command": return JSONArgs.string(call.arguments, "command") ?? call.name
        // In full: what is told apart by its preview (the pictures a run opened, the pages it went to) would run
        // together when only the first characters of a long path are kept.
        case "view_image": return JSONArgs.string(call.arguments, "file_path") ?? call.name
        case "web_fetch", BrowserCatalog.navigate: return JSONArgs.string(call.arguments, "url") ?? call.name
        // Where it leads, when it does: what a later picture is of depends on it.
        case BrowserCatalog.batch: return BrowserCatalog.opens(call.name, call.arguments) ?? call.name
        case BrowserCatalog.tabs:
            return BrowserCatalog.opens(call.name, call.arguments) ?? JSONArgs.string(call.arguments, "action") ?? "list"
        case "list_directory": return JSONArgs.string(call.arguments, "path") ?? call.name
        case "todo_write": return "update task list"
        // What it is a picture of, not what the agent wants to know about it.
        case "screenshot", "screen_watch":
            return ["window", "area"].compactMap { JSONArgs.string(call.arguments, $0) }
                .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? call.name
        case RecordVideoTool.name: return RecordVideoTool.target(call.arguments) ?? call.name
        case "use_skill": return JSONArgs.string(call.arguments, "name") ?? call.name
        case "delegate":
            guard let tasks = JSONArgs.dictionary(call.arguments)["tasks"] as? [Any] else { return "parallel tasks" }
            return "\(tasks.count) parallel task\(tasks.count == 1 ? "" : "s")"
        case "agent":
            return JSONArgs.string(call.arguments, "description")
                ?? JSONArgs.string(call.arguments, "prompt").map { String($0.prefix(80)) }
                ?? "subagent"
        case "glob": return JSONArgs.string(call.arguments, "pattern") ?? call.name
        case "grep": return JSONArgs.string(call.arguments, "pattern") ?? call.name
        case "read_many_files": return JSONArgs.string(call.arguments, "paths") ?? call.name
        default:
            // Plugin tools: show the first string argument, which is nearly
            // always the interesting one.
            let args = JSONArgs.dictionary(call.arguments)
            if let first = args.sorted(by: { $0.key < $1.key }).compactMap({ $0.value as? String }).first,
               !first.isEmpty {
                return String(first.prefix(80))
            }
            return call.name
        }
    }

    public static func summary(of output: String) -> String {
        let first = output.split(separator: "\n").first.map(String.init) ?? output
        return String(first.prefix(120))
    }
}

/// How many more times a run may compact. Not a fixed count: a long run on a small window needs many compactions,
/// and each one that makes room (back under the trigger, or a tenth of the window freed) is doing its job. What
/// stops compaction is two in a row that didn't (the summary is as big as what it replaced, or the server still
/// overflows), or a ceiling far above what a working run needs.
struct CompactionBudget: Sendable {
    let ceiling: Int
    private(set) var done = 0
    private(set) var fruitlessInARow = 0
    /// A compaction happened and no model call has answered since.
    private(set) var unanswered = false

    /// Two compactions in a row that didn't make room end it.
    static let fruitlessLimit = 2

    init(ceiling: Int) { self.ceiling = max(0, ceiling) }

    /// The automatic ceiling for a run of `steps` steps: a fifth of them, and never fewer than the four a run
    /// always had. A run with no step cap has no ceiling either: only compactions that stop helping end it.
    static func ceiling(steps: Int?) -> Int {
        guard let steps else { return .max }
        return max(4, steps / 5)
    }

    var allowed: Bool { done < ceiling && fruitlessInARow < Self.fruitlessLimit }

    /// A compaction happened; `fits` says whether it made room.
    mutating func record(fits: Bool) {
        done += 1
        fruitlessInARow = fits ? 0 : fruitlessInARow + 1
        unanswered = true
    }

    /// A model call answered: whatever the last compaction left fit.
    mutating func answered() { unanswered = false }
}
