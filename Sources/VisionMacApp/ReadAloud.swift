import SwiftUI
import AppKit
import QuartzCore
@preconcurrency import AVFoundation
import VisionHarnessCore

// MARK: - Reading replies aloud
//
// The speaker under a reply (or its right-click Read Aloud) speaks it with the system voice; "Read replies aloud"
// (Settings ▸ General ▸ Voice) speaks each reply in the chat you're looking at when its turn ends. Markdown is
// turned into plain sentences first (`SpeechText`): code blocks become "code block", links their words. Speech
// stops when you send a prompt, start voice input, press ⌘. or click the speaker again.
//
// With an ElevenLabs key saved (Settings ▸ Integrations), the voice can be an ElevenLabs one instead: the text goes to
// ElevenLabs off the main thread and the MP3 that comes back plays through AVAudioPlayer. Stopping cancels a request
// still on its way. When the request fails, the system voice reads the reply instead and a notice says why.

/// Which voice reads replies.
enum SpeechVoiceEngine: String, CaseIterable, Sendable {
    case system
    case elevenLabs = "elevenlabs"
    case neuTTS = "neutts"
    case kittenTTS = "kittentts"
    case pocketTTS = "pockettts"

    var label: String {
        switch self {
        case .system: "System"
        case .elevenLabs: "ElevenLabs"
        case .neuTTS: "NeuTTS"
        case .kittenTTS: "KittenTTS"
        case .pocketTTS: "Pocket TTS"
        }
    }

    var localEngine: LocalVoiceEngine? {
        switch self {
        case .neuTTS: .neutts
        case .kittenTTS: .kitten
        case .system, .elevenLabs, .pocketTTS: nil
        }
    }

    var isLocalNeural: Bool { localEngine != nil || self == .pocketTTS }
}

enum ReadAloudSettings {
    static let readRepliesKey = "Vision.speech.readReplies"
    static let rateKey = "Vision.speech.rate"
    static let engineKey = "Vision.speech.engine"
    static let elevenLabsVoiceKey = "Vision.speech.elevenlabs.voice"
    static let elevenLabsVoiceNameKey = "Vision.speech.elevenlabs.voiceName"
    static let elevenLabsModelKey = "Vision.speech.elevenlabs.model"
    static let neuTTSVoiceKey = "Vision.speech.neutts.voice"
    static let neuTTSLanguageKey = "Vision.speech.neutts.language"
    static let kittenVoiceKey = "Vision.speech.kitten.voice"
    static let pocketVoiceKey = "Vision.speech.pocket.voice"
    /// The account's voices as last listed (names and ids only, nothing secret), so the picker has them at once.
    static let elevenLabsVoicesKey = "Vision.speech.elevenlabs.voices"

    static var engine: SpeechVoiceEngine { engine(in: .standard) }

    static func engine(in defaults: UserDefaults) -> SpeechVoiceEngine {
        SpeechVoiceEngine(rawValue: defaults.string(forKey: engineKey) ?? "") ?? .system
    }

    static func localVoice(for engine: LocalVoiceEngine, in defaults: UserDefaults = .standard) -> String {
        switch engine {
        case .neutts:
            let chosen = defaults.string(forKey: neuTTSVoiceKey) ?? "arthur"
            return LocalSpeechVoice.neuTTS.contains(where: { $0.id == chosen }) ? chosen : "arthur"
        case .kitten:
            let chosen = defaults.string(forKey: kittenVoiceKey) ?? "Leo"
            return LocalSpeechVoice.kitten.contains(where: { $0.id == chosen }) ? chosen : "Leo"
        case .pocket, .tinyasr: return ""
        }
    }

    static func pocketVoice(in defaults: UserDefaults = .standard) -> PocketVoiceOption {
        PocketVoiceOption.option(id: defaults.string(forKey: pocketVoiceKey) ?? "") ?? .butler
    }

