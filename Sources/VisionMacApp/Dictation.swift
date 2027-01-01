import SwiftUI
import AppKit
import QuartzCore
@preconcurrency import AVFoundation
@preconcurrency import Speech
import VisionHarnessCore

// MARK: - Voice input (⇧⌘S)
//
// Edit ▸ Start Voice Input (⇧⌘S), or the microphone in the prompt, listens and types what you say into the prompt at
// the caret. Words appear as they are heard and are corrected in place as the recognizer firms them up. ⇧⌘S again,
// Esc, or the bar's Stop button stops; so can a pause ("Send when I stop talking") or saying "send it" at the end
// (both off by default, Settings ▸ General ▸ Voice), which also send the prompt.
//
// Recognition is Apple's Speech framework: on this Mac when the language supports it, otherwise Apple's servers.
// Server recognition stops after about a minute, so the controller starts a fresh task every fifty seconds or so,
// at a pause when it can, and keeps the audio flowing into whichever task is current; `DictationTranscript` joins
// the pieces. The microphone runs through an AVAudioEngine owned by `DictationAudio`, which does its setup and its
// per-buffer work on a queue of its own: the main thread only sees the words and a level for the meter.
//
// Anything else that wants to listen (the menu bar, Siri) calls `DictationController.shared.start(target:)`:
// `.newChat` opens a new chat and dictates its first prompt, `.handler` hands the words to a closure.

/// Where dictated words go.
enum DictationTarget {
    /// The prompt (or whichever editable text view has the keyboard focus).
    case focusedComposer
    /// A new chat: the window comes forward, a chat opens, and its prompt is dictated.
    case newChat
    /// A particular text view.
    case textView(NSTextView)
    /// A closure, given everything heard so far each time it changes; `final` is true once, when listening stops.
    case handler(@MainActor (_ text: String, _ final: Bool) -> Void)
    /// A hands-free conversation: a pause submits the utterance through `submit`, independently of the ordinary
    /// composer's "send on silence" preference. Wanda uses this; the two closures have the same ownership rules.
    case conversation(@MainActor (_ text: String, _ final: Bool) -> Void,
                      submit: @MainActor () -> Void)
    /// A full-duplex local conversation: utterances checkpoint without closing recognition, and independent AVAudioPlayer
    /// playback keeps the raw microphone intelligible. Current/recent-speech textual guards reject echo.
    case continuousConversation(@MainActor (_ text: String, _ final: Bool) -> Void,
                                submit: @MainActor (_ text: String) -> Void)
}

enum DictationEngine: String, CaseIterable, Sendable {
    case apple
    case tinyASR = "tinyasr"

    var label: String { self == .apple ? "Apple" : "tinyASR" }
}

/// The voice-input settings, in UserDefaults (Settings ▸ General ▸ Voice).
enum DictationSettings {
    static let localeKey = "Vision.dictation.locale"
    static let preferOnDeviceKey = "Vision.dictation.preferOnDevice"
    static let sendOnSilenceKey = "Vision.dictation.sendOnSilence"
    static let silenceSecondsKey = "Vision.dictation.silenceSeconds"
    static let voiceSendKey = "Vision.dictation.voiceSend"
    static let engineKey = "Vision.dictation.engine"

    static var engine: DictationEngine { engine(in: .standard) }
    static func engine(in defaults: UserDefaults) -> DictationEngine {
        DictationEngine(rawValue: defaults.string(forKey: engineKey) ?? "") ?? .apple
    }

    static var localeIdentifier: String { UserDefaults.standard.string(forKey: localeKey) ?? "" }
    static var preferOnDevice: Bool { UserDefaults.standard.object(forKey: preferOnDeviceKey) as? Bool ?? true }
    static var sendOnSilence: Bool { UserDefaults.standard.bool(forKey: sendOnSilenceKey) }
    static var silenceSeconds: Double {
        let value = UserDefaults.standard.double(forKey: silenceSecondsKey)
        return value > 0 ? min(max(value, 0.8), 6) : 2
    }
    static var voiceSend: Bool { UserDefaults.standard.bool(forKey: voiceSendKey) }

    /// The language to recognize: the one picked in Settings, else the system's.
    static var locale: Locale {
        localeIdentifier.isEmpty ? Locale.current : Locale(identifier: localeIdentifier)
    }
}

@MainActor
@Observable
final class DictationController {
    static let shared = DictationController()

    enum Phase: Equatable { case idle, starting, listening, finishing }

    private(set) var phase: Phase = .idle
    /// The microphone's loudness, 0…1, for the meter (about fifteen times a second while listening).
    private(set) var level: Double = 0
    /// When listening began, for the elapsed time.
    private(set) var startedAt: Date?
    /// Why listening couldn't start or stopped early, shown in the prompt's bar until dismissed or the next start.
    var errorMessage: String?
    /// The privacy pane `errorMessage` is about, for its "Open System Settings" button.
    private(set) var errorPermission: PrivacyPermission?
    /// Whether the words are recognized on this Mac (otherwise by Apple's servers).
    private(set) var onDevice = false
    /// What has been heard so far.
    private(set) var heard = ""
    /// Whether the dictation will send its prompt by itself (a pause or "send it"), for the bar to say so.
    private(set) var sendsByItself = false

    var isActive: Bool { phase != .idle }
    /// Whether the active target is Wanda's hands-free conversation rather than an ordinary composer or menu-bar
    /// handler. Wanda uses this to avoid cancelling somebody else's dictation while its own view disappears.
    var isConversationActive: Bool { isActive && (target is ConversationSink || requestedConversation != nil) }
    var isContinuousConversationActive: Bool {
        guard isActive else { return false }
        if let sink = target as? ConversationSink { return sink.continuous }
        return requestedConversation == true
    }
    /// Ordinary dictation must stop playback to avoid recognizing the app. Full-duplex Wanda instead routes playback
    /// through its voice-processing audio engine and filters any residual textual echo.
    var blocksSpeech: Bool { isActive && !isContinuousConversationActive }

    /// Opens a new chat for `.newChat`; installed by the app (it needs the AppModel).
    @ObservationIgnored var openNewChat: (@MainActor () -> Void)?
    /// Continuous Wanda owns Esc directly; relying on SwiftUI focus lets model work continue when the composer has it.
    @ObservationIgnored var onContinuousEscape: (@MainActor () -> Void)?

