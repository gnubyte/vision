import Foundation
import Observation
import VisionHarnessCore

/// The small part of DictationController a project-chat voice call needs. Production uses the shared controller;
/// tests can supply an in-memory sink without opening a microphone.
@MainActor
protocol ChatVoiceDictating: AnyObject {
    var isActive: Bool { get }
    var isConversationActive: Bool { get }
    var isContinuousConversationActive: Bool { get }
    var isMuted: Bool { get }
    var audioSpeechDecision: WandaAudioSpeechDecision { get }
    var onContinuousEscape: (@MainActor () -> Void)? { get set }

    func start(target: DictationTarget)
    func stop(send: Bool)
    func setMuted(_ muted: Bool)
}

extension DictationController: ChatVoiceDictating {}

/// SpeechReader is global to the app, just like the composer and Wanda. This seam keeps tests from starting TTS.
@MainActor
protocol ChatVoiceSpeechReading: AnyObject {
    var isSpeaking: Bool { get }
    var isPlaybackAudible: Bool { get }
    var spokenText: String? { get }
    var recentSpeechForEchoTail: (text: String, endedAt: Date)? { get }

    func speak(_ markdown: String)
    func stop()
    func stop(hushing sessionID: String?)
}

extension SpeechReader: ChatVoiceSpeechReading {}

/// A hands-free voice call attached to one existing project chat. Unlike Wanda, this controller owns no engine or
/// transcript: user utterances go through the same AppTransport send/steer calls as the chat composer.
@MainActor
@Observable
final class ChatVoiceController {
    static let shared = ChatVoiceController()

    @ObservationIgnored private let dictation: any ChatVoiceDictating
    @ObservationIgnored private let speech: any ChatVoiceSpeechReading
    @ObservationIgnored private let fullDuplexOverride: Bool?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var transport: AppTransport?
    @ObservationIgnored private weak var activeSession: SessionVM?

    /// Every microphone callback captures this generation and the chat id. Stop or a chat switch invalidates both
    /// before dictation's asynchronous final checkpoint has a chance to submit into a dead/old conversation.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var ownsDictation = false
    @ObservationIgnored private var escapeInstalled = false
    @ObservationIgnored private var previousEscape: (@MainActor () -> Void)?
    @ObservationIgnored private var recentSpoken: (text: String, endedAt: Date)?
    @ObservationIgnored private var progressBudget = WandaSpeech.ProgressBudget()
    @ObservationIgnored private var toolStates: [String: Bool] = [:]
    @ObservationIgnored private var halfDuplexHold = false
    @ObservationIgnored private var observedRunning = false
    @ObservationIgnored private var lastSubmittedAt: Date?
    @ObservationIgnored private var pendingListen = false
    @ObservationIgnored private var pendingListenNotBefore = Date.distantPast

    private(set) var activeSessionID: String?
    private(set) var heard = ""
    private(set) var isMuted = false
    private(set) var activity: String?

    /// Production construction stays explicit: older Swift compilers can crash lowering a MainActor singleton whose
    /// default arguments include protocol existentials and an actor-isolated closure. Tests retain injection below.
    init() {
        dictation = DictationController.shared
        speech = SpeechReader.shared
        fullDuplexOverride = nil
        now = Date.init
    }

    init(dictation: any ChatVoiceDictating,
         speech: any ChatVoiceSpeechReading,
         fullDuplexOverride: Bool? = nil,
         now: @escaping @MainActor () -> Date = Date.init) {
        self.dictation = dictation
        self.speech = speech
        self.fullDuplexOverride = fullDuplexOverride
        self.now = now
    }

    /// Full duplex requires the local recognizer and independently routed local neural playback. Other voice engines
    /// retain the safe half-duplex path rather than letting the app recognize its own speaker output.
    var fullDuplex: Bool {
        fullDuplexOverride ?? (DictationSettings.engine == .tinyASR && ReadAloudSettings.engine.isLocalNeural)
    }