    static func neuTTSLanguage(in defaults: UserDefaults = .standard) -> String {
        let language = defaults.string(forKey: neuTTSLanguageKey) ?? "en"
        return ["en", "de", "es", "fr", "it", "ko", "pt", "zh"].contains(language) ? language : "en"
    }

    /// The ElevenLabs voice and model chosen for Read Aloud; the speech tool uses them when a call names none.
    static var speechDefaults: SpeechDefaults {
        let defaults = UserDefaults.standard
        func value(_ key: String) -> String? {
            let text = defaults.string(forKey: key) ?? ""
            return text.isEmpty ? nil : text
        }
        return SpeechDefaults(voiceID: value(elevenLabsVoiceKey), voiceName: value(elevenLabsVoiceNameKey),
                              model: value(elevenLabsModelKey))
    }

    static var cachedVoices: [ElevenLabsVoice] {
        get {
            guard let data = UserDefaults.standard.data(forKey: elevenLabsVoicesKey) else { return [] }
            return (try? JSONDecoder().decode([ElevenLabsVoice].self, from: data)) ?? []
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: elevenLabsVoicesKey)
        }
    }

    static var readReplies: Bool { UserDefaults.standard.bool(forKey: readRepliesKey) }
    /// 0.5 is the system's normal pace (AVSpeechUtteranceDefaultSpeechRate).
    static var rate: Float {
        let value = UserDefaults.standard.double(forKey: rateKey)
        return value > 0 ? Float(min(max(value, 0.3), 0.7)) : AVSpeechUtteranceDefaultSpeechRate
    }
}

@MainActor
@Observable
final class SpeechReader {
    static let shared = SpeechReader()

    /// What is being read (the reply's markdown), nil when quiet.
    private(set) var speaking: String?
    /// Plain text used by Wanda's residual-echo filter while full-duplex recognition stays active.
    private(set) var spokenText: String?
    /// Every naturally completed player utterance remains available through the late-ASR checkpoint window.
    @ObservationIgnored private var recentSpokenText: String?
    @ObservationIgnored private var recentSpokenEndedAt: Date?
    /// True only after AVAudioPlayer has actually started. Synthesis time is not audible playback and must neither
    /// arm echo suppression nor let an ambient ASR partial cancel a reply before its reference exists.
    private(set) var isPlaybackAudible = false
    private(set) var lastSynthesisFirstAudioMilliseconds: Double?

    var isSpeaking: Bool { speaking != nil }
    var recentSpeechForEchoTail: (text: String, endedAt: Date)? {
        guard let recentSpokenText, let recentSpokenEndedAt else { return nil }
        return (recentSpokenText, recentSpokenEndedAt)
    }

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private let delegate = Delegate()
    /// The utterance being spoken. The synthesizer reports an utterance's end (or its cancelling) later, after the
    /// next one may have started; only the current one's end means quiet.
    @ObservationIgnored private var current: ObjectIdentifier?
    /// Chats whose turn the person stopped, and when: the reply cut short isn't read out when the turn ends (soon after).
    @ObservationIgnored private var hushed: [String: Date] = [:]

    // ElevenLabs.
    /// Where the ElevenLabs key is read from (off the main thread, when a reply is read).
    @ObservationIgnored var keys = IntegrationKeys(store: AppSecrets.keychain)
    /// Says why the system voice took over (the app's banner).
    @ObservationIgnored var onNotice: (@MainActor (String) -> Void)?
    /// Session-scoped Code-call ownership, kept separate from whichever dictation target happens to be active.
    @ObservationIgnored var chatVoiceActivity: @MainActor (String) -> Bool = SpeechReader.isChatVoiceActive

