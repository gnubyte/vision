import Foundation
import Observation
import VisionHarnessCore

/// One row in Wanda's compact conversation. Unlike ordinary chat rows these are intentionally small: pictures are
/// live-only, and the durable store keeps the model transcript rather than a second copy of every tool result.
struct WandaEntry: Identifiable, Sendable {
    enum Role: String, Sendable { case user, assistant, tool, notice, error, compaction }

    let id: String
    var role: Role
    var text: String
    var detail: String?
    var name: String?
    var running = false
    var ok: Bool?
    var images: [Data] = []

    init(id: String = UUID().uuidString, role: Role, text: String, detail: String? = nil, name: String? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.detail = detail
        self.name = name
    }
}

/// A direct question from Wanda's safety guard. It never passes through PermissionPolicy.fullAccess.
struct WandaGate: Identifiable {
    let id: String
    let name: String
    let detail: String
    let continuation: CheckedContinuation<Bool, Never>
}

private struct WandaStoredConversation: Codable {
    var messages: [LLMMessage]
}

/// Wanda's hands-free conversation and computer-use runtime.
///
/// The ordinary chat transport supplies live route discovery, context limits and learned image limits, but Wanda owns
/// its engine and transcript. This separation matters: a chat's full-access preset auto-approves its permission gate,
/// while Wanda's guard must still be able to confirm a payment, deletion, terminal command or sensitive input.
@MainActor
@Observable
final class WandaController {
    private let config: AppConfig
    private let transport: AppTransport
    private let rootURL: URL
    private let storeURL: URL
    private let persistenceQueue = DispatchQueue(label: "vision.wanda.store", qos: .utility)

    private(set) var entries: [WandaEntry] = []
    private(set) var running = false
    private(set) var handsFree = false
    private(set) var visible = false
    private(set) var activity: String?
    private(set) var heard = ""
    private(set) var contextUsed = 0
    private(set) var lastCompaction: String?
    var pendingGate: WandaGate?

    @ObservationIgnored private var messages: [LLMMessage] = []
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var streamingID: String?
    @ObservationIgnored private var queuedPrompt: String?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var waitingForSpeech = false
    @ObservationIgnored private var currentPrompt = ""
    @ObservationIgnored private var currentRoute: ProviderProfile?
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private let grants = WandaGrants()
    /// The current run's thread-safe transcript snapshot, also readable by stopAll before it invalidates the run.
    @ObservationIgnored private var liveProgress: RunProgress?

    init(config: AppConfig, transport: AppTransport, rootURL: URL? = nil, storeURL: URL? = nil) {
        self.config = config
        self.transport = transport
        let root = rootURL ?? AppPaths.support.appendingPathComponent("wanda", isDirectory: true)
        self.rootURL = root
        self.storeURL = storeURL ?? root.appendingPathComponent("conversation.json")
        load()
    }

    private var storedRoute: ProviderProfile? {
        config.providers.first { $0.routeID == config.activeRoute }
    }
    var controlMode: WandaControlMode { config.wandaControlMode }
    var contextLimit: Int { transport.contextLimit(for: Optional<String>.none) }
    var contextSource: String { transport.contextSource() }
    var modelName: String { storedRoute.map { _ in transport.routeLabel(for: Optional<String>.none) } ?? "No model configured" }
    var routeName: String { storedRoute?.name ?? "No model" }
    var routeIsPrivate: Bool { storedRoute?.isPrivateRoute ?? true }
    var modelSupportsImages: Bool { transport.visionOn(for: storedRoute) }
    var imageLimit: Int { transport.imageLimit(for: storedRoute) }
    var isDictating: Bool { DictationController.shared.isActive }
    var canClear: Bool { !running && (!messages.isEmpty || !entries.isEmpty) }

    private func stopOwnedDictation() {
        if DictationController.shared.isConversationActive { DictationController.shared.stop() }
    }