    // The running dictation.
    @ObservationIgnored private var target: Sink?
    /// Set synchronously when a conversation start is requested, before authorization/sink resolution. Stop must be
    /// able to cancel that attempt even while `target` is still nil.
    @ObservationIgnored private var requestedConversation: Bool?
    @ObservationIgnored private var transcript = DictationTranscript()
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var localASR: LocalASRClient?
    @ObservationIgnored private let localAudioQueue = DispatchQueue(label: "vision.dictation.tinyasr", qos: .userInitiated)
    @ObservationIgnored private let audio = DictationAudio()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var requests: [Int: SFSpeechAudioBufferRecognitionRequest] = [:]
    @ObservationIgnored private var tasks: [Int: SFSpeechRecognitionTask] = [:]
    @ObservationIgnored private var generationStartedAt = Date()
    @ObservationIgnored private var lastHeardAt = Date()
    @ObservationIgnored private var lastAudioActivityAt = Date()
    @ObservationIgnored private var recentFailures: [Date] = []
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var escapeMonitor: Any?
    @ObservationIgnored private var configurationObserver: NSObjectProtocol?
    @ObservationIgnored private var sendPending = false
    @ObservationIgnored private var checkpointInFlight = false
    @ObservationIgnored private var checkpointSerial = 0
    @ObservationIgnored private var checkpointTextOverride: String?
    /// A natural playback completion flushes only that echo session; its checkpoint must never reach the model.
    @ObservationIgnored private var discardNextCheckpoint = false
    @ObservationIgnored private var endOfTurnReady = false
    /// Changes whenever a local recognizer session or mute boundary starts. Callbacks from older epochs are discarded.
    @ObservationIgnored private var asrEpoch = 0
    /// Mic mute drops PCM locally while keeping the warm recognizer and conversation alive.
    @ObservationIgnored private(set) var isMuted = false
    /// Audio-reference decision for the current utterance, updated before each PCM push. During finish/submit the
    /// immutable decision captured at that checkpoint boundary takes precedence over any newer global audio state.
    @ObservationIgnored private var submissionSpeechDecision: WandaAudioSpeechDecision?
    @ObservationIgnored var audioSpeechDecision: WandaAudioSpeechDecision {
        submissionSpeechDecision ?? WandaEchoAudio.shared.currentSpeechDecision
    }
    /// Counts starts, so a start that is still asking for permission when it's stopped and started again gives up
    /// rather than running alongside the new one.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var lastInputRestart = Date.distantPast

    private init() {}

    // MARK: Starting and stopping

    /// ⇧⌘S: start listening into the prompt, or stop.
    func toggle() {
        if isActive { stop() } else { start(target: .focusedComposer) }
    }

    /// The microphone beside the prompt: start listening into the prompt itself (not into whatever text view has the
    /// focus, such as the code editor beside the chat), or stop.
    func togglePrompt() {
        if isActive { stop(); return }
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        let prompt = ComposerTextView.lastFocused.flatMap { $0.window != nil && $0.isEditable ? $0 : nil }
            ?? Self.composer(in: window)
        guard let prompt else { start(target: .focusedComposer); return }
        prompt.window?.makeFirstResponder(prompt)
        start(target: .textView(prompt))
    }

    /// Start listening into `target`. Does nothing while already listening (call `stop` first).
    func start(target: DictationTarget = .focusedComposer) {
        guard phase == .idle else { return }
        switch target {
        case .conversation: requestedConversation = false
        case .continuousConversation: requestedConversation = true
        default: requestedConversation = nil
        }
        errorMessage = nil
        errorPermission = nil
        phase = .starting
        discardNextCheckpoint = false
        WandaEchoAudio.shared.reset()
        attempt += 1
        let attempt = attempt
        // A reply being read aloud would be heard as speech.
        SpeechReader.shared.stop()
        Task { await begin(target, attempt: attempt) }
    }

    /// Silence microphone capture without unloading tinyASR or ending the conversation. Muted audio never reaches
    /// the recognizer or any speech service. A muted utterance is discarded rather than submitted after unmute.
    func setMuted(_ muted: Bool) {
        guard isMuted != muted else { return }
        isMuted = muted
        asrEpoch += 1 // old tinyASR text/checkpoint callbacks must never cross this boundary
        audio.setMuted(muted)
        transcript = DictationTranscript()
        heard = ""
        target?.show("")
        endOfTurnReady = false
        checkpointInFlight = false
        checkpointTextOverride = nil
        discardNextCheckpoint = false
        checkpointSerial += 1
        WandaEchoAudio.shared.resetSpeechDecision()
        level = 0
        if muted {
            for task in tasks.values { task.cancel() }
            tasks = [:]
            requests = [:]
        } else {
            // Do not replay the pre-mute utterance. New speech starts a fresh recognition/checkpoint window.
            lastAudioActivityAt = .now
            lastHeardAt = .now
            if recognizer != nil, phase == .listening { startTask() }
        }
    }

    func toggleMuted() { setMuted(!isMuted) }

    /// Release-to-talk sends immediately even if ambient noise kept the automatic quiet gate open.
    func checkpointNow() {
        guard phase == .listening, target?.continuous == true, !isMuted,
              audioSpeechDecision != .echo || WandaEchoAudio.shared.hasUserEvidenceForCheckpoint,
              !transcript.isEmpty, !checkpointInFlight else { return }
        checkpointInFlight = true
        checkpointSerial += 1
        let serial = checkpointSerial
        endOfTurnReady = false
        let client = localASR
        localAudioQueue.async {
            WandaEchoAudio.shared.captureCheckpointDecision(for: serial)
            client?.checkpoint()
        }
        armCheckpointTimeout(serial: serial)
    }

    /// Flush a naturally completed playback utterance out of tinyASR so its delayed checkpoint cannot become a user
    /// request. A newer independent utterance is never discarded, even if it begins before this checkpoint returns.
    func flushCompletedSpeechEcho(ifEchoOf spoken: String) {
        guard phase == .listening, target?.continuous == true, !isMuted, localASR != nil,
              !WandaEchoAudio.shared.hasUserEvidenceForCheckpoint else { return }
        let current = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard audioSpeechDecision == .echo || current.isEmpty || WandaConversation.isEcho(current, spoken: spoken) else { return }
        discardNextCheckpoint = true
        checkpointTextOverride = nil
        endOfTurnReady = false
        transcript = DictationTranscript()
        heard = ""
        target?.show("")
        lastHeardAt = .now
        guard !checkpointInFlight else { return }
        checkpointInFlight = true
        checkpointSerial += 1
        let serial = checkpointSerial
        let client = localASR
        localAudioQueue.async {
            WandaEchoAudio.shared.captureCheckpointDecision(for: serial)
            client?.checkpoint()
        }
        armCheckpointTimeout(serial: serial)
    }