    private static func isChatVoiceActive(_ sessionID: String) -> Bool {
        ChatVoiceController.shared.isActive(for: sessionID)
    }
    /// The request on its way to ElevenLabs; cancelled by `stop()`.
    @ObservationIgnored private var fetching: Task<Data, any Error>?
    /// Which reading the request belongs to: a stop or a newer reading changes it, and the late audio is dropped.
    @ObservationIgnored private var reading: UUID?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private let playerDelegate = PlayerDelegate()
    @ObservationIgnored private var localClient: LocalTTSClient?
    @ObservationIgnored private var pocketClient: PocketVoiceClient?
    @ObservationIgnored private var localWork: Task<Void, Never>?

    private init() {
        synthesizer.delegate = delegate
        delegate.onDone = { [weak self] utterance in
            guard let self, self.current == utterance else { return }
            self.current = nil
            self.rememberRecentSpeechForEchoTail()
            self.speaking = nil
            self.spokenText = nil
            self.isPlaybackAudible = false
        }
        playerDelegate.onDone = { [weak self] finished in
            guard let self, let player = self.player, ObjectIdentifier(player) == finished else { return }
            WandaEchoAudio.shared.finishPlayback()
            self.player = nil
            self.isPlaybackAudible = false
            // A full-duplex reply may have several synthesized chunks. Finishing chunk N must not clear chunk N+1.
            guard self.localWork == nil else { return }
            self.rememberRecentSpeechForEchoTail()
            self.speaking = nil
            self.spokenText = nil
            self.reading = nil
        }
    }

    /// Read `markdown` aloud, replacing anything being read.
    func speak(_ markdown: String) {
        let text = SpeechText.plain(fromMarkdown: markdown)
        stop()
        guard !text.isEmpty, !DictationController.shared.blocksSpeech else { return }
        let engine = ReadAloudSettings.engine
        if DictationController.shared.isContinuousConversationActive, !engine.isLocalNeural {
            // A mid-session voice change must not bypass the full-duplex echo path with System/ElevenLabs playback.
            onNotice?("Wanda needs Pocket, KittenTTS or NeuTTS while continuous listening is on; no speech was played.")
            return
        }
        speaking = markdown
        spokenText = text
        switch engine {
        case .elevenLabs: speakWithElevenLabs(text)
        case .neuTTS, .kittenTTS: speakWithLocal(text)
        case .pocketTTS: speakWithPocket(text)
        case .system: speakWithSystemVoice(text)
        }
    }