    var statusLine: String {
        if let pendingGate { return "Waiting for approval · \(Theme.toolLabel(pendingGate.name))" }
        if running { return activity ?? "Working…" }
        if SpeechReader.shared.isSpeaking { return "Speaking · tap the microphone to interrupt" }
        switch DictationController.shared.phase {
        case .starting: return "Starting the microphone…"
        case .listening: return DictationController.shared.onDevice ? "Listening on this Mac · pause to send" : "Listening with Apple's speech service · pause to send"
        case .finishing: return "Finishing what you said…"
        case .idle:
            if let activity { return activity }
            return handsFree ? "Ready to listen" : "Talk, or type a request below"
        }
    }

    // MARK: - Visibility and the hands-free loop

    func setVisible(_ now: Bool) {
        guard visible != now else { return }
        visible = now
        if now {
            transport.ensureContextProbe()
            if handsFree { scheduleListen() }
        } else {
            // Open Skydive's zero-background-capture rule: a hidden Wanda owns neither microphone nor playback, and
            // its agent is cancelled too so a queued screenshot or click cannot run after the mode disappears.
            listenTask?.cancel()
            waitingForSpeech = false
            queuedPrompt = nil
            stopRequested = true
            runTask?.cancel()
            denyPendingGate()
            stopOwnedDictation()
            SpeechReader.shared.stop()
            heard = ""
        }
    }

    func toggleHandsFree() {
        if handsFree || DictationController.shared.isActive {
            handsFree = false
            listenTask?.cancel()
            waitingForSpeech = false
            DictationController.shared.stop()
            SpeechReader.shared.stop()
            heard = ""
            activity = "Voice is off"
            return
        }
        handsFree = true
        activity = nil
        if running {
            interrupt()
        } else {
            listen()
        }
    }

