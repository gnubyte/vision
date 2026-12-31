import SwiftUI
import AppKit
@preconcurrency import Speech
import VisionHarnessCore

// MARK: - Voice input in the prompt

/// Above the prompt while voice input listens: a pulsing microphone, the level, how long it has listened, and Stop.
/// When listening couldn't start, the reason, with a way to the setting that fixes it. Nothing otherwise. It reads
/// the controller itself, so the meter's updates redraw this bar alone, not the chat.
struct DictationBar: View {
    @State private var dictation = DictationController.shared

    var body: some View {
        if dictation.isActive {
            listening
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let message = dictation.errorMessage {
            problem(message)
                .transition(.opacity)
        }
    }

    private var listening: some View {
        HStack(spacing: 8) {
            Image(systemName: "mic.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(dictation.phase == .finishing ? Color.secondary : Theme.errorTint))
                .symbolEffect(.pulse, options: .repeating, isActive: dictation.phase == .listening)
            LevelMeter(level: dictation.level)
            Text(status)
                .foregroundStyle(.secondary)
            if let started = dictation.startedAt {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    Text(Self.elapsed(context.date.timeIntervalSince(started)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Text(dictation.sendsByItself ? "sends when you stop · esc to stop" : "esc or ⇧⌘S to stop")
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Button {
                dictation.stop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
                    .labelStyle(.titleAndIcon)
            }
            .controlSize(.small)
            .disabled(dictation.phase == .finishing)
            .help("Stop listening (⇧⌘S or esc)")
        }
        .lineLimit(1)
        .statusStrip(tint: Theme.errorTint)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Listening")
    }

    private var status: String {
        switch dictation.phase {
        case .starting: "Starting…"
        case .finishing: "Finishing…"
        default: dictation.onDevice ? "Listening" : "Listening (Apple's servers)"
        }
    }

    private func problem(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "mic.slash")
                .foregroundStyle(Theme.errorTint)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let permission = dictation.errorPermission {
                Button("Open System Settings") { PermissionsCenter.openSettings(for: permission) }
                    .controlSize(.small)
            }
            Button {
                dictation.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss")
        }
        .statusStrip()
    }

    nonisolated static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Five bars that rise with the voice.
private struct LevelMeter: View {
    let level: Double

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                // The middle bars reach highest, so a voice looks like a voice.
                let shape = [0.55, 0.8, 1.0, 0.8, 0.55][index]
                Capsule()
                    .fill(Theme.errorTint.opacity(0.85))
                    .frame(width: 3, height: 3 + 11 * CGFloat(min(1, level * shape * 1.25)))
            }
        }
        .frame(height: 14)
        .animation(.easeOut(duration: 0.08), value: level)
        .accessibilityHidden(true)
    }
}

/// The microphone beside the prompt's + menu: starts or stops voice input (⇧⌘S).
struct DictationMicButton: View {
    @State private var dictation = DictationController.shared

    var body: some View {
        Button {
            dictation.togglePrompt()
        } label: {
            Image(systemName: dictation.isActive ? "mic.fill" : "mic")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(dictation.isActive ? AnyShapeStyle(Theme.errorTint) : AnyShapeStyle(.secondary))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(dictation.isActive ? "Stop listening (⇧⌘S)" : "Voice input: type by talking (⇧⌘S)")
        .accessibilityLabel(dictation.isActive ? "Stop voice input" : "Start voice input")
    }
}

// MARK: - Settings ▸ General ▸ Voice

struct VoiceSettingsSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage(DictationSettings.localeKey) private var locale = ""
    @AppStorage(DictationSettings.preferOnDeviceKey) private var preferOnDevice = true
    @AppStorage(DictationSettings.sendOnSilenceKey) private var sendOnSilence = false
    @AppStorage(DictationSettings.silenceSecondsKey) private var silenceSeconds = 2.0
    @AppStorage(DictationSettings.voiceSendKey) private var voiceSend = false
    @AppStorage(DictationSettings.engineKey) private var dictationEngine = DictationEngine.apple.rawValue
    @AppStorage(ReadAloudSettings.readRepliesKey) private var readReplies = false
    @AppStorage(ReadAloudSettings.rateKey) private var rate = 0.5
    @AppStorage(ReadAloudSettings.engineKey) private var engine = SpeechVoiceEngine.system.rawValue
    @AppStorage(ReadAloudSettings.neuTTSLanguageKey) private var neuLanguage = "en"
    /// The languages Speech recognizes, by name; loaded off the main thread when the section appears.
    @State private var languages: [(id: String, name: String)] = []
    @State private var onDeviceSupported: Bool?

    var body: some View {
        Section {
            Picker("Dictation", selection: $dictationEngine) {
                ForEach(DictationEngine.allCases, id: \.self) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            .pickerStyle(.segmented)
            if dictationEngine == DictationEngine.tinyASR.rawValue {
                LocalVoiceSetupView(engine: .tinyasr, language: locale)
            }
            Picker("Language", selection: $locale) {
                Text("System (\(DictationController.languageName(Locale.current)))").tag("")
                ForEach(languages, id: \.id) { language in
                    Text(language.name).tag(language.id)
                }
            }
            if dictationEngine == DictationEngine.apple.rawValue {
                Toggle(isOn: $preferOnDevice) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Recognize speech on this Mac when possible")
                        Text(onDeviceNote)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Label("Recognition stays on this Mac; no Apple Speech permission or network recognition is used.", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(isOn: $sendOnSilence) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send when I stop talking")
                    Text("After a pause, voice input stops and sends the prompt.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if sendOnSilence {
                Slider(value: $silenceSeconds, in: 1...5, step: 0.5) {
                    Text("Pause: \(silenceSeconds.formatted(.number.precision(.fractionLength(1)))) s")
                }
            }
            Toggle(isOn: $voiceSend) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Say “send it” to send")
                    Text("Ending with “send it” (or “send” after a full stop) sends the prompt without the command.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $readReplies) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Read replies aloud")
                    Text("Each reply in the chat on screen is spoken when its turn ends, without code blocks. ⌘. stops it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Slider(value: $rate, in: 0.35...0.65) {
                Text("Reading speed")
            } minimumValueLabel: {
                Image(systemName: "tortoise")
            } maximumValueLabel: {
                Image(systemName: "hare")
            }
            Picker("Voice", selection: $engine) {
                ForEach(SpeechVoiceEngine.allCases, id: \.self) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            .pickerStyle(.menu)
            if engine == SpeechVoiceEngine.elevenLabs.rawValue {
                ElevenLabsVoiceSettings()
            } else if engine == SpeechVoiceEngine.pocketTTS.rawValue {
                PocketVoicePicker()
                LocalVoiceSetupView(engine: .pocket, language: "en")
            } else if engine == SpeechVoiceEngine.kittenTTS.rawValue {
                LocalVoicePicker(engine: .kitten)
                LocalVoiceSetupView(engine: .kitten, language: "en")
            } else if engine == SpeechVoiceEngine.neuTTS.rawValue {
                LocalVoicePicker(engine: .neutts)
                NeuTTSTokenSettings()
                LocalVoiceSetupView(engine: .neutts, language: neuLanguage)
            }
            Section {
                TextField("Wake phrases", text: Binding(get: { model.config.wandaWakePhrases }, set: { model.wanda.setWakePhrases($0) }), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
                Text("Separate phrases with commas, e.g. “hey wanda, jarvis, computer”. Matching ignores punctuation.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Require a wake phrase before every request", isOn: Binding(get: { model.config.wandaWakeRequired }, set: { model.config.wandaWakeRequired = $0 }))
                Text("When off, ordinary speech works too; a recognized phrase is removed from the request. “Stop Wanda” always interrupts.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Speak occasional progress updates while Wanda works", isOn: Binding(get: { model.config.wandaSpeakProgress }, set: { model.config.wandaSpeakProgress = $0 }))
                HStack {
                    Text("Hold to talk")
                    Spacer()
                    WandaShortcutField(value: model.config.wandaHoldToTalk) { shortcut in
                        guard shortcut != model.config.wandaMuteShortcut, shortcut.isValid else { return }
                        model.config.wandaHoldToTalk = shortcut
                        model.wanda.configureShortcuts()
                    }
                    .frame(width: 180, height: 25)
                }
                Text("Default \(WandaInput.Shortcut.defaultHoldToTalk.display): hold while speaking and release to send. The on-screen Hold to Talk button also works.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("Mute microphone")
                    Spacer()
                    WandaShortcutField(value: model.config.wandaMuteShortcut) { shortcut in
                        guard shortcut != model.config.wandaHoldToTalk, shortcut.isValid else { return }
                        model.config.wandaMuteShortcut = shortcut
                        model.wanda.configureShortcuts()
                    }
                    .frame(width: 180, height: 25)
                }
                Text("Mute drops microphone audio without ending the conversation or stopping Wanda’s work. Unmute to keep talking.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Wanda conversation")
            }
            .id("wanda-conversation-settings")
        } header: {
            Text("Voice")
        } footer: {
            Text("⇧⌘S (Edit ▸ Start Voice Input) or the microphone beside the prompt types what you say at the caret; ⇧⌘S again or esc stops. The speaker under a reply reads it aloud.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: locale) {
            let chosen = locale
            let loaded = await Task.detached(priority: .utility) { () -> ([(id: String, name: String)], Bool?) in
                let names = SFSpeechRecognizer.supportedLocales()
                    .map { (id: $0.identifier, name: Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier) }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                let locale = chosen.isEmpty ? Locale.current : Locale(identifier: chosen)
                return (names, SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition)
            }.value
            languages = loaded.0
            onDeviceSupported = loaded.1
        }
    }

    private var onDeviceNote: String {
        switch onDeviceSupported {
        case true?: "This language works on this Mac: what you say doesn't leave it."
        case false?: "This language is recognized by Apple's servers, so voice input needs a network connection."
        case nil: "Otherwise Apple's servers recognize it."
        }
    }
}

// MARK: - Built-in local voices

private struct PocketVoicePicker: View {
    @AppStorage(ReadAloudSettings.pocketVoiceKey) private var voice = PocketVoiceOption.butler.id

    var body: some View {
        let selected = PocketVoiceOption.option(id: voice) ?? .butler
        Picker("Streaming voice", selection: $voice) {
            ForEach(PocketVoiceOption.all) { option in Text(option.label).tag(option.id) }
        }
        Text(selected.summary + " " + selected.license + ".")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct LocalVoicePicker: View {
    let engine: LocalVoiceEngine
    @AppStorage private var voice: String
    @AppStorage(ReadAloudSettings.neuTTSLanguageKey) private var neuLanguage = "en"

    init(engine: LocalVoiceEngine) {
        self.engine = engine
        _voice = AppStorage(wrappedValue: engine == .kitten ? "Leo" : "arthur",
                            engine == .kitten ? ReadAloudSettings.kittenVoiceKey : ReadAloudSettings.neuTTSVoiceKey)
    }

    var body: some View {
        let options = LocalSpeechVoice.options(for: engine)
        Picker("Local voice", selection: $voice) {
            ForEach(options) { option in Text(option.label).tag(option.id) }
        }
        .onChange(of: voice) { _, value in
            if engine == .neutts, let selected = options.first(where: { $0.id == value }) {
                neuLanguage = selected.language
            }
        }
    }
}

private struct NeuTTSTokenSettings: View {
    @State private var draft = ""
    @State private var saved = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("NeuTTS Mini’s model download is account-gated. Accept its terms once; setup uses a Hugging Face READ token. The token is stored in the Keychain, and inference never receives it.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("Open NeuTTS Mini terms", destination: URL(string: "https://huggingface.co/neuphonic/neutts-mini-1")!)
                .font(.caption)
            HStack {
                SecureField(saved ? "Replace saved read token" : "hf_…", text: $draft)
                    .textFieldStyle(.roundedBorder)
                Button("Save") {
                    if let problem = LocalVoiceSecrets.tokenProblem(draft) {
                        message = problem
                    } else {
                        LocalVoiceSecrets.setToken(draft, store: AppSecrets.keychain)
                        draft = ""
                        saved = true
                        message = "Saved in the Keychain."
                    }
                }
                .disabled(draft.isEmpty)
            }
            if saved {
                Button("Remove Saved Token") {
                    LocalVoiceSecrets.setToken(nil, store: AppSecrets.keychain)
                    saved = false
                    message = "Removed. Existing model files still work offline."
                }
                .font(.caption)
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { saved = LocalVoiceSecrets.token(store: AppSecrets.keychain) != nil }
    }
}

private struct LocalVoiceSetupView: View {
    let engine: LocalVoiceEngine
    let language: String
    @State private var manager = LocalVoiceManager.shared

    var body: some View {
        let state = manager.state(for: engine)
        VStack(alignment: .leading, spacing: 6) {
            Label(state.ready ? "\(engine.label) is ready" : "\(engine.label) needs setup",
                  systemImage: state.ready ? "checkmark.circle.fill" : "arrow.down.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(state.ready ? Theme.successTint : .secondary)
            Text(engine.summary).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(state.detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if state.installing {
                    Button("Stop Setup") { manager.cancelSetup() }
                    ProgressView().controlSize(.small)
                } else {
                    Button(state.ready ? "Check / Repair Setup" : "Run Setup") {
                        manager.setup(engine, language: language.isEmpty ? Locale.current.identifier : language)
                    }
                    .disabled(manager.isInstalling)
                    Button("Check Again") { Task { await manager.refresh(engine, language: language) } }
                        .disabled(state.checking || manager.isInstalling)
                }
                if engine == .tinyasr {
                    Button(DictationController.shared.isActive ? "Stop Dictation" : "Test Dictation") {
                        DictationController.shared.toggle()
                    }
                    .disabled(!state.ready && !DictationController.shared.isActive)
                } else {
                    Button("Test Voice") { SpeechReader.shared.speak("Hello. \(engine.label) is running locally on this Mac.") }
                        .disabled(!state.ready || manager.isInstalling)
                }
                Button("Files") { manager.revealFiles() }.buttonStyle(.plain).foregroundStyle(.tint)
            }
            .font(.caption)
            if state.checking { ProgressView().controlSize(.small) }
            if !state.log.isEmpty {
                DisclosureGroup("Setup log") {
                    Text(state.log.suffix(12).joined(separator: "\n"))
                        .font(Theme.mono(9)).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
        .task(id: language) { await manager.refresh(engine, language: language.isEmpty ? Locale.current.identifier : language) }
    }
}

// MARK: - Edit menu

/// Edit ▸ Start Voice Input (⇧⌘S) and Stop Speaking. (macOS adds its own Start Dictation… to the Edit menu; this
/// is Vision's, which types into the prompt and can send it.)
struct VoiceMenuItems: View {
    let model: AppModel
    @State private var dictation = DictationController.shared
    @State private var reader = SpeechReader.shared

    var body: some View {
        Divider()
        Button(dictation.isActive ? "Stop Voice Input" : model.mode == .wanda ? "Start Talking to Wanda" : "Start Voice Input") {
            if model.mode == .wanda { model.wanda.toggleHandsFree() } else { dictation.toggle() }
        }
            .keyboardShortcut("s", modifiers: [.command, .shift])
        Button("Mute / Unmute Wanda Microphone") { model.wanda.toggleMute() }
        Button("Stop Speaking") { reader.stop() }
            .disabled(!reader.isSpeaking)
    }
}