    /// Stop listening. With `send`, the prompt goes once the last words are in (a composer target only).
    func stop(send: Bool = false) {
        guard phase == .starting || phase == .listening else { return }
        phase = .finishing
        setMuted(false)
        sendPending = send
        Task { await finish() }
    }

    /// Play one local-audio chunk through the continuous conversation's shared audio engine. The microphone stays
    /// open, and the completion starts the next already-synthesized chunk.
    func playConversationAudio(_ data: Data) async throws {
        guard isContinuousConversationActive else { throw CancellationError() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                Task { @MainActor in
                    do {
                        try await audio.play(data) { continuation.resume() }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.stopConversationPlayback() }
        }
    }

    func stopConversationPlayback() {
        Task { await audio.stopPlayback() }
    }

    func startConversationPCM() async throws {
        guard isContinuousConversationActive else { throw CancellationError() }
        try await audio.startPCM()
    }

    func enqueueConversationPCM(_ pcm16: Data) {
        audio.enqueuePCM(pcm16)
    }

    func finishConversationPCM() async {
        await audio.finishPCM()
    }

    private func begin(_ requested: DictationTarget, attempt: Int) async {
        // Still this start, not stopped (or stopped and started again) while it waited.
        var current: Bool { phase == .starting && self.attempt == attempt }
        let engine = DictationSettings.engine
        // tinyASR needs the microphone only: it never asks for or uses Apple's Speech Recognition permission.
        if let problem = await Self.authorize(requireSpeech: engine == .apple) {
            if current { fail(problem.message, permission: problem.permission) }
            return
        }
        guard current else { return }
        var recognizer: SFSpeechRecognizer?
        if engine == .apple {
            recognizer = Self.makeRecognizer()
            guard let recognizer else {
                fail("Voice input doesn't support \(Self.languageName(DictationSettings.locale)). Pick another language in Settings ▸ General ▸ Voice.")
                return
            }
            guard recognizer.isAvailable else {
                fail("Speech recognition isn't available right now — it may need a network connection for \(Self.languageName(recognizer.locale)).")
                return
            }
        }
        guard let sink = await resolve(requested) else {
            if current { fail("Click in the prompt first: there's nowhere to type what you say.") }
            return
        }
        guard current else { return }   // stopped while finding the prompt
        self.recognizer = recognizer
        onDevice = engine == .tinyASR || (recognizer?.supportsOnDeviceRecognition == true && DictationSettings.preferOnDevice)
        target = sink
        transcript = DictationTranscript()
        heard = ""
        checkpointInFlight = false
        checkpointTextOverride = nil
        endOfTurnReady = false
        generation = 0
        recentFailures = []
        sendsByItself = sink.canSubmit && (DictationSettings.sendOnSilence || DictationSettings.voiceSend || sink.sendsOnSilence)

        var local: LocalASRClient?
        if engine == .tinyASR {
            do {
                asrEpoch += 1
                let epoch = asrEpoch
                let language = DictationSettings.localeIdentifier.isEmpty ? DictationSettings.locale.identifier : DictationSettings.localeIdentifier
                let command = try LocalVoiceCommands.asr(root: LocalVoiceCommands.defaultRoot, language: language)
                let client = LocalASRClient(command: command, onText: { [weak self] text, final in
                    Task { @MainActor in self?.receivedLocal(text, final: final, epoch: epoch) }
                }, onCheckpoint: { [weak self] text in
                    Task { @MainActor in self?.receivedCheckpoint(text, epoch: epoch) }
                }, onEndOfTurn: { [weak self] _ in
                    Task { @MainActor in self?.receivedEndOfTurn(epoch: epoch) }
                }, onError: { [weak self] message in
                    Task { @MainActor in self?.localFailed(message, epoch: epoch) }
                })
                local = client
                localASR = client
                try await client.start()
                guard current else { client.cancel(); return }
            } catch {
                if current {
                    fail("tinyASR couldn't start: \(error.localizedDescription). Run its setup in Settings ▸ General ▸ Voice, or choose Apple dictation.")
                }
                return
            }
        }

        do {
            var pcmHandler: (@Sendable (Data) -> Void)?
            if let local {
                let queue = localAudioQueue
                // DictationAudio drops muted samples at the tap. Keep live PCM on the same FIFO queue as checkpoint
                // so a release/pause can never overtake the final microphone frames. The tap supplies a capture-time
                // estimate; matching and any backpressure stay off the real-time thread and the main actor.
                pcmHandler = { data in
                    let firstSampleAt = CACurrentMediaTime() - Double(data.count / 4) / 16_000
                    queue.async { [weak self] in
                        let filtered = WandaEchoAudio.shared.filterMicrophone(data, at: firstSampleAt)
                        local.push(filtered.audio)
                        Task { @MainActor in self?.noteAudioDecision(filtered.match) }
                    }
                }
            }
            try await audio.start(onLevel: { [weak self] level in
                Task { @MainActor in self?.meter(level) }
            // Raw tinyASR stays intelligible on this Mac; Voice Processing made both speaker and user speech
            // unrecognizable. Playback-reference suppression and Wanda's textual fallback handle residual echo.
            // Playback uses SpeechReader's independent AVAudioPlayer, not a graph player node. The microphone stays
            // raw and available for barge-in; no disconnected AVAudioPlayerNode is ever scheduled.
            }, onPCM: pcmHandler, voiceProcessing: false, conversationPlayback: false)
        } catch {
            guard current else { return }
            target = nil
        requestedConversation = nil
            fail((error as? DictationAudio.Failure)?.message ?? "The microphone couldn't start: \(error.localizedDescription)")
            return
        }
        guard current else {
            // Stopped while the microphone started. A newer start owns the engine now if there is one.
            if phase == .idle || phase == .finishing { await audio.stop() }
            return
        }
        startedAt = .now
        lastHeardAt = .now
        lastAudioActivityAt = .now
        phase = .listening
        if local == nil { startTask() }
        installMonitors()
    }

    private func finish() async {
        removeMonitors()
        await audio.stop()
        for request in requests.values { request.endAudio() }
        // The last words arrive shortly after the audio ends; wait a moment for them, not forever.
        let deadline = Date().addingTimeInterval(1.2)
        while !tasks.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        for task in tasks.values { task.cancel() }
        tasks = [:]
        requests = [:]
        recognizer = nil

        let sink = target
        var text = transcript.text
        if let local = localASR {
            if startedAt == nil {
                // Stop while the model was still loading: no need to wait for a final recognition pass.
                local.cancel()
            } else {
                // Arm the timeout before draining: a Python reader that stopped consuming must not strand Stop
                // behind a blocked FileHandle.write on the audio queue.
                let timeout = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    local.cancel()
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    localAudioQueue.async { continuation.resume() }
                }
                do {
                    let final = try await local.finish()
                    transcript.apply(final, generation: max(1, generation), isFinal: true)
                    text = transcript.text
                    heard = text
                } catch {
                    errorMessage = "tinyASR couldn't finish the last words: \(error.localizedDescription). The words already shown are kept."
                }
                timeout.cancel()
            }
            localASR = nil
        }
        target = nil
        requestedConversation = nil
        isMuted = false
        let wantsSend = sendPending
        sendPending = false
        if let sink, sink.canSubmit, DictationSettings.voiceSend, let stripped = VoiceCommand.strippingSend(from: text) {
            text = stripped
            sink.show(text)
            sink.finish(text)
            // Always: the composer's own send decides whether there is anything to go (words typed before, pictures,
            // file or folder chips), and does nothing when there isn't.
            sink.submit()
        } else {
            sink?.finish(text)
            if wantsSend, let sink, sink.canSubmit, !text.isEmpty { sink.submit() }
        }
        level = 0
        startedAt = nil
        sendsByItself = false
        phase = .idle
    }