    var statusLine: String {
        guard activeSessionID != nil else { return "Voice call off" }
        if isMuted { return "Microphone muted · chat and playback continue" }
        if let session = currentSession(), session.running {
            if session.stopping { return "Stopping the chat…" }
            let work = session.activity ?? session.runningToolName.map { "\(Theme.toolLabel($0))…" } ?? "Working…"
            return fullDuplex && ownsDictation && dictation.isContinuousConversationActive ? work + " · listening" : work
        }
        if speech.isSpeaking { return fullDuplex ? "Speaking · just start talking to interrupt" : "Speaking…" }
        if !heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Listening" }
        if let activity { return activity }
        if ownsDictation, dictation.isActive {
            return fullDuplex ? "Listening continuously" : "Listening · pause to send"
        }
        if !fullDuplex, halfDuplexHold { return "Waiting for the chat…" }
        return fullDuplex ? "Ready to listen continuously" : "Ready to listen"
    }

    func configure(transport: AppTransport) {
        if let old = self.transport, old !== transport, activeSessionID != nil { stop() }
        self.transport = transport
    }

    func isActive(for sessionID: String) -> Bool { activeSessionID == sessionID }

    /// Visual snapshot only: show the real call strip without installing a microphone, escape monitor or model work.
    func stageForSnapshot(in session: SessionVM, heard: String) {
        guard Snapshot.isActive else { return }
        activeSessionID = session.id
        activeSession = session
        self.heard = heard
        activity = nil
        isMuted = false
    }

