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

/// A direct question from Wanda's restricted-mode guard. Auto-run is full access and never shows this card.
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
/// its engine and transcript. Auto-run is full access. Confirm Each Step and Guide Only retain their own approval and
/// restriction rules independently of ordinary chats.
@MainActor
@Observable
final class WandaController {
    private let config: AppConfig
    private let transport: AppTransport
    private let rootURL: URL
    private let storeURL: URL
    private let persistenceQueue = DispatchQueue(label: "vision.wanda.store", qos: .utility)
    let localSetup: WandaLocalSetup

    private(set) var entries: [WandaEntry] = []
    private(set) var running = false
    private(set) var handsFree = false
    private(set) var visible = false
    private(set) var activity: String?
    private(set) var heard = ""
    private(set) var holdingToTalk = false
    private(set) var isMuted = false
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
    @ObservationIgnored private var recentSpoken: (text: String, endedAt: Date)?
    @ObservationIgnored private var currentRoute: ProviderProfile?
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private let grants = WandaGrants()
    /// The current run's thread-safe transcript snapshot, also readable by stopAll before it invalidates the run.
    @ObservationIgnored private var liveProgress: RunProgress?
    @ObservationIgnored private var localPreparation: Task<Void, Never>?
    @ObservationIgnored private var overlayMonitor: Task<Void, Never>?
    @ObservationIgnored private var currentToolName: String?
    @ObservationIgnored private var progressBudget = WandaSpeech.ProgressBudget()
    @ObservationIgnored private var openAction: (() -> Void)?

    init(config: AppConfig, transport: AppTransport, spark: SparkController? = nil,
         rootURL: URL? = nil, storeURL: URL? = nil) {
        self.config = config
        self.transport = transport
        self.localSetup = WandaLocalSetup(config: config, spark: spark)
        let root = rootURL ?? AppPaths.support.appendingPathComponent("wanda", isDirectory: true)
        self.rootURL = root
        self.storeURL = storeURL ?? root.appendingPathComponent("conversation.json")
        load()
        DictationController.shared.onContinuousEscape = { [weak self] in self?.interrupt() }
    }

    private var storedRoute: ProviderProfile? {
        if let id = config.wandaRoute, let route = config.providers.first(where: { $0.routeID == id }) { return route }
        if let route = localSetup.appliedRecommendation?.route ?? localSetup.currentRecommendation?.route { return route }
        return config.providers.first { $0.routeID == config.activeRoute }
    }
    var controlMode: WandaControlMode { config.wandaControlMode }
    var contextLimit: Int { transport.contextLimit(forRouteID: storedRoute?.routeID) }
    var contextSource: String { transport.contextSource(forRouteID: storedRoute?.routeID) }
    var modelName: String {
        guard let route = storedRoute else { return "No model configured" }
        return route.displayLabel(resolvedModel: currentRoute?.model ?? route.model).title
    }
    var routeName: String { storedRoute?.name ?? "No model" }
    var routeIsPrivate: Bool { storedRoute?.isPrivateRoute ?? true }
    var modelSupportsImages: Bool { transport.visionOn(for: storedRoute) }
    var imageLimit: Int { transport.imageLimit(for: storedRoute) }
    var isDictating: Bool { DictationController.shared.isActive }
    /// Full duplex needs a persistent local recognizer and independent neural playback while raw ASR stays open.
    /// Apple/System voices retain the safe half-duplex fallback; local full duplex rejects current/recent speech echo in text.
    var fullDuplex: Bool {
        DictationSettings.engine == .tinyASR && ReadAloudSettings.engine.isLocalNeural
    }
    var wakePhraseSummary: String {
        let phrases = WandaInput.parseWakePhrases(config.wandaWakePhrases)
        return phrases.isEmpty ? "No wake phrases configured" : phrases.map { "“\($0)”" }.joined(separator: ", ")
    }
    var canClear: Bool { !running && (!messages.isEmpty || !entries.isEmpty) }

    private func stopOwnedDictation() {
        if DictationController.shared.isConversationActive { DictationController.shared.stop() }
    }