    private func fail(_ message: String, permission: PrivacyPermission? = nil) {
        // The bar above the prompt says why; the beep is for when no prompt is on screen.
        NSSound.beep()
        errorMessage = message
        errorPermission = permission
        removeMonitors()
        for task in tasks.values { task.cancel() }
        tasks = [:]
        requests = [:]
        localASR?.cancel()
        localASR = nil
        target?.finish(transcript.text)
        target = nil
        requestedConversation = nil
        isMuted = false
        level = 0
        startedAt = nil
        sendsByItself = false
        phase = .idle
        Task { await audio.stop() }
    }

    // MARK: Recognition tasks

    private func receivedLocal(_ text: String, final: Bool, epoch: Int) {
        guard epoch == asrEpoch, !isMuted, localASR != nil, phase == .listening || phase == .finishing else { return }
        let before = transcript.text
        // tinyASR sends the whole session transcript on every update, not a sequence of independent tasks.
        transcript.apply(text, generation: max(1, generation), isFinal: final)
        heard = transcript.text
        if heard != before {
            lastHeardAt = .now
            target?.show(heard)
        }
    }

    private func receivedEndOfTurn(epoch: Int) {
        guard epoch == asrEpoch, !isMuted, phase == .listening, target?.continuous == true, !transcript.isEmpty else { return }
        endOfTurnReady = true
    }

    private func receivedCheckpoint(_ text: String, epoch: Int) {
        guard epoch == asrEpoch else { return }
        // Wanda reads this immutable boundary decision synchronously from finish/submit below; only then may the
        // next utterance start. Later PCM/playback cannot change what this checkpoint was when it was queued.
        let boundaryDecision = WandaEchoAudio.shared.consumeCheckpointDecision(for: checkpointSerial)
            ?? WandaEchoAudio.shared.currentSpeechDecision
        let discard = discardNextCheckpoint && boundaryDecision != .user
        discardNextCheckpoint = false
        checkpointInFlight = false
        endOfTurnReady = false
        guard !isMuted, phase == .listening, target?.continuous == true else { return }
        submissionSpeechDecision = boundaryDecision
        defer {
            submissionSpeechDecision = nil
            WandaEchoAudio.shared.resetSpeechDecision()
        }
        let final = (checkpointTextOverride ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        checkpointTextOverride = nil
        transcript = DictationTranscript()
        heard = ""
        lastHeardAt = .now
        target?.show("")
        guard !discard, !final.isEmpty else { return }
        target?.finish(final)
        target?.submit()
    }

    private func localFailed(_ message: String, epoch: Int? = nil) {
        guard epoch == nil || epoch == asrEpoch, phase == .listening else { return }
        fail("tinyASR stopped: \(message). Your microphone is off; choose Apple dictation or run tinyASR setup again.")
    }

    /// A new recognition task, fed by the microphone from now on. The one before it (if any) is told its audio has
    /// ended and finishes on its own; its last words still land in the transcript in their place.
    private func startTask() {
        guard let recognizer else { return }
        generation += 1
        let number = generation
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = onDevice
        let previous = requests[number - 1]
        requests[number] = request
        audio.feed(request)
        previous?.endAudio()
        generationStartedAt = .now
        tasks[number] = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            // Called on the recognizer's queue; only plain values cross to the main actor.
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { ($0 as NSError).code }
            let failureText = error?.localizedDescription
            Task { @MainActor in
                self?.received(text, final: isFinal, failure: failure, failureText: failureText, generation: number)
            }
        }
    }

    private func received(_ text: String?, final: Bool, failure: Int?, failureText: String?, generation number: Int) {
        guard !isMuted, phase == .listening || phase == .finishing, tasks[number] != nil || text != nil else { return }
        if let text {
            let before = transcript.text
            transcript.apply(text, generation: number, isFinal: final)
            let now = transcript.text
            if now != before {
                heard = now
                lastHeardAt = .now
                target?.show(now)
            }
        }
        let ended = final || failure != nil
        guard ended else { return }
        tasks[number] = nil
        requests[number] = nil
        // The current task ended by itself while still listening (a long silence, a network hiccup): carry on in a
        // fresh one. Repeated failures stop with the reason instead of looping.
        guard phase == .listening, number == generation else { return }
        if let failure, !Self.harmless(failure) {
            recentFailures = recentFailures.filter { $0.timeIntervalSinceNow > -10 } + [.now]
            if recentFailures.count >= 4 {
                fail("Speech recognition keeps failing: \(failureText ?? "error \(failure)").")
                return
            }
        }
        startTask()
    }

    /// Errors that only mean "nothing was said" or "cancelled".
    private static func harmless(_ code: Int) -> Bool {
        [1110, 216, 301, 203].contains(code)
    }

    // MARK: The meter, the clock, pauses

