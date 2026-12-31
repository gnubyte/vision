import SwiftUI
import AppKit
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
    var isConversationActive: Bool { isActive && target is ConversationSink }

    /// Opens a new chat for `.newChat`; installed by the app (it needs the AppModel).
    @ObservationIgnored var openNewChat: (@MainActor () -> Void)?

    // The running dictation.
    @ObservationIgnored private var target: Sink?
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
    @ObservationIgnored private var recentFailures: [Date] = []
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var escapeMonitor: Any?
    @ObservationIgnored private var configurationObserver: NSObjectProtocol?
    @ObservationIgnored private var sendPending = false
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
        errorMessage = nil
        errorPermission = nil
        phase = .starting
        attempt += 1
        let attempt = attempt
        // A reply being read aloud would be heard as speech.
        SpeechReader.shared.stop()
        Task { await begin(target, attempt: attempt) }
    }

    /// Stop listening. With `send`, the prompt goes once the last words are in (a composer target only).
    func stop(send: Bool = false) {
        guard phase == .starting || phase == .listening else { return }
        phase = .finishing
        sendPending = send
        Task { await finish() }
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
        generation = 0
        recentFailures = []
        sendsByItself = sink.canSubmit && (DictationSettings.sendOnSilence || DictationSettings.voiceSend || sink.sendsOnSilence)

        var local: LocalASRClient?
        if engine == .tinyASR {
            do {
                let language = DictationSettings.localeIdentifier.isEmpty ? DictationSettings.locale.identifier : DictationSettings.localeIdentifier
                let command = try LocalVoiceCommands.asr(root: LocalVoiceCommands.defaultRoot, language: language)
                let client = LocalASRClient(command: command, onText: { [weak self] text, final in
                    Task { @MainActor in self?.receivedLocal(text, final: final) }
                }, onError: { [weak self] message in
                    Task { @MainActor in self?.localFailed(message) }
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
                pcmHandler = { data in queue.async { local.push(data) } }
            }
            try await audio.start(onLevel: { [weak self] level in
                Task { @MainActor in self?.meter(level) }
            }, onPCM: pcmHandler)
        } catch {
            guard current else { return }
            target = nil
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
        level = 0
        startedAt = nil
        sendsByItself = false
        phase = .idle
        Task { await audio.stop() }
    }

    // MARK: Recognition tasks

    private func receivedLocal(_ text: String, final: Bool) {
        guard localASR != nil, phase == .listening || phase == .finishing else { return }
        let before = transcript.text
        // tinyASR sends the whole session transcript on every update, not a sequence of independent tasks.
        transcript.apply(text, generation: max(1, generation), isFinal: final)
        heard = transcript.text
        if heard != before {
            lastHeardAt = .now
            target?.show(heard)
        }
    }

    private func localFailed(_ message: String) {
        guard phase == .listening else { return }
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
        guard phase == .listening || phase == .finishing, tasks[number] != nil || text != nil else { return }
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

    private func meter(_ value: Float) {
        guard phase == .listening else { return }
        // Rise quickly, fall gently, so the meter reads as a voice rather than flicker.
        let target = Double(value)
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
        guard phase == .listening else { return }
        let quiet = Date().timeIntervalSince(lastHeardAt)
        let canSubmit = target?.canSubmit ?? false
        // "Send it" at the end, followed by a short pause: stop and send.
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
    func submit()
}

private extension Sink {
    var sendsOnSilence: Bool { false }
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
    init(_ handler: @escaping @MainActor (String, Bool) -> Void, submit: @escaping @MainActor () -> Void) {
        self.handler = handler
        send = submit
    }
    func show(_ text: String) { handler(text, false) }
    func finish(_ text: String) { handler(text, true) }
    var canSubmit: Bool { true }
    var sendsOnSilence: Bool { true }
    func submit() { DispatchQueue.main.async { self.send() } }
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
    private var converter: AVAudioConverter?
    private var pcmFormat: AVAudioFormat?
    private var lastLevel: CFAbsoluteTime = 0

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
               onPCM: (@Sendable (Data) -> Void)? = nil) async throws {
        lock.withLock {
            self.onLevel = onLevel
            self.onPCM = onPCM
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
            converter = nil
            pcmFormat = nil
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
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw Failure(message: "The microphone isn't giving any sound. Check the input in System Settings ▸ Sound.")
        }
        let wantsPCM = lock.withLock { onPCM != nil }
        if wantsPCM {
            guard let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: format, to: pcmFormat) else {
                throw Failure(message: "This microphone's format can't be converted for tinyASR.")
            }
            lock.withLock {
                self.pcmFormat = pcmFormat
                self.converter = converter
            }
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.take(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw Failure(message: "The microphone couldn't start: \(error.localizedDescription)")
        }
        lock.withLock { self.engine = engine }
    }

    private func stopEngine() {
        let engine = lock.withLock { () -> AVAudioEngine? in
            defer { self.engine = nil }
            return self.engine
        }
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// One buffer from the tap (the audio thread): into the request, and a level for the meter now and then.
    private func take(_ buffer: AVAudioPCMBuffer) {
        let (request, onLevel, onPCM, converter, pcmFormat) = lock.withLock {
            (self.request, self.onLevel, self.onPCM, self.converter, self.pcmFormat)
        }
        request?.append(buffer)
        if let onPCM, let converter, let pcmFormat, buffer.frameLength > 0,
           let data = Self.convert(buffer, using: converter, to: pcmFormat), !data.isEmpty {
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
    /// 30-second message limit; ordinary taps are about 20–100 ms.
    static func convert(_ input: AVAudioPCMBuffer, using converter: AVAudioConverter,
                        to format: AVAudioFormat) -> Data? {
        let ratio = format.sampleRate / input.format.sampleRate
        let capacity = min(16_000 * 30, AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 1_024)
        guard capacity > 0, let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in
            if supplied {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        guard conversionError == nil, status != .error, output.frameLength > 0,
              let samples = output.floatChannelData?[0] else { return nil }
        return Data(bytes: samples, count: Int(output.frameLength) * MemoryLayout<Float>.size)
    }
}