    private var echoReference: String? {
        var recent = recentSpoken
        if let playback = SpeechReader.shared.recentSpeechForEchoTail,
           recent == nil || playback.endedAt > recent!.endedAt {
            recent = playback
        }
        return WandaConversation.echoReference(
            current: SpeechReader.shared.isPlaybackAudible ? SpeechReader.shared.spokenText : nil,
            recent: recent?.text, endedAt: recent?.endedAt)
    }

    var statusLine: String {
        if let pendingGate { return "Waiting for approval · \(Theme.toolLabel(pendingGate.name))" }
        if running {
            let work = activity ?? "Working…"
            return fullDuplex && DictationController.shared.isContinuousConversationActive ? work + " · listening" : work
        }
        if SpeechReader.shared.isSpeaking {
            return fullDuplex ? "Speaking · just start talking to interrupt" : "Speaking · tap the microphone to interrupt"
        }
        switch DictationController.shared.phase {
        case .starting: return "Starting the microphone…"
        case .listening: return DictationController.shared.onDevice ? "Listening on this Mac · pause to send" : "Listening with Apple's speech service · pause to send"
        case .finishing: return "Finishing what you said…"
        case .idle:
            if let activity { return activity }
            return handsFree ? "Ready to listen" : "Talk, or type a request below"
        }
    }

    // MARK: - Local setup and the persistent control indicator

    func setOpenAction(_ action: @escaping () -> Void) {
        openAction = action
        installOverlayActions()
    }

    private func installOverlayActions() {
        WandaOverlayController.shared.setActions(
            stop: { [weak self] in self?.stopAll() },
            interrupt: { [weak self] in self?.interrupt() },
            open: openAction)
    }

    private func ensureOverlayMonitor() {
        installOverlayActions()
        guard overlayMonitor == nil, visible, handsFree || running || SpeechReader.shared.isSpeaking else {
            updateOverlay()
            return
        }
        overlayMonitor = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.visible,
                    self.handsFree || self.running || SpeechReader.shared.isSpeaking {
                self.updateOverlay()
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard let self else { return }
            self.overlayMonitor = nil
            self.updateOverlay()
        }
    }

    private func updateOverlay() {
        if running {
            WandaOverlayController.shared.update(.working(toolName: currentToolName, action: activity))
        } else if SpeechReader.shared.isSpeaking {
            WandaOverlayController.shared.update(.speaking(fullDuplex ? "Start talking to interrupt" : "Tap Interrupt to take back control"))
        } else if visible, handsFree, DictationController.shared.isConversationActive {
            WandaOverlayController.shared.update(.listening(fullDuplex ? "Listening continuously · just talk" : "Listening · pause to send"))
        } else {
            WandaOverlayController.shared.hide()
        }
    }