    private func noteAudioDecision(_ match: WandaEchoMatch) {
        guard phase == .listening || phase == .finishing else { return }
        if match.hasUserAudio { lastAudioActivityAt = .now }
        // The utterance latch itself was updated under WandaEchoAudio's lock before local.push. This main-actor
        // callback only maintains the checkpoint activity clock; it cannot race the decision used at submission.
    }

    private func meter(_ value: Float) {
        guard phase == .listening, !isMuted else { return }
        // Rise quickly, fall gently, so the meter reads as a voice rather than flicker. The raw level remains visual;
        // only non-echo audio advances the checkpoint activity clock.
        let target = Double(value)
        if self.target?.continuous == true, target > 0.08, audioSpeechDecision != .echo { lastAudioActivityAt = .now }
        level = target > level ? target : level * 0.75 + target * 0.25
    }

    private func installMonitors() {
        monitor?.cancel()
        monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.tick()
            }
        }
        // Esc stops, wherever the focus is.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .function]).isEmpty
            else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard DictationController.shared.phase == .listening else { return false }
                // Full duplex keeps listening during computer work. Let Wanda's Esc handler interrupt that work and
                // clear queued requests instead of consuming Esc here merely to tear down the microphone.
                if DictationController.shared.isContinuousConversationActive {
                    if let interrupt = DictationController.shared.onContinuousEscape {
                        interrupt()
                        return true
                    }
                    return false
                }
                DictationController.shared.stop()
                return true
            }
            return handled ? nil : event
        }
        // A microphone plugged in or taken away (AirPods, a USB mic): the engine has stopped; start it again on the
        // new input, in a new recognition task (the audio format may have changed).
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self, audio] note in
            // Only our own engine's changes (anything else in the app with an engine posts these too).
            guard audio.owns(note.object) else { return }
            MainActor.assumeIsolated { self?.inputChanged() }
        }
    }

    private func removeMonitors() {
        monitor?.cancel()
        monitor = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
    }

    private func inputChanged() {
        // (Starting the engine can itself announce a change; only a later one means the input moved.)
        // (So can starting the replacement engine: changes within a second of a restart are part of that restart.)
        guard phase == .listening, audio.isRunning, Date().timeIntervalSince(startedAt ?? .now) > 1,
              Date().timeIntervalSince(lastInputRestart) > 1 else { return }
        lastInputRestart = .now
        // Replacing the engine invalidates every scheduled PCM buffer. Cancel the reply instead of silently dropping
        // its remaining audio or letting late chunks enter a new playback session after AirPods/USB changes.
        if SpeechReader.shared.isSpeaking { SpeechReader.shared.stop() }
        Task {
            do {
                try await audio.restart()
                lastInputRestart = .now
                guard phase == .listening else { return }
                startTask()
            } catch {
                guard phase == .listening else { return }
                fail((error as? DictationAudio.Failure)?.message ?? "The microphone went away.", permission: nil)
            }
        }
    }

    private func tick() {
        guard phase == .listening, !isMuted else { return }
        let quiet = Date().timeIntervalSince(lastHeardAt)
        let audioQuiet = Date().timeIntervalSince(lastAudioActivityAt)
        let canSubmit = target?.canSubmit ?? false
        // Full-duplex Wanda commits an utterance in place. The microphone and warm ASR model remain running while the
        // model works and while Wanda answers; a later utterance can therefore interrupt either one.
        if canSubmit, target?.continuous == true {
            // The global "send it" preference is text processing here, never a reason to tear down continuous ASR.
            if DictationSettings.voiceSend, quiet > 0.9,
               let stripped = VoiceCommand.strippingSend(from: transcript.text) {
                var cleaned = DictationTranscript()
                cleaned.apply(stripped, generation: max(1, generation), isFinal: false)
                transcript = cleaned
                heard = stripped
                checkpointTextOverride = stripped
            }
            // tinyASR's English end-of-turn head commits at about 480 ms. Other models use their native 1.6–3 s
            // sentence boundary; the conservative fallback avoids duplicating words that have not committed yet.
            if !checkpointInFlight,
               audioSpeechDecision != .echo || WandaEchoAudio.shared.hasUserEvidenceForCheckpoint,
               WandaConversation.shouldCheckpoint(hasText: !transcript.isEmpty, endOfTurnReady: endOfTurnReady,
                                                  audioQuiet: audioQuiet, transcriptQuiet: quiet) {
                checkpointInFlight = true
                checkpointSerial += 1
                let serial = checkpointSerial
                endOfTurnReady = false
                let client = localASR
                // Preserve audio order and keep a blocked pipe write off the main actor: every earlier PCM push is
                // already on this serial queue, so the native session cannot reset before those samples arrive.
                localAudioQueue.async {
            WandaEchoAudio.shared.captureCheckpointDecision(for: serial)
            client?.checkpoint()
        }
                self.armCheckpointTimeout(serial: serial)
            }
            return
        }
        // "Send it" at the end, followed by a short pause: stop and send for ordinary, non-continuous dictation.
        if canSubmit, DictationSettings.voiceSend, quiet > 0.9, VoiceCommand.strippingSend(from: transcript.text) != nil {
            stop(send: true)
            return
        }
        // "Send when I stop talking".
        if canSubmit, DictationSettings.sendOnSilence || target?.sendsOnSilence == true,
           !transcript.isEmpty, quiet > DictationSettings.silenceSeconds {
            stop(send: true)
            return
        }
        // Nothing heard for two minutes: the microphone shouldn't stay open by accident.
        if quiet > 120 {
            stop()
            return
        }
        // Server recognition ends at about a minute: hand over to a fresh task at a pause after fifty seconds, or
        // regardless at fifty-seven.
        if !onDevice {
            let age = Date().timeIntervalSince(generationStartedAt)
            if age > 57 || (age > 50 && quiet > 0.6) { startTask() }
        }
    }

    private func armCheckpointTimeout(serial: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.checkpointInFlight, self.checkpointSerial == serial else { return }
            self.localFailed("the utterance checkpoint took too long")
        }
    }

    // MARK: Permissions

    struct Problem { let message: String; let permission: PrivacyPermission? }

    /// Speech Recognition and the microphone, asked for if they haven't been yet. Nil when both are allowed.
    static func authorize(requireSpeech: Bool = true) async -> Problem? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["NSSpeechRecognitionUsageDescription"] != nil, info["NSMicrophoneUsageDescription"] != nil else {
            return Problem(message: "Voice input works in the built app (./bundle.sh): macOS won't let a bare executable use the microphone.",
                           permission: nil)
        }
        if requireSpeech {
            var speech = SFSpeechRecognizer.authorizationStatus()
            if speech == .notDetermined {
                speech = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
                }
            }
            guard speech == .authorized else {
                return Problem(message: "\(AppIdentity.name) isn't allowed to use Speech Recognition. Turn it on in System Settings ▸ Privacy & Security ▸ Speech Recognition.",
                               permission: .speechRecognition)
            }
        }
        var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        if microphone == .notDetermined {
            microphone = await AVCaptureDevice.requestAccess(for: .audio) ? .authorized : .denied
        }
        guard microphone == .authorized else {
            return Problem(message: "\(AppIdentity.name) isn't allowed to use the microphone. Turn it on in System Settings ▸ Privacy & Security ▸ Microphone.",
                           permission: .microphone)
        }
        return nil
    }

    private static func makeRecognizer() -> SFSpeechRecognizer? {
        let recognizer = SFSpeechRecognizer(locale: DictationSettings.locale)
            ?? (DictationSettings.localeIdentifier.isEmpty ? SFSpeechRecognizer() : nil)
        recognizer?.defaultTaskHint = .dictation
        return recognizer
    }

    static func languageName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    // MARK: Targets

    private func resolve(_ requested: DictationTarget) async -> Sink? {
        switch requested {
        case .handler(let handler):
            return HandlerSink(handler)
        case .conversation(let handler, let submit):
            return ConversationSink(handler, submit: submit)
        case .continuousConversation(let handler, let submit):
            return ConversationSink(handler, continuousSubmit: submit)
        case .textView(let textView):
            return TextViewSink(textView)
        case .focusedComposer:
            return Self.focusedTextView().map(TextViewSink.init)
        case .newChat:
            openNewChat?()
            AppDelegate.openMainWindow()
            // The chat's prompt appears once SwiftUI has laid the new chat out.
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                if let composer = Self.composer(in: NSApp.keyWindow) {
                    composer.window?.makeFirstResponder(composer)
                    return TextViewSink(composer)
                }
            }
            return nil
        }
    }

    /// The text view the words should go into: the focused one if it takes typing, else the prompt.
    static func focusedTextView() -> NSTextView? {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let focused = window?.firstResponder as? NSTextView, focused.isEditable {
            return focused
        }
        if let last = ComposerTextView.lastFocused, last.window != nil, last.isEditable {
            last.window?.makeFirstResponder(last)
            return last
        }
        if let composer = composer(in: window) ?? NSApp.windows.lazy.compactMap({ composer(in: $0) }).first {
            composer.window?.makeFirstResponder(composer)
            return composer
        }
        return nil
    }

    static func composer(in window: NSWindow?) -> ComposerTextView? {
        guard let root = window?.contentView else { return nil }
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if let composer = view as? ComposerTextView, composer.isEditable { return composer }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
}