    /// Start listening now, interrupting a spoken reply. DictationController itself stops SpeechReader before opening
    /// the microphone, which prevents Wanda from recognizing its own voice.
    func listen() {
        listenTask?.cancel()
        guard visible, handsFree, !running, pendingGate == nil, !DictationController.shared.isActive else { return }
        waitingForSpeech = false
        activity = nil
        heard = ""
        DictationController.shared.start(target: .conversation(
            { [weak self] text, final in
                guard let self else { return }
                // A Stop/Hide finishes recognition asynchronously; its late final words must not resurrect the
                // transcript or leak into the next hands-free session.
                self.heard = self.handsFree && self.visible ? text : ""
                if final, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.heard = "" }
            },
            submit: { [weak self] in
                guard let self else { return }
                let text = self.heard.trimmingCharacters(in: .whitespacesAndNewlines)
                self.heard = ""
                if !text.isEmpty { self.submit(text) }
            }
        ))
    }

    func scheduleListen(after seconds: TimeInterval = 0.2) {
        listenTask?.cancel()
        guard visible, handsFree, !running, pendingGate == nil, !SpeechReader.shared.isSpeaking else { return }
        listenTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.listen()
        }
    }

    func speechDidStop() {
        guard waitingForSpeech || handsFree else { return }
        waitingForSpeech = false
        scheduleListen()
    }

    // MARK: - Sending and interruption

    func submit(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        SpeechReader.shared.stop()
        waitingForSpeech = false
        stopOwnedDictation()
        if running {
            // Barge-in: stop at the next cancellation point, then run only the newest spoken request.
            queuedPrompt = text
            interrupt()
            return
        }
        guard pendingGate == nil else { return }
        guard config.activeProvider != nil else {
            entries.append(.init(role: .error, text: "Choose a model in Settings ▸ AI Models before talking to Wanda."))
            return
        }

        generation &+= 1
        let generation = generation
        stopRequested = false
        running = true
        activity = "Connecting to \(modelName)…"
        entries.append(.init(role: .user, text: text))
        streamingID = nil
        runTask = Task { @MainActor [weak self] in
            await self?.run(text, generation: generation)
        }
    }

    /// Stop the current action or spoken reply but leave hands-free mode on. The run's defer resumes listening, or
    /// picks up the utterance that barged in. This is Wanda's single-Esc behavior.
    func interrupt() {
        queuedPrompt = queuedPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : queuedPrompt
        stopRequested = true
        waitingForSpeech = false
        SpeechReader.shared.stop()
        denyPendingGate()
        if running {
            activity = "Stopping…"
            runTask?.cancel()
        } else {
            activity = "Stopped"
            scheduleListen()
        }
    }

    /// Take back control completely: no microphone, no speech, no later queued prompt, no automatic restart.
    func stopAll() {
        handsFree = false
        queuedPrompt = nil
        stopRequested = true
        waitingForSpeech = false
        // Invalidate the run only after taking its last complete snapshot. Otherwise a later request could repeat
        // computer changes that Stop deliberately prevented the model from reporting.
        salvageLiveProgress()
        generation &+= 1
        listenTask?.cancel()
        runTask?.cancel()
        runTask = nil
        running = false
        streamingID = nil
        heard = ""
        activity = "Stopped · microphone off"
        stopOwnedDictation()
        SpeechReader.shared.stop()
        denyPendingGate()
        for index in entries.indices where entries[index].running { entries[index].running = false }
    }

    func setControlMode(_ mode: WandaControlMode) {
        guard mode != config.wandaControlMode else { return }
        config.wandaControlMode = mode
        // Guards already given to the running Engine retain the old mode. Stop that run now: switching to Guide Only
        // (or per-step confirmation) must affect the very next action, not only the next utterance.
        grants.revokeAll()
        queuedPrompt = nil
        stopRequested = true
        runTask?.cancel()
        denyPendingGate()
        activity = mode.detail + (running ? " · current action stopped" : "")
    }

    func clearConversation() {
        guard canClear else { return }
        messages = []
        entries = []
        contextUsed = 0
        lastCompaction = nil
        grants.revokeAll()
        persist()
        activity = "New conversation"
    }

    func answerGate(allow: Bool) {
        guard let gate = pendingGate else { return }
        pendingGate = nil
        gate.continuation.resume(returning: allow)
        if !allow { activity = "Action declined" }
    }

    private func denyPendingGate() {
        guard let gate = pendingGate else { return }
        pendingGate = nil
        gate.continuation.resume(returning: false)
    }

    private func cancelGate(id: String) {
        guard pendingGate?.id == id else { return }
        denyPendingGate()
    }

    // MARK: - Engine

    private func run(_ text: String, generation: Int) async {
        var reply = ""
        let progress = RunProgress()
        if generation == self.generation { liveProgress = progress }
        do {
            guard let profile = await transport.resolveRoute() else { throw LLMError.noModel }
            guard generation == self.generation else { return }
            guard !profile.isGuardianChatOnly else {
                entries.append(.init(role: .error,
                                     text: "\(profile.name) talks through Guardian but cannot use this Mac's tools. Choose an OpenAI-compatible, local, or Bedrock model for Wanda."))
                activity = "This route cannot control the computer"
                finish(generation: generation, reply: "")
                return
            }
            currentRoute = profile
            let window = transport.contextLimit()
            let sees = transport.visionOn(for: profile)
            let mode = controlMode
            currentPrompt = WandaPrompt.system(mode: mode, modelSupportsImages: sees)
            currentPrompt += "\n\nWanda's scratch folder is \(workspace.path). The user is speaking from their Mac; use concise spoken answers, not reports."
            contextUsed = TokenEstimate.request(systemPrompt: currentPrompt, messages: messages)

            let client = makeClient(profile)
            let engine = makeEngine(profile: profile, client: client, window: window, sees: sees, mode: mode,
                                    task: safetyTask(for: text))
            let events = EventCoalescer<EngineEvent>()
            let result = try await engine.run(messages: messages, userText: text, progress: progress) { [weak self] event in
                guard let delay = events.push(event) else { return }
                Task { @MainActor [weak self] in
                    if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                    self?.drain(events, generation: generation)
                }
            }
            drain(events, generation: generation)
            guard generation == self.generation else { return }
            messages = result.messages
            contextUsed = result.lastPromptTokens ?? TokenEstimate.request(systemPrompt: currentPrompt, messages: messages)
            reply = result.lastReplyText
            if result.hitIterationLimit {
                entries.append(.init(role: .notice, text: "Paused after \(engine.config.maxIterations ?? 0) steps. Say “continue” to keep going."))
            } else if result.stalled {
                entries.append(.init(role: .notice, text: "Stopped because the same action kept repeating without a new result."))
            }
            activity = result.deniedCount > 0 ? "\(result.deniedCount) action\(result.deniedCount == 1 ? " was" : "s were") declined" : nil
            persist()
        } catch is CancellationError {
            drainCancelledRun()
            salvage(progress, generation: generation)
            if generation == self.generation {
                entries.append(.init(role: .notice, text: queuedPrompt == nil ? "Stopped." : "Interrupted for your next request."))
            }
        } catch {
            drainCancelledRun()
            salvage(progress, generation: generation)
            guard generation == self.generation else { return }
            let message = PlanCatalog.explainChatError(error, route: currentRoute) ?? error.localizedDescription
            entries.append(.init(role: .error, text: message))
            activity = "The model couldn't answer"
            persist()
        }
        finish(generation: generation, reply: reply)
    }

    /// Close any live rows after cancellation. Completed tool results are salvaged separately below, so a new request
    /// knows what already changed on the computer; a tool call still in flight is closed with the Engine's stub.
    private func drainCancelledRun() {
        streamingID = nil
        for index in entries.indices where entries[index].running { entries[index].running = false }
    }

    private func salvage(_ progress: RunProgress, generation: Int) {
        guard generation == self.generation, let salvaged = progress.salvaged else { return }
        messages = salvaged
        contextUsed = TokenEstimate.request(systemPrompt: currentPrompt, messages: salvaged)
        persist()
    }

    private func salvageLiveProgress() {
        guard let progress = liveProgress else { return }
        liveProgress = nil
        guard let salvaged = progress.salvaged else { return }
        messages = salvaged
        contextUsed = TokenEstimate.request(systemPrompt: currentPrompt, messages: salvaged)
        persist()
    }

    private func finish(generation: Int, reply: String) {
        guard generation == self.generation else { return }
        running = false
        runTask = nil
        liveProgress = nil
        streamingID = nil
        for index in entries.indices where entries[index].running { entries[index].running = false }

        if let next = queuedPrompt {
            queuedPrompt = nil
            stopRequested = false
            submit(next)
            return
        }
        let interrupted = stopRequested
        stopRequested = false
        if handsFree, config.wandaReadReplies, !interrupted,
           !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            waitingForSpeech = true
            SpeechReader.shared.speak(reply)
            if SpeechReader.shared.isSpeaking { return }
            waitingForSpeech = false
        }
        if handsFree { scheduleListen(after: interrupted ? 0.1 : 0.35) }
    }

    /// A bare "continue" belongs to the request before it. Keep that request in the guard's risk context so a paused
    /// purchase/deletion/publish task cannot come back as routine Auto-run work after the turn boundary.
    private func safetyTask(for current: String) -> String {
        guard Compaction.isGoAhead(current) else { return current }
        for message in messages.reversed() where message.role == .user && message.imageSource == nil {
            let earlier = (message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !earlier.isEmpty { return earlier + "\n[The user then said: \(current)]" }
        }
        return current
    }

    private func makeClient(_ profile: ProviderProfile) -> any ProviderClient {
        ProviderClients.make(profile, backups: transport.backupProfiles(), events: ClientEvents(
            failover: { [weak self] notice in
                Task { @MainActor [weak self] in
                    self?.activity = notice.text
                }
            },
            shield: { [weak self] report in
                Task { @MainActor [weak self] in
                    guard !report.isEmpty else { return }
                    self?.activity = report.unchecked
                        ? "Pictures go to this route as captured · sensitive text is masked"
                        : "Sensitive text masked before sending"
                }
            }
        ))
    }

    private var workspace: URL {
        let url = rootURL.appendingPathComponent("workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeEngine(profile: ProviderProfile, client: any ProviderClient, window: Int, sees: Bool,
                            mode: WandaControlMode, task: String) -> Engine {
        let fileTools = ToolRegistry.wandaFileTools()
        let machine = ToolRegistry.machineTools()
        let actions: [any ToolExecutor] = [OpenApplicationTool(), OpenURLTool()]
        let processes = ToolRegistry.processes()
        let base: [any ToolExecutor]
        if mode == .guideOnly {
            let allowed = WandaPolicy.readOnlyTools.union(WandaPolicy.observationTools)
            base = (fileTools + machine).filter { allowed.contains($0.name) }
        } else {
            base = fileTools + machine + actions + processes
        }

        let ask: Engine.PermissionGate = { [weak self] id, name, detail in
            guard let self else { return false }
            return await self.ask(id: id, name: name, detail: detail)
        }
        let guarded = base.map { inner in
            WandaToolGuard(inner: inner, mode: mode, task: task, grants: grants, ask: ask)
        }
        let registry = ToolRegistry(tools: guarded)
        let policy = PermissionPolicy(preset: .fullAccess, workspaceRoot: workspace)
        // The guard above is Wanda's sole authority. Pre-granting the Engine's generic computer gate avoids a second,
        // duplicate question before the guarded tool executes; fullAccess never auto-approves the guard's own `ask`.
        let computerGrants = ComputerGrants()
        computerGrants.grant(.observe)
        computerGrants.grant(.control)

        var engineConfig = EngineConfig(maxIterations: 40, toolTimeout: 120, model: profile.model,
                                        temperature: profile.temperature,
                                        maxOutputTokens: max(16, min(profile.maxOutputTokens ?? 1_024, 2_048)),
                                        contextWindow: window, thinking: profile.thinking,
                                        maxToolImageMessages: sees ? 2 : 0, visionEnabled: sees,
                                        retry: .standard)
        engineConfig.processOwner = "wanda"
        engineConfig.imageBudget = ImageBudget.forRoute(maxImages: transport.imageLimit(for: profile), contextWindow: window)
        engineConfig.attachmentStore = AttachmentStore(root: rootURL.appendingPathComponent("attachments", isDirectory: true))
        engineConfig.nativeFileAttachments = profile.kind == .openAI || profile.kind == .bedrock
        engineConfig.onImageLimit = { [weak self] limit in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.transport.learnImageLimit(limit, routeID: profile.routeID)
                self.entries.append(.init(role: .notice, text: ImageLimit.notice(limit: limit, model: profile.model)))
            }
        }
        return Engine(client: client, registry: registry, systemPrompt: currentPrompt, config: engineConfig,
                      workspace: workspace, policy: policy,
                      permissionGate: { _, _, _ in true },
                      compaction: { [weak self] used, transcript in
                          guard let self else { return transcript }
                          return await self.compact(used: used, messages: transcript, profile: profile, window: window)
                      },
                      computerGrants: computerGrants,
                      reroute: { [weak self] in
                          guard let self, let fresh = await self.transport.resolveRoute(force: true) else { return nil }
                          let client = await self.makeClient(fresh)
                          return (client, fresh.model)
                      })
    }

    private func ask(id: String, name: String, detail: String) async -> Bool {
        guard running, !stopRequested else { return false }
        if pendingGate != nil { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pendingGate = WandaGate(id: id, name: name, detail: detail, continuation: continuation)
                activity = "Approval needed"
            }
        } onCancel: {
            // Resume only the gate this invocation created. A late timeout must not deny a newer action's card, and
            // answering a card removes it first, so every continuation is resumed exactly once.
            Task { @MainActor [weak self] in self?.cancelGate(id: id) }
        }
    }

    // MARK: - Context compaction

    private func compact(used: Int, messages: [LLMMessage], profile: ProviderProfile, window: Int) async -> [LLMMessage] {
        guard let plan = Compaction.plan(usedTokens: used, limit: window, transcript: messages) else { return messages }
        activity = "Compacting conversation to fit \(window.formatted()) tokens…"
        defer { if running { activity = nil } }
        guard let summary = await Compaction.summarize(client: ProviderClients.make(profile), plan: plan, model: profile.model),
              !Task.isCancelled else { return messages }
        let compacted = [LLMMessage.system(Compaction.summaryHeader + summary)] + plan.toKeep
        self.messages = compacted
        contextUsed = TokenEstimate.request(systemPrompt: currentPrompt, messages: compacted)
        lastCompaction = summary
        entries.append(.init(role: .compaction,
                             text: "Compacted \(plan.toSummarize.count) earlier messages",
                             detail: summary))
        persist()
        return compacted
    }

    // MARK: - Engine events

    private func drain(_ events: EventCoalescer<EngineEvent>, generation: Int) {
        guard generation == self.generation else {
            _ = events.drain()
            return
        }
        for event in events.drain() { apply(event) }
    }

    private func apply(_ event: EngineEvent) {
        switch event {
        case .textDelta(let chunk):
            activity = nil
            if let streamingID, let index = entries.lastIndex(where: { $0.id == streamingID }) {
                entries[index].text += chunk
            } else {
                let entry = WandaEntry(role: .assistant, text: chunk)
                streamingID = entry.id
                entries.append(entry)
            }
        case .reasoningDelta:
            activity = "Thinking…"
        case .assistantMessage(_, let text, _):
            if streamingID == nil, !text.isEmpty { entries.append(.init(role: .assistant, text: text)) }
            streamingID = nil
        case .toolStarted(let id, let name, let preview):
            activity = "\(Theme.toolLabel(name))…"
            var entry = WandaEntry(id: id, role: .tool, text: preview.isEmpty ? Theme.toolLabel(name) : preview, name: name)
            entry.running = true
            entries.append(entry)
        case .toolFinished(let id, _, let ok, let summary, let output):
            guard let index = entries.lastIndex(where: { $0.id == id }) else { return }
            entries[index].running = false
            entries[index].ok = ok
            entries[index].detail = output
            if !summary.isEmpty { entries[index].text = summary }
            activity = nil
        case .toolImages(let id, let images):
            guard let index = entries.lastIndex(where: { $0.id == id }) else { return }
            entries[index].images = images.map(\.data)
        case .toolClips:
            break
        case .filesChanged:
            break
        case .finished:
            streamingID = nil
        case .permissionQuestion:
            break // Wanda's direct guard owns questions; the Engine's generic gate is intentionally bypassed.
        case .todos:
            break
        case .failed(let message):
            entries.append(.init(role: .error, text: message))
        case .retrying(let attempt, _, let reason):
            if let streamingID { entries.removeAll { $0.id == streamingID } }
            streamingID = nil
            activity = "Model unavailable · retry \(attempt): \(reason)"
        case .recovered:
            activity = "Model reconnected"
        case .steered:
            break
        case .waitingForModelSlot(let ahead):
            if let ahead { activity = ahead == 0 ? "Next in line on the model server…" : "Waiting for the model server · \(ahead) ahead" }
        }
    }

    // MARK: - Durable, image-free transcript

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let stored = try? JSONDecoder().decode(WandaStoredConversation.self, from: data) else { return }
        messages = stored.messages
        for message in messages {
            switch message.role {
            case .user where message.imageSource == nil:
                if let text = message.content, !text.isEmpty { entries.append(.init(role: .user, text: text)) }
            case .assistant:
                if let text = message.content, !text.isEmpty { entries.append(.init(role: .assistant, text: text)) }
            case .system where Compaction.isSummary(message):
                entries.append(.init(role: .compaction, text: "Earlier conversation compacted",
                                     detail: String((message.content ?? "").dropFirst(Compaction.summaryHeader.count))))
            default:
                break
            }
        }
        contextUsed = TokenEstimate.request(systemPrompt: WandaPrompt.system(mode: controlMode, modelSupportsImages: modelSupportsImages),
                                            messages: messages)
    }

    private func persist() {
        // Screenshots age quickly and are large. Their textual tool results stay; the next request captures fresh pixels.
        let durable = messages.map { message -> LLMMessage in
            var copy = message
            if copy.imageSource != nil {
                copy.attachments = nil
                copy.content = "[Earlier screen image omitted from durable storage. Capture again if needed.]"
            } else {
                copy.attachments = nil
            }
            return copy
        }
        let data = try? JSONEncoder().encode(WandaStoredConversation(messages: durable))
        let url = storeURL
        persistenceQueue.async {
            guard let data else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                // A voice turn should never fail because its optional local checkpoint couldn't be written.
                Log.session.error("Wanda transcript couldn't be saved: \(error.localizedDescription, privacy: .private)")
            }
        }
    }
}