    /// Start a call, or move it to another existing chat. The first chat's model work is left alone; only this call's
    /// microphone, playback and queued utterances are owned and stopped.
    func start(in session: SessionVM) {
        if activeSessionID == session.id {
            activeSession = currentSession() ?? session
            return
        }
        if activeSessionID != nil { stop() }

        generation &+= 1
        let generation = generation
        let sessionID = session.id
        activeSessionID = sessionID
        activeSession = session
        heard = ""
        isMuted = false
        activity = nil
        recentSpoken = nil
        progressBudget = WandaSpeech.ProgressBudget()
        toolStates = [:]
        for entry in session.entries {
            if let tool = entry.tool { toolStates[entry.id] = tool.isFinished }
        }
        halfDuplexHold = false
        observedRunning = session.running
        lastSubmittedAt = nil

        previousEscape = dictation.onContinuousEscape
        dictation.onContinuousEscape = { [weak self] in
            guard let self, self.generation == generation, self.activeSessionID == sessionID else { return }
            self.interrupt()
        }
        escapeInstalled = true

        monitorTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled,
                    self.generation == generation, self.activeSessionID == sessionID {
                self.monitor(generation: generation, sessionID: sessionID)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        beginListening(generation: generation, sessionID: sessionID)
    }

    /// End only the voice call. Chat/model work deliberately continues, just as it does when a composer is hidden.
    func stop() {
        guard activeSessionID != nil || ownsDictation || escapeInstalled else { return }
        generation &+= 1
        monitorTask?.cancel()
        monitorTask = nil
        activeSessionID = nil
        activeSession = nil
        heard = ""
        isMuted = false
        activity = nil
        recentSpoken = nil
        halfDuplexHold = false
        observedRunning = false
        lastSubmittedAt = nil
        pendingListen = false
        pendingListenNotBefore = .distantPast
        toolStates = [:]
        progressBudget = WandaSpeech.ProgressBudget()

        if escapeInstalled {
            dictation.onContinuousEscape = previousEscape
            escapeInstalled = false
            previousEscape = nil
        }
        speech.stop()
        if ownsDictation, dictation.isConversationActive { dictation.stop(send: false) }
        ownsDictation = false
    }

    /// Mute only microphone capture. It must not interrupt model work, tools, or a reply currently being played.
    func toggleMute() {
        guard activeSessionID != nil else { return }
        isMuted.toggle()
        heard = ""
        activity = isMuted ? "Microphone muted · work continues" : "Microphone unmuted"
        if ownsDictation, dictation.isConversationActive { dictation.setMuted(isMuted) }
        if !isMuted, !fullDuplex {
            beginListening(generation: generation, sessionID: activeSessionID)
        }
    }

    /// Local Stop/Esc: quiet playback and cancel this chat's running work, but keep the voice call alive.
    func interrupt() {
        interrupt(generation: generation, sessionID: activeSessionID)
    }

    private func interrupt(generation: Int, sessionID: String?) {
        guard self.generation == generation, let sessionID, activeSessionID == sessionID else { return }
        recentSpoken = nil
        heard = ""
        lastSubmittedAt = nil
        guard let session = currentSession(), session.running else {
            // Idle playback is not a cancelled turn. Do not hush the next reply merely because the user said Stop.
            speech.stop()
            activity = "Stopped"
            halfDuplexHold = false
            if !fullDuplex { beginListening(generation: generation, sessionID: sessionID) }
            return
        }
        // Only a genuinely running turn is hushed: its cancelled partial answer must not be read back at turn end.
        speech.stop(hushing: sessionID)
        activity = "Stopping the chat…"
        halfDuplexHold = true
        observedRunning = true
        transport?.stopSession(sessionID)
    }

    // MARK: - Dictation and utterance routing

    private func beginListening(generation: Int, sessionID: String?) {
        guard self.generation == generation, let sessionID, activeSessionID == sessionID, !isMuted else { return }
        pendingListen = true
        guard now() >= pendingListenNotBefore else { return }
        if ownsDictation, dictation.isActive { return }
        if ownsDictation, !dictation.isActive { ownsDictation = false }
        guard !dictation.isActive else {
            activity = "Waiting for the other dictation to stop"
            return
        }
        guard let session = currentSession(), session.id == sessionID else { return }
        if !fullDuplex {
            guard !halfDuplexHold, !session.running, !speech.isSpeaking else { return }
        }

        let update: @MainActor (String, Bool) -> Void = { [weak self] text, final in
            self?.heardSpeech(text, final: final, generation: generation, sessionID: sessionID)
        }
        pendingListenNotBefore = now().addingTimeInterval(0.5)
        ownsDictation = true
        if fullDuplex {
            dictation.start(target: .continuousConversation(update, submit: { [weak self] text in
                self?.receiveUtterance(text, generation: generation, sessionID: sessionID)
            }))
        } else {
            dictation.start(target: .conversation(update, submit: { [weak self] in
                guard let self, self.generation == generation, self.activeSessionID == sessionID else { return }
                self.receiveUtterance(self.heard, generation: generation, sessionID: sessionID)
            }))
        }
        pendingListen = false
        activity = nil
    }

    private func heardSpeech(_ text: String, final: Bool, generation: Int, sessionID: String) {
        guard self.generation == generation, activeSessionID == sessionID, !isMuted else { return }
        if dictation.audioSpeechDecision == .echo {
            if final { heard = "" }
            return
        }
        let spoken = echoReference
        if speech.isPlaybackAudible, WandaConversation.isEcho(text, spoken: spoken) {
            if final { heard = "" }
            return
        }
        heard = text

        if !final, case .stop = WandaConversation.utterance(text, spoken: spoken) {
            // An explicit local Stop is allowed to cancel model/tools immediately; ordinary barge-in below is not.
            interrupt(generation: generation, sessionID: sessionID)
            return
        }
        if !final, speech.isPlaybackAudible,
           WandaConversation.shouldInterrupt(partial: text, spoken: spoken, busy: true) {
            // A new request supersedes playback, never the chat's running tools. The final utterance will steer it.
            recentSpoken = nil
            speech.stop()
            activity = "Interrupted speech · listening"
        }
    }

    private func receiveUtterance(_ raw: String, generation: Int, sessionID: String?) {
        guard self.generation == generation, let sessionID, activeSessionID == sessionID, !isMuted else { return }
        guard dictation.audioSpeechDecision != .echo else {
            heard = ""
            return
        }
        let spoken = echoReference
        heard = ""
        switch WandaConversation.utterance(raw, spoken: spoken) {
        case .ignore:
            return
        case .stop:
            recentSpoken = nil
            interrupt(generation: generation, sessionID: sessionID)
        case .submit(let text):
            recentSpoken = nil
            submit(text, generation: generation, sessionID: sessionID)
        }
    }

    /// Internal test seam: this calls the exact checkpoint path used by both dictation targets, without opening audio.
    func receiveUtteranceForTesting(_ text: String) {
        receiveUtterance(text, generation: generation, sessionID: activeSessionID)
    }

    private func submit(_ raw: String, generation: Int, sessionID: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, self.generation == generation, activeSessionID == sessionID, !isMuted,
              let transport, let session = currentSession(), session.id == sessionID else { return }

        // Resolve the latest SessionVM immediately before sending. No queued prompt survives stop or a chat switch.
        speech.stop()
        let accepted = session.running
            ? transport.steer(text, sessionID: sessionID)
            : transport.send(text, sessionID: sessionID)
        activity = accepted ? nil : "The message wasn't sent"
        if !fullDuplex {
            halfDuplexHold = accepted
            observedRunning = session.running
            lastSubmittedAt = accepted ? now() : nil
            // A pause finishes this dictation target. Re-arm listening for the next turn; running/playback gates in
            // beginListening decide when it is safe to open the microphone again.
            pendingListen = true
        }
    }

    // MARK: - Session progress and half-duplex listening

    private func monitor(generation: Int, sessionID: String) {
        guard self.generation == generation, activeSessionID == sessionID else { return }
        if ownsDictation, !dictation.isActive { ownsDictation = false }
        guard let session = currentSession(), session.id == sessionID else {
            // A deleted/archived chat is not just an error state: invisible capture must end immediately.
            stop()
            return
        }
        speakNewToolMilestones(in: session)

        if session.running {
            observedRunning = true
        } else if observedRunning {
            observedRunning = false
            halfDuplexHold = false
            lastSubmittedAt = nil
            if activity == "Stopping the chat…" { activity = "Stopped" }
        }
        // A very fast local answer can begin and end between monitor ticks. Do not leave half duplex held forever.
        if !session.running, halfDuplexHold, let lastSubmittedAt,
           now().timeIntervalSince(lastSubmittedAt) >= 0.75 {
            self.lastSubmittedAt = nil
            halfDuplexHold = false
        }
        if pendingListen, !dictation.isActive {
            beginListening(generation: generation, sessionID: sessionID)
        }
    }

    private func speakNewToolMilestones(in session: SessionVM) {
        // The suffix bound keeps monitoring cheap in a long code chat. Existing entries were primed at start, so only
        // newly started or newly finished calls can produce speech; assistant replies remain ChatComposer's job.
        for entry in session.entries.suffix(100) {
            guard let tool = entry.tool else { continue }
            let wasFinished = toolStates[entry.id]
            if wasFinished == nil {
                speakProgress(toolName: tool.name, preview: tool.preview, success: tool.isOk,
                              outcome: tool.isFinished ? tool.summary : nil)
            } else if wasFinished == false, tool.isFinished {
                speakProgress(toolName: tool.name, preview: tool.preview, success: tool.isOk, outcome: tool.summary)
            }
            toolStates[entry.id] = tool.isFinished
        }
    }

    private func speakProgress(toolName: String, preview: String, success: Bool?, outcome: String?) {
        guard activeSessionID != nil,
              let update = WandaSpeech.progressSummary(toolName: toolName, toolPreview: preview,
                                                        success: success, outcomeSummary: outcome) else { return }
        let date = now()
        guard progressBudget.shouldSpeak(milestone: update, at: date, significantChange: success == false) else { return }
        progressBudget = progressBudget.recording(milestone: update, at: date)
        recentSpoken = (update, date)
        speech.speak(update) // Replaces, rather than queues behind, the preceding progress sentence.
    }

    private var echoReference: String? {
        var recent = recentSpoken
        if let playback = speech.recentSpeechForEchoTail,
           recent == nil || playback.endedAt > recent!.endedAt {
            recent = playback
        }
        return WandaConversation.echoReference(
            current: speech.isPlaybackAudible ? speech.spokenText : nil,
            recent: recent?.text, endedAt: recent?.endedAt, now: now())
    }

    /// AppTransport may hydrate or replace a chat object. Prefer its latest object over the weak start-time reference.
    @discardableResult
    private func currentSession() -> SessionVM? {
        guard let activeSessionID else { return nil }
        if let latest = transport?.sessions.first(where: { $0.id == activeSessionID }) {
            activeSession = latest
            return latest
        }
        // A removed chat is not a destination, even if its old view model is still retained by a closing view.
        if transport != nil { return nil }
        return activeSession?.id == activeSessionID ? activeSession : nil
    }
}