// MARK: - The menu-bar launcher's mic

extension DictationController: TrayDictationProvider {
    var isListening: Bool { phase == .starting || phase == .listening }

    func startDictation(update: @escaping @MainActor (String) -> Void) {
        start(target: .handler { text, _ in update(text) })
    }

    func stopDictation() { stop() }
}

// MARK: - Where the words land

@MainActor
private protocol Sink: AnyObject {
    /// Everything heard so far.
    func show(_ text: String)
    /// Listening stopped; `text` is final.
    func finish(_ text: String)
    var canSubmit: Bool { get }
    /// Wanda always sends at a pause; ordinary composers opt in through Voice settings.
    var sendsOnSilence: Bool { get }
    var continuous: Bool { get }
    func submit()
}

private extension Sink {
    var sendsOnSilence: Bool { false }
    var continuous: Bool { false }
}

@MainActor
private final class HandlerSink: Sink {
    let handler: @MainActor (String, Bool) -> Void
    init(_ handler: @escaping @MainActor (String, Bool) -> Void) { self.handler = handler }
    func show(_ text: String) { handler(text, false) }
    func finish(_ text: String) { handler(text, true) }
    var canSubmit: Bool { false }
    func submit() {}
}

@MainActor
private final class ConversationSink: Sink {
    let handler: @MainActor (String, Bool) -> Void
    let send: @MainActor () -> Void
    let continuousSend: (@MainActor (String) -> Void)?
    let continuous: Bool
    private var finalText = ""

    init(_ handler: @escaping @MainActor (String, Bool) -> Void, submit: @escaping @MainActor () -> Void) {
        self.handler = handler
        send = submit
        continuousSend = nil
        continuous = false
    }

    init(_ handler: @escaping @MainActor (String, Bool) -> Void,
         continuousSubmit: @escaping @MainActor (String) -> Void) {
        self.handler = handler
        send = {}
        continuousSend = continuousSubmit
        continuous = true
    }

    func show(_ text: String) { handler(text, false) }
    func finish(_ text: String) {
        finalText = text
        handler(text, true)
    }
    var canSubmit: Bool { true }
    var sendsOnSilence: Bool { true }
    func submit() {
        // Already on the main actor at a recognition checkpoint. An extra queue hop lets Stop/Hide land before this
        // callback and used to allow a stale utterance to start work afterward; Wanda also validates ownership.
        if let continuousSend { continuousSend(finalText) } else { send() }
    }
}

/// Types into a text view at the caret, replacing its own words as they're revised. If the person edits the text
/// meanwhile (or the chat switches under it), what was typed stays and the rest goes in at the new caret.
@MainActor
private final class TextViewSink: Sink {
    weak var textView: NSTextView?
    /// Where the dictated words start (UTF-16 offset).
    private var anchor: Int
    /// The text this sink last put at `anchor` (at first: the selection it replaces).
    private var placed: String
    /// Transcript text already written in at an earlier anchor.
    private var consumed = ""
    private var lastTranscript = ""

    init(_ textView: NSTextView) {
        self.textView = textView
        let selection = textView.selectedRange()
        anchor = selection.location
        placed = (textView.string as NSString).substring(with: selection)
    }

    var canSubmit: Bool { (textView as? ComposerTextView)?.onSubmit != nil }