    /// Synthesize in Vision's app-managed local runtime. Text crosses a private temporary file, not argv or logs;
    /// cancellation kills the process group. The resulting WAV plays through the same cancellable player as ElevenLabs.
    private func speakWithLocal(_ text: String) {
        guard let engine = ReadAloudSettings.engine.localEngine else { return }
        if DictationController.shared.isContinuousConversationActive {
            speakChunksWithLocal(text, engine: engine)
            return
        }
        let id = UUID()
        reading = id
        let root = LocalVoiceCommands.defaultRoot
        let voice = ReadAloudSettings.localVoice(for: engine)
        let language = ReadAloudSettings.neuTTSLanguage()
        let speed = min(2, max(0.5, Double(ReadAloudSettings.rate) / 0.5))
        let folder = root.appendingPathComponent("requests", isDirectory: true).appendingPathComponent(id.uuidString)
        let work = Task.detached(priority: .userInitiated) { () throws -> Data in
            if let problem = LocalVoiceCommands.validateTTS(engine: engine, text: text, voice: voice, speed: speed) {
                throw LocalVoiceError(problem)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let input = folder.appendingPathComponent("speech.txt")
            let output = folder.appendingPathComponent("speech.wav")
            try text.write(to: input, atomically: true, encoding: .utf8)
            let command = LocalVoiceCommands.tts(root: root, engine: engine, textFile: input, output: output,
                                                 voice: voice, language: language, speed: speed)
            _ = try await LocalVoiceProcess.run(command)
            return try Data(contentsOf: output, options: [.mappedIfSafe])
        }
        fetching = work
        Task { [weak self] in
            let outcome: Result<Data, any Error>
            do { outcome = .success(try await work.value) } catch { outcome = .failure(error) }
            guard let self, self.reading == id else { return }
            self.fetching = nil
            switch outcome {
            case .success(let audio): self.play(audio, orRead: text, source: engine.label, applyRate: false)
            case .failure(let error):
                if error is CancellationError { return }
                self.fallBack(text, because: "\(engine.label): \(error.localizedDescription). Run setup in Settings ▸ General ▸ Voice if needed.")
            }
        }
    }

    /// Full-duplex Wanda: keep one warm helper, synthesize short chunks concurrently, and play each through the
    /// independent AVAudioPlayer while raw ASR stays open. Playback of chunk N overlaps synthesis of chunk N+1.
    private func speakChunksWithLocal(_ text: String, engine: LocalVoiceEngine) {
        let id = UUID()
        reading = id
        let root = LocalVoiceCommands.defaultRoot
        let voice = ReadAloudSettings.localVoice(for: engine)
        let language = ReadAloudSettings.neuTTSLanguage()
        let speed = min(2, max(0.5, Double(ReadAloudSettings.rate) / 0.5))
        if localClient == nil {
            localClient = LocalTTSClient(command: LocalVoiceCommands.ttsService(root: root, engine: engine, language: language))
        }
        guard let client = localClient else { return }
        let chunks = WandaConversation.speechChunks(text)
        localWork = Task { @MainActor [weak self] in
            do {
                // The helper serializes model inference, while these requests are all queued up front.
                let work = chunks.map { chunk in
                    Task { @MainActor in
                        try await client.synthesize(text: chunk, voice: voice, language: language, speed: speed)
                    }
                }
                for item in work {
                    try Task.checkCancellation()
                    let url = try await item.value
                    let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                    try? FileManager.default.removeItem(at: url)
                    guard let self, self.reading == id else { return }
                    self.play(data, orRead: text, source: engine.label, applyRate: false)
                    // Chunks are sequential in the speaker, not merely in synthesis. Keep spokenText and the acoustic
                    // reference alive until the final player delegate callback, then finish this reading.
                    await self.waitForPlayback(reading: id)
                    guard self.reading == id else { return }
                }
                guard let self, self.reading == id else { return }
                self.localWork = nil
                self.rememberRecentSpeechForEchoTail()
                self.speaking = nil
                self.spokenText = nil
                self.reading = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.reading == id else { return }
                self.localWork = nil
                self.fallBack(text, because: "\(engine.label): \(error.localizedDescription). Run setup in Settings ▸ General ▸ Voice if needed.")
            }
        }
    }

    private func speakWithPocket(_ text: String) {
        let id = UUID()
        reading = id
        let voice = ReadAloudSettings.pocketVoice()
        if pocketClient == nil {
            do { pocketClient = try PocketVoiceClient(voice: voice) }
            catch {
                fallBack(text, because: error.localizedDescription)
                return
            }
        }
        guard let client = pocketClient else { return }
        // AVAudioPlayer is independent of the microphone engine: starting it cannot throw AVFAudio's uncatchable
        // disconnected-player-node exception. Raw ASR and the current/recent-speech guards handle full-duplex echo.
        localWork = Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                let result = try await client.speak(text, voice: voice)
                defer { try? FileManager.default.removeItem(at: result.output) }
                try Task.checkCancellation()
                guard self.reading == id else { return }
                let data = try Data(contentsOf: result.output, options: [.mappedIfSafe])
                self.lastSynthesisFirstAudioMilliseconds = result.firstAudioMs
                self.localWork = nil
                self.play(data, orRead: text, source: "Pocket TTS", applyRate: false)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.reading == id else { return }
                self.localWork = nil
                self.fallBack(text, because: "Pocket TTS: \(error.localizedDescription). Run its setup in Voice settings if needed.")
            }
        }
    }

    private func speakWithSystemVoice(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = ReadAloudSettings.rate
        current = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    /// Ask ElevenLabs for the audio off the main thread, then play it — unless reading stopped meanwhile.
    private func speakWithElevenLabs(_ text: String) {
        let id = UUID()
        reading = id
        let keys = keys, chosen = ReadAloudSettings.speechDefaults
        let work = Task.detached(priority: .userInitiated) { () throws -> Data in
            guard let key = keys.key(for: .elevenLabs) else {
                throw IntegrationError("No ElevenLabs key is saved (Settings ▸ Integrations).")
            }
            return try await ElevenLabsClient(key: key).speech(text: text, voiceID: chosen.voiceID, model: chosen.model)
        }
        fetching = work
        Task { [weak self] in
            let outcome: Result<Data, any Error>
            do { outcome = .success(try await work.value) } catch { outcome = .failure(error) }
            guard let self, self.reading == id else { return }
            self.fetching = nil
            switch outcome {
            case .success(let audio):
                self.play(audio, orRead: text)
            case .failure(let error):
                if error is CancellationError { return }
                self.fallBack(text, because: error.localizedDescription)
            }
        }
    }

    /// A player delegate clears `player` at the real end of sound. Polling on the main actor yields to SwiftUI and
    /// stop/delegate callbacks; it never blocks the UI or assumes synthesis completion means playback completion.
    private func waitForPlayback(reading id: UUID) async {
        while reading == id, player != nil, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func play(_ audio: Data, orRead text: String, source: String = "ElevenLabs", applyRate: Bool = true) {
        do {
            isPlaybackAudible = false
            self.player?.stop()
            WandaEchoAudio.shared.finishPlayback()
            let player = try AVAudioPlayer(data: audio)
            player.delegate = playerDelegate
            player.enableRate = true
            // The system voice's pace setting, as a playback speed around normal (0.5 is normal).
            // Local engines receive the pace during synthesis; applying it to the WAV too would square the speedup.
            player.rate = applyRate ? Float(min(max(Double(ReadAloudSettings.rate) / 0.5, 0.7), 1.3)) : 1
            self.player = player
            guard player.play() else { throw IntegrationError("the audio wouldn't play") }
            // This is the actual speaker timeline, not a synthesis callback. Only the continuous tinyASR queue
            // consumes playback references, so local WAVs can always register without gating on a transient UI state.
            let startedAt = CACurrentMediaTime() - player.currentTime
            WandaEchoAudio.shared.registerPlayback(wav: audio, startedAt: startedAt)
            isPlaybackAudible = true
        } catch {
            player = nil
            fallBack(text, because: "\(source) audio couldn't be played (\(error.localizedDescription))")
        }
    }

    /// The ElevenLabs voice didn't work: say why, and read it with the system voice.
    private func fallBack(_ text: String, because reason: String) {
        if DictationController.shared.isContinuousConversationActive {
            // System speech cannot be routed through the microphone's shared engine. Stay quiet and keep
            // listening rather than letting an external player become Wanda's next imagined user request.
            onNotice?("Wanda couldn't speak the reply: \(reason)")
            speaking = nil
            spokenText = nil
            reading = nil
            current = nil
            DictationController.shared.stopConversationPlayback()
            return
        }
        onNotice?("Read Aloud used the system voice: \(reason)")
        guard speaking != nil else { return }
        speakWithSystemVoice(text)
    }

    /// Keep every naturally completed utterance available to late ASR checkpoints, including Voice settings' test and
    /// multi-chunk replies. Intentional Stop clears this so a cancelled sentence cannot become a request either.
    private func rememberRecentSpeechForEchoTail() {
        guard let text = spokenText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        recentSpokenText = text
        recentSpokenEndedAt = Date()
        DictationController.shared.flushCompletedSpeechEcho(ifEchoOf: text)
    }

    /// Read it, or stop if it's the one being read.
    func toggle(_ markdown: String) {
        if speaking == markdown { stop() } else { speak(markdown) }
    }

    func stop() {
        WandaEchoAudio.shared.finishPlayback()
        recentSpokenText = nil
        recentSpokenEndedAt = nil
        isPlaybackAudible = false
        guard speaking != nil || synthesizer.isSpeaking || player != nil || fetching != nil || localWork != nil else { return }
        speaking = nil
        spokenText = nil
        current = nil
        reading = nil
        fetching?.cancel()
        fetching = nil
        localWork?.cancel()
        localWork = nil
        localClient?.cancel()
        localClient = nil
        pocketClient?.cancel()
        DictationController.shared.stopConversationPlayback()
        player?.stop()
        player = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// The Stop button or ⌘.: quiet now, and don't read out the reply that stopping cuts short.
    func stop(hushing sessionID: String?) {
        stop()
        if let sessionID { hushed[sessionID] = .now }
    }

    /// The audible portion for a completed chat reply. A call explicitly opts its own chat into concise speech even
    /// when global Read Replies is off; an unrelated continuous dictation cannot opt another chat in.
    static func audibleReply(_ reply: String, sessionID: String, readReplies: Bool,
                             isCallActive: (String) -> Bool) -> String? {
        let inCall = isCallActive(sessionID)
        guard readReplies || inCall, !reply.isEmpty else { return nil }
        let audible = inCall ? WandaSpeech.spokenSummary(reply) : reply
        return audible.isEmpty ? nil : audible
    }

    /// A turn in the chat on screen ended: with "Read replies aloud" on, read its last answer.
    func turnEnded(in session: SessionVM) {
        let stoppedAt = hushed.removeValue(forKey: session.id)
        let inCall = chatVoiceActivity(session.id)
        guard stoppedAt.map({ $0.timeIntervalSinceNow < -30 }) ?? true,
              ReadAloudSettings.readReplies || inCall,
              let reply = session.entries.last(where: { $0.message != nil })?.message,
              reply.role == .assistant, !reply.text.isEmpty else { return }
        // A call is a conversation, not a screen-reader: keep the full text in chat and speak the sensible opening.
        guard let audible = Self.audibleReply(reply.text, sessionID: session.id,
                                              readReplies: ReadAloudSettings.readReplies,
                                              isCallActive: chatVoiceActivity) else { return }
        speak(audible)
    }

    /// The synthesizer's callbacks, which arrive on its own thread.
    private final class Delegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        var onDone: (@MainActor (ObjectIdentifier) -> Void)?

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            done(utterance)
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            done(utterance)
        }

        private func done(_ utterance: AVSpeechUtterance) {
            let onDone = onDone, id = ObjectIdentifier(utterance)
            Task { @MainActor in onDone?(id) }
        }
    }

    /// The audio player's callbacks.
    private final class PlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
        var onDone: (@MainActor (ObjectIdentifier) -> Void)?

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            done(player)
        }

        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
            done(player)
        }

        private func done(_ player: AVAudioPlayer) {
            let onDone = onDone, id = ObjectIdentifier(player)
            Task { @MainActor in onDone?(id) }
        }
    }

    /// Which chat a turn belongs to and whether it runs: a turn ends when this goes from running to not in the same
    /// chat (switching from a busy chat to a quiet one isn't a turn ending).
    struct Turn: Equatable {
        let session: String
        let running: Bool
    }
}

/// The speaker under a reply: reads it aloud, or stops.
struct ReadAloudButton: View {
    let text: String
    @State private var reader = SpeechReader.shared

    var body: some View {
        let speaking = reader.speaking == text
        Button {
            reader.toggle(text)
        } label: {
            Image(systemName: speaking ? "stop.circle.fill" : "speaker.wave.2")
                .font(.system(size: 10))
                .foregroundStyle(speaking ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.tertiary))
                .symbolEffect(.variableColor.iterative, isActive: speaking)
        }
        .buttonStyle(.plain)
        .help(speaking ? "Stop reading (⌘.)" : "Read aloud")
        .accessibilityLabel(speaking ? "Stop reading aloud" : "Read aloud")
    }
}