    /// Probe only existing private routes. The recommendation is applied to Wanda, never to the ordinary chat fleet.
    func prepareLocalAI() {
        guard localPreparation == nil else { return }
        localPreparation = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.localSetup.refresh()
            if self.config.wandaRoute == nil, let choice = await self.localSetup.applyRecommendedModel() {
                self.config.wandaRoute = choice.routeID
                self.currentRoute = choice.resolvedRoute
                self.activity = "Using \(choice.nickname) locally"
            }
            self.localPreparation = nil
        }
    }

    func useRecommendedLocalModel() async {
        await localSetup.refresh()
        guard let choice = await localSetup.applyRecommendedModel() else { return }
        config.wandaRoute = choice.routeID
        currentRoute = choice.resolvedRoute
        activity = "Wanda will use \(choice.nickname)"
    }

    func prepareLocalVoices() async {
        let wasListening = DictationController.shared.isConversationActive
        if wasListening { stopOwnedDictation() }
        _ = await localSetup.prepareRecommendedVoices()
        if wasListening, handsFree, visible { scheduleListen(after: 0.1) }
    }

    // MARK: - Visibility and the hands-free loop

    func setVisible(_ now: Bool) {
        guard visible != now else { return }
        visible = now
        if now {
            transport.ensureContextProbe()
            configureShortcuts()
            prepareLocalAI()
            ensureOverlayMonitor()
            if handsFree { scheduleListen() }
        } else {
            // Open Skydive's zero-background-capture rule: a hidden Wanda owns neither microphone nor playback, and
            // its agent is cancelled too so a queued screenshot or click cannot run after the mode disappears.
            listenTask?.cancel()
            overlayMonitor?.cancel()
            overlayMonitor = nil
            WandaOverlayController.shared.hide()
            WandaShortcutController.shared.endHold()
            holdingToTalk = false
            isMuted = false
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

    // MARK: - Wake phrases, mute, and hold-to-talk

    func setWakePhrases(_ raw: String) {
        // Keep separators and spaces while the user edits; matching normalizes a snapshot, never the field mid-keystroke.
        config.wandaWakePhrases = raw
    }

    func setHoldToTalk(_ pressed: Bool) {
        if pressed, !visible {
            guard let openAction else { return }
            openAction()
            // The mode's onAppear owns visibility; retry once after it opens, not recursively if activation fails.
            DispatchQueue.main.async { [weak self] in
                guard self?.visible == true else { return }
                self?.setHoldToTalk(true)
            }
            return
        }
        guard pressed != holdingToTalk else { return }
        holdingToTalk = pressed
        if pressed {
            if isMuted { setMuted(false) }
            if !handsFree { handsFree = true }
            activity = "Hold to talk · release to send"
            listen()
        } else {
            // Releasing is a deliberate checkpoint, even if the ambient-noise gate is still open. A real utterance
            // goes through the continuous recognizer; half duplex finishes and sends through its existing sink.
            if DictationController.shared.isContinuousConversationActive {
                DictationController.shared.checkpointNow()
            } else if DictationController.shared.isActive {
                DictationController.shared.stop(send: true)
            }
            if !DictationController.shared.isActive { scheduleListen(after: 0.1) }
        }
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        guard isMuted != muted else { return }
        isMuted = muted
        if muted {
            // Explicit mute must not also submit a pending prompt or stop Wanda's model work. Playback is unaffected.
            heard = ""
            holdingToTalk = false
            activity = "Microphone muted · work continues"
        } else {
            activity = "Microphone unmuted"
        }
        DictationController.shared.setMuted(muted)
        updateOverlay()
    }

    func configureShortcuts() {
        WandaShortcutController.shared.configure(hold: config.wandaHoldToTalk, mute: config.wandaMuteShortcut,
            onHoldChanged: { [weak self] pressed in
                guard let self, self.visible else { return }
                self.setHoldToTalk(pressed)
            },
            onMute: { [weak self] in self?.toggleMute() })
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
            ensureOverlayMonitor()
            return
        }
        handsFree = true
        activity = nil
        if running {
            interrupt()
            if fullDuplex { listen() }
        } else {
            listen()
        }
        ensureOverlayMonitor()
    }

    /// Start listening now, interrupting a spoken reply. DictationController itself stops SpeechReader before opening
    /// the microphone, which prevents Wanda from recognizing its own voice.
    func listen() {
        listenTask?.cancel()
        guard visible, handsFree, !DictationController.shared.isActive else { return }
        if !fullDuplex {
            guard !running, pendingGate == nil, !SpeechReader.shared.isSpeaking else { return }
        }
        waitingForSpeech = false
        if !running { activity = nil }
        heard = ""
        let update: @MainActor (String, Bool) -> Void = { [weak self] text, final in
            self?.heardSpeech(text, final: final)
        }
        if fullDuplex {
            DictationController.shared.start(target: .continuousConversation(update, submit: { [weak self] text in
                self?.receiveUtterance(text)
            }))
        } else {
            DictationController.shared.start(target: .conversation(update, submit: { [weak self] in
                guard let self else { return }
                let text = self.heard
                self.receiveUtterance(text)
            }))
        }
    }

    private func heardSpeech(_ text: String, final: Bool) {
        guard handsFree, visible else { return }
        // PCM evidence is latched per utterance, so it remains valid even if this ASR callback arrives after playback
        // ended or a new chunk began. Text remains a fallback for uncertain/attenuated acoustic matches.
        if DictationController.shared.audioSpeechDecision == .echo {
            if final { heard = "" }
            return
        }
        let spoken = echoReference
        if SpeechReader.shared.isPlaybackAudible, WandaConversation.isEcho(text, spoken: spoken) {
            if final { heard = "" }
            return
        }
        heard = text
        if config.wandaWakeRequired {
            let phrases = WandaInput.parseWakePhrases(config.wandaWakePhrases)
            let wake = WandaInput.hasWakePhrase(text, phrases: phrases) != nil
            let isStop: Bool
            if case .stop = WandaConversation.utterance(text, spoken: spoken) { isStop = true } else { isStop = false }
            guard wake || isStop else { return }
        }
        // Open Skydive freezes dispatch on speech onset, not only after the final transcript. Do the same here: a new
        // two-word partial stops further clicks/model work, then the checkpoint supplies the replacement instruction.
        if !final, WandaConversation.shouldInterrupt(partial: text, spoken: spoken,
                                                      busy: running || SpeechReader.shared.isPlaybackAudible) {
            // The newest speech supersedes both the active run and any older queued replacement. An explicit stop
            // must never allow that older request to start again during cancellation.
            queuedPrompt = nil
            if running {
                interrupt()
            } else {
                SpeechReader.shared.stop()
                waitingForSpeech = false
                activity = "Interrupted · listening"
            }
        }
    }

    private func receiveUtterance(_ raw: String) {
        // A checkpoint callback may already have been queued when Stop/Hide removed ownership of the microphone.
        // It is not permission to start a fresh model run afterward.
        guard handsFree, visible, !isMuted else { return }
        guard DictationController.shared.audioSpeechDecision != .echo else {
            heard = ""
            return
        }
        heard = ""
        let phrases = WandaInput.parseWakePhrases(config.wandaWakePhrases)
        let match = WandaInput.hasWakePhrase(raw, phrases: phrases)
        if config.wandaWakeRequired, match == nil {
            heard = ""
            // Stop remains a safety command even when a phrase is required for normal requests.
            if case .stop = WandaConversation.utterance(raw, spoken: echoReference) { interrupt() }
            return
        }
        let request = match.map { WandaInput.removeWakePhrase(raw, phrase: $0) } ?? raw
        switch WandaConversation.utterance(request, spoken: echoReference) {
        case .ignore: return
        case .stop:
            recentSpoken = nil
            interrupt()
        case .submit(let text):
            recentSpoken = nil
            submit(text)
        }
    }

    func scheduleListen(after seconds: TimeInterval = 0.2) {
        listenTask?.cancel()
        guard visible, handsFree, !DictationController.shared.isActive else { return }
        if !fullDuplex {
            guard !running, pendingGate == nil, !SpeechReader.shared.isSpeaking else { return }
        }
        listenTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.listen()
        }
    }

    func speechDidStop() {
        if let recent = recentSpoken { recentSpoken = (recent.text, .now) }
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
        if !DictationController.shared.isContinuousConversationActive { stopOwnedDictation() }
        if running {
            // Barge-in: stop at the next cancellation point, then run only the newest spoken request.
            queuedPrompt = text
            interrupt(preservingQueuedPrompt: true)
            return
        }
        guard pendingGate == nil else { return }
        guard config.activeProvider != nil || !config.providers.isEmpty else {
            entries.append(.init(role: .error, text: "Choose a model in Settings ▸ AI Models before talking to Wanda."))
            return
        }

        generation &+= 1
        let generation = generation
        stopRequested = false
        running = true
        activity = "Connecting to \(modelName)…"
        ensureOverlayMonitor()
        entries.append(.init(role: .user, text: text))
        streamingID = nil
        runTask = Task { @MainActor [weak self] in
            await self?.run(text, generation: generation)
        }
    }

    /// Stop the current action or spoken reply but leave hands-free mode on. The run's defer resumes listening, or
    /// picks up the utterance that barged in. This is Wanda's single-Esc behavior.
    func interrupt(preservingQueuedPrompt: Bool = false) {
        if preservingQueuedPrompt {
            queuedPrompt = queuedPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : queuedPrompt
        } else {
            queuedPrompt = nil
        }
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
        holdingToTalk = false
        WandaShortcutController.shared.endHold()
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
        isMuted = false
        activity = "Stopped · microphone off"
        currentToolName = nil
        recentSpoken = nil
        WandaOverlayController.shared.hide()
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
            if config.wandaRoute == nil {
                if localSetup.lastRefresh == nil { await localSetup.refresh() }
                if let choice = await localSetup.applyRecommendedModel() {
                    config.wandaRoute = choice.routeID
                    currentRoute = choice.resolvedRoute
                }
            }
            guard let profile = await transport.resolveRoute(sessionID: Optional<String>.none,
                                                             pinnedRouteID: config.wandaRoute) else { throw LLMError.noModel }
            guard generation == self.generation else { return }
            guard !profile.isGuardianChatOnly else {
                entries.append(.init(role: .error,
                                     text: "\(profile.name) talks through Guardian but cannot use this Mac's tools. Choose an OpenAI-compatible, local, or Bedrock model for Wanda."))
                activity = "This route cannot control the computer"
                finish(generation: generation, reply: "")
                return
            }
            currentRoute = profile
            let window = transport.contextLimit(forRouteID: profile.routeID)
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
        currentToolName = nil
        ensureOverlayMonitor()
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
            let summary = WandaSpeech.spokenSummary(reply)
            guard !summary.isEmpty else {
                if handsFree { scheduleListen(after: 0.35) }
                return
            }
            waitingForSpeech = true
            recentSpoken = (summary, .now)
            SpeechReader.shared.speak(summary)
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
        ProviderClients.make(profile, backups: transport.backupProfiles(excluding: profile.routeID).filter { $0.isPrivateRoute }, events: ClientEvents(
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
        // The guard above is Wanda's sole authority. Auto-run allows every tool; restricted modes use their own `ask`.
        // Pre-granting the Engine's generic computer gate avoids a second, duplicate question in restricted modes.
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
                          guard let self, let fresh = await self.transport.resolveRoute(force: true, sessionID: Optional<String>.none,
                                                                               pinnedRouteID: self.config.wandaRoute) else { return nil }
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

    private func speakProgress(toolName: String, preview: String = "", success: Bool? = nil, outcome: String? = nil) {
        guard handsFree, visible, config.wandaSpeakProgress, fullDuplex,
              let update = WandaSpeech.progressSummary(toolName: toolName, toolPreview: preview,
                                                       success: success, outcomeSummary: outcome) else { return }
        let now = Date()
        guard progressBudget.shouldSpeak(milestone: update, at: now, significantChange: success == false) else { return }
        progressBudget = progressBudget.recording(milestone: update, at: now)
        // Keep every spoken update in the echo reference even after playback ends; its late ASR checkpoint is not a user.
        recentSpoken = (update, now)
        // Never enqueue a backlog: a new meaningful update replaces the previous progress sentence.
        SpeechReader.shared.speak(update)
    }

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
            currentToolName = name
            activity = preview.isEmpty ? "\(Theme.toolLabel(name))…" : preview
            updateOverlay()
            var entry = WandaEntry(id: id, role: .tool, text: preview.isEmpty ? Theme.toolLabel(name) : preview, name: name)
            entry.running = true
            entries.append(entry)
            speakProgress(toolName: name, preview: preview)
        case .toolFinished(let id, _, let ok, let summary, let output):
            guard let index = entries.lastIndex(where: { $0.id == id }) else { return }
            entries[index].running = false
            entries[index].ok = ok
            entries[index].detail = output
            if !summary.isEmpty { entries[index].text = summary }
            let finishedTool = entries[index].name ?? ""
            speakProgress(toolName: finishedTool, preview: entries[index].text, success: ok, outcome: summary)
            currentToolName = nil
            activity = nil
            updateOverlay()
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