    func show(_ transcript: String) {
        guard let textView else { return }
        var string = textView.string as NSString
        var range = NSRange(location: anchor, length: (placed as NSString).length)
        if range.upperBound > string.length || string.substring(with: range) != placed {
            // Edited underneath: keep what's there, carry on at the caret.
            consumed = lastTranscript
            anchor = min(textView.selectedRange().location, string.length)
            placed = ""
            string = textView.string as NSString
            range = NSRange(location: anchor, length: 0)
        }
        lastTranscript = transcript
        let words = DictationInsertion.remainder(of: transcript, after: consumed)
        let preceding = anchor > 0 ? string.substring(with: string.rangeOfComposedCharacterSequence(at: anchor - 1)).last : nil
        let text = DictationInsertion.spaced(words, after: preceding)
        guard text != placed else { return }
        guard textView.shouldChangeText(in: range, replacementString: text) else { return }
        textView.replaceCharacters(in: range, with: text)
        textView.didChangeText()
        placed = text
        let caret = NSRange(location: anchor + (text as NSString).length, length: 0)
        textView.setSelectedRange(caret)
        textView.scrollRangeToVisible(caret)
    }

    func finish(_ transcript: String) {
        if !transcript.isEmpty { show(transcript) }
        textView?.breakUndoCoalescing()
    }

    func submit() {
        guard let composer = textView as? ComposerTextView, let send = composer.onSubmit else { return }
        // On the next turn of the run loop, once the prompt's binding has the final words.
        DispatchQueue.main.async { send() }
    }
}

// MARK: - The microphone

/// The audio engine, on a queue of its own: starting it can take a moment (and longer with Bluetooth), and every
/// buffer is copied into the current recognition request and measured for the meter there, never on the main thread.
final class DictationAudio: @unchecked Sendable {
    struct Failure: Error { let message: String }

    private let queue = DispatchQueue(label: "vision.dictation.audio", qos: .userInitiated)
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var onLevel: (@Sendable (Float) -> Void)?
    private var onPCM: (@Sendable (Data) -> Void)?
    private var pcmFormat: AVAudioFormat?
    private var voiceProcessing = false
    private var conversationPlayback = false
    private var muted = false
    private var player: AVAudioPlayerNode?
    private var playbackID: UUID?
    private var playbackCompletion: (@Sendable () -> Void)?
    private var pcmPending = 0
    private var pcmFinal = false
    private var lastLevel: CFAbsoluteTime = 0

    /// Mute at the tap boundary: neither Apple Speech nor tinyASR receives any samples while muted.
    func setMuted(_ muted: Bool) {
        lock.withLock { self.muted = muted }
    }

    /// From now on, buffers go to `request`.
    func feed(_ request: SFSpeechAudioBufferRecognitionRequest) {
        lock.withLock { self.request = request }
    }

    /// Whether an engine is running (a configuration change is then ours to handle).
    var isRunning: Bool { lock.withLock { engine != nil } }

    /// Whether `object` (a configuration change's sender) is the engine running now.
    func owns(_ object: Any?) -> Bool {
        guard let object = object as AnyObject? else { return false }
        return lock.withLock { engine.map { $0 === object } ?? false }
    }

    func start(onLevel: @escaping @Sendable (Float) -> Void,
               onPCM: (@Sendable (Data) -> Void)? = nil,
               voiceProcessing: Bool = false,
               conversationPlayback: Bool = false) async throws {
        lock.withLock {
            self.onLevel = onLevel
            self.onPCM = onPCM
            self.muted = false // a new dictation session always begins unmuted
            self.voiceProcessing = voiceProcessing
            self.conversationPlayback = conversationPlayback
        }
        try await onQueue { try self.startEngine() }
    }

    func restart() async throws {
        try await onQueue {
            self.stopEngine()
            try self.startEngine()
        }
    }

    func stop() async {
        try? await onQueue { self.stopEngine() }
        lock.withLock {
            request = nil
            onLevel = nil
            onPCM = nil
            pcmFormat = nil
            voiceProcessing = false
            conversationPlayback = false
        }
    }

    func play(_ audio: Data, onFinished: @escaping @Sendable () -> Void) async throws {
        try await onQueue {
            guard let engine = self.engine, let player = self.player, engine.isRunning,
                  player.engine === engine else { throw CancellationError() }
            let url = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("vision-wanda-\(UUID().uuidString).wav")
            try audio.write(to: url, options: .atomic)
            do {
                let file = try AVAudioFile(forReading: url)
                engine.disconnectNodeOutput(player)
                engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
                guard self.isPlayable(player, on: engine, format: file.processingFormat) else {
                    try? FileManager.default.removeItem(at: url)
                    throw CancellationError()
                }
                let id = UUID()
                self.lock.withLock {
                    self.playbackID = id
                    self.playbackCompletion = onFinished
                }
                player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    try? FileManager.default.removeItem(at: url)
                    guard let self else { return }
                    let completion = self.lock.withLock { () -> (@Sendable () -> Void)? in
                        guard self.playbackID == id else { return nil }
                        self.playbackID = nil
                        let completion = self.playbackCompletion
                        self.playbackCompletion = nil
                        return completion
                    }
                    completion?()
                }
                player.play()
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }

    /// AVAudioPlayerNode.play() raises an Objective-C exception (not a Swift Error) when its graph connection is gone.
    /// Verify/repair that connection on the audio queue before any schedule/play call, and reject detached players.
    private func isPlayable(_ player: AVAudioPlayerNode, on engine: AVAudioEngine, format: AVAudioFormat) -> Bool {
        guard player.engine === engine, engine.isRunning else { return false }
        if engine.outputConnectionPoints(for: player, outputBus: 0).isEmpty {
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        return !engine.outputConnectionPoints(for: player, outputBus: 0).isEmpty
    }

    func startPCM() async throws {
        try await onQueue {
            guard let engine = self.engine, let player = self.player, engine.isRunning,
                  player.engine === engine else { throw CancellationError() }
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                             channels: 1, interleaved: false) else {
                throw Failure(message: "Pocket TTS's 24 kHz audio format is unavailable.")
            }
            player.stop()
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            guard self.isPlayable(player, on: engine, format: format) else { throw CancellationError() }
            let previous = self.lock.withLock { () -> (@Sendable () -> Void)? in
                let previous = self.playbackCompletion
                self.playbackID = UUID()
                self.playbackCompletion = nil
                self.pcmPending = 0
                self.pcmFinal = false
                return previous
            }
            previous?()
        }
    }

    func enqueuePCM(_ data: Data) {
        queue.async {
            guard data.count >= 2, data.count % 2 == 0, data.count <= 24_000 * 30 * 2 else { return }
            let (id, player, engine): (UUID?, AVAudioPlayerNode?, AVAudioEngine?) = self.lock.withLock {
                guard !self.pcmFinal else { return (nil, nil, nil) }
                return (self.playbackID, self.player, self.engine)
            }
            guard let id, let player, let engine else { return }
            let frames = data.count / 2
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000,
                                             channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let destination = buffer.int16ChannelData?[0],
                  self.isPlayable(player, on: engine, format: format) else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress { memcpy(destination, base, data.count) }
            }
            self.lock.withLock { self.pcmPending += 1 }
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.completePCMBuffer(id: id)
            }
            if !player.isPlaying { player.play() }
        }
    }

    func finishPCM() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                let finishNow = self.lock.withLock {
                    self.pcmFinal = true
                    return self.pcmPending == 0
                }
                if finishNow {
                    self.finishPlayback(id: self.playbackID)
                    continuation.resume()
                } else {
                    self.lock.withLock { self.playbackCompletion = { continuation.resume() } }
                }
            }
        }
    }

    private func completePCMBuffer(id: UUID) {
        let shouldFinish = lock.withLock {
            guard playbackID == id else { return false }
            pcmPending = max(0, pcmPending - 1)
            return pcmFinal && pcmPending == 0
        }
        if shouldFinish { finishPlayback(id: id) }
    }

    private func finishPlayback(id: UUID?) {
        let completion = lock.withLock { () -> (@Sendable () -> Void)? in
            guard playbackID == id else { return nil }
            playbackID = nil
            let completion = playbackCompletion
            playbackCompletion = nil
            pcmPending = 0
            pcmFinal = false
            return completion
        }
        completion?()
    }

    func stopPlayback() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.player?.stop()
                let completion = self.lock.withLock { () -> (@Sendable () -> Void)? in
                    self.playbackID = nil
                    let completion = self.playbackCompletion
                    self.playbackCompletion = nil
                    self.pcmPending = 0
                    self.pcmFinal = false
                    return completion
                }
                completion?()
                continuation.resume()
            }
        }
    }

    private func onQueue(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try work()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func startEngine() throws {
        // Never two engines on the microphone at once.
        stopEngine()
        guard AVCaptureDevice.default(for: .audio) != nil else {
            throw Failure(message: "No microphone found. Connect one, or pick an input in System Settings ▸ Sound.")
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let wantsVoiceProcessing = lock.withLock { voiceProcessing }
        if wantsVoiceProcessing {
            do {
                // Input and output share this engine, so playback is the reference signal for macOS acoustic echo
                // cancellation. Enable before reading formats: voice processing can change the input format.
                try input.setVoiceProcessingEnabled(true)
                // The output side supplies the echo reference. Input-only voice processing can suppress the user's
                // voice and cannot cancel Pocket/Kitten playback correctly.
                try engine.outputNode.setVoiceProcessingEnabled(true)
            } catch {
                throw Failure(message: "Full-duplex voice processing couldn't start: \(error.localizedDescription)")
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw Failure(message: "The microphone isn't giving any sound. Check the input in System Settings ▸ Sound.")
        }
        let wantsPCM = lock.withLock { onPCM != nil }
        if wantsPCM {
            guard let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                channels: 1, interleaved: false) else {
                throw Failure(message: "This microphone's format can't be converted for tinyASR.")
            }
            lock.withLock { self.pcmFormat = pcmFormat }
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.take(buffer)
        }
        var player: AVAudioPlayerNode?
        if lock.withLock({ conversationPlayback }) {
            let node = AVAudioPlayerNode()
            engine.attach(node)
            player = node
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw Failure(message: "The microphone couldn't start: \(error.localizedDescription)")
        }
        lock.withLock {
            self.engine = engine
            self.player = player
        }
    }

    private func stopEngine() {
        let (engine, player, completion) = lock.withLock { () -> (AVAudioEngine?, AVAudioPlayerNode?, (@Sendable () -> Void)?) in
            defer {
                self.engine = nil
                self.player = nil
                self.playbackID = nil
                self.playbackCompletion = nil
                self.pcmPending = 0
                self.pcmFinal = false
            }
            return (self.engine, self.player, self.playbackCompletion)
        }
        player?.stop()
        completion?()
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let player { engine.detach(player) }
    }

    /// One buffer from the tap (the audio thread): into the request, and a level for the meter now and then.
    private func take(_ buffer: AVAudioPCMBuffer) {
        let (request, onLevel, onPCM, pcmFormat, muted) = lock.withLock {
            (self.request, self.onLevel, self.onPCM, self.pcmFormat, self.muted)
        }
        guard !muted else { return }
        request?.append(buffer)
        if let onPCM, let pcmFormat, buffer.frameLength > 0,
           let data = Self.convert(buffer, to: pcmFormat), !data.isEmpty {
            onPCM(data)
        }
        guard let onLevel, let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastLevel > 0.066 else { return }
        lastLevel = now
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count { sum += samples[index] * samples[index] }
        let rms = (sum / Float(count)).squareRoot()
        let decibels = 20 * log10(max(rms, 0.000_01))
        onLevel(min(max((decibels + 50) / 45, 0), 1))
    }

    /// Microphone float samples → 16 kHz mono float32 little-endian PCM. The output is capped below tinyASR's
    /// 30-second message limit; ordinary taps are about 20–100 ms. Downmix and linearly resample directly: AVAudioConverter
    /// is stateful and could emit only the first packet, then silence, when fed independent real-time tap buffers.
    static func convert(_ input: AVAudioPCMBuffer, to format: AVAudioFormat) -> Data? {
        let inputRate = input.format.sampleRate, outputRate = format.sampleRate
        let frames = Int(input.frameLength), channels = Int(input.format.channelCount)
        guard inputRate > 0, outputRate > 0, frames > 0, channels > 0,
              let channelData = input.floatChannelData else { return nil }
        let count = min(16_000 * 30, Int(ceil(Double(frames) * outputRate / inputRate)))
        guard count > 0 else { return nil }
        let interleaved = input.format.isInterleaved
        let ratio = inputRate / outputRate
        var output = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let position = Double(index) * ratio
            let left = min(Int(position), frames - 1)
            let right = min(left + 1, frames - 1)
            let fraction = Float(position - Double(left))
            var value: Float = 0
            for channel in 0..<channels {
                if interleaved {
                    let samples = channelData[0]
                    let a = samples[left * channels + channel]
                    let b = samples[right * channels + channel]
                    value += a + (b - a) * fraction
                } else {
                    let samples = channelData[channel]
                    value += samples[left] + (samples[right] - samples[left]) * fraction
                }
            }
            output[index] = value / Float(channels)
        }
        return output.withUnsafeBytes { Data($0) }
    }
}
