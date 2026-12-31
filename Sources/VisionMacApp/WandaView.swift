import SwiftUI
import AppKit
import VisionHarnessCore

private struct WandaHoldButton: NSViewRepresentable {
    let active: Bool
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> WandaHoldNSButton {
        let button = WandaHoldNSButton()
        button.title = "Hold to Talk"
        button.bezelStyle = .rounded
        button.setButtonType(.pushOnPushOff)
        button.onChange = { pressed in Task { @MainActor in onChange(pressed) } }
        return button
    }

    func updateNSView(_ button: WandaHoldNSButton, context: Context) {
        button.onChange = { pressed in Task { @MainActor in onChange(pressed) } }
        button.isEmphasized = active
    }
}

final class WandaHoldNSButton: NSButton {
    var onChange: (Bool) -> Void = { _ in }
    private var tracking = false
    private var releaseMonitor: Any?
    private var resignObservers: [NSObjectProtocol] = []
    var isEmphasized = false {
        didSet { contentTintColor = isEmphasized ? .systemBlue : nil }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        setButtonType(.momentaryPushIn)
        target = nil // no default click action competes with the explicit hold lifecycle
        action = nil
    }

    override func mouseDown(with event: NSEvent) {
        guard !tracking else { return }
        tracking = true
        installReleaseMonitors()
        highlight(true)
        onChange(true)
    }

    override func mouseUp(with event: NSEvent) {
        cancelHold()
    }

    private func installReleaseMonitors() {
        guard releaseMonitor == nil else { return }
        releaseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            Task { @MainActor in self?.cancelHold() }
        }
        if let window {
            for name in [NSWindow.didResignKeyNotification, NSWindow.didResignMainNotification] {
                resignObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.cancelHold() }
                })
            }
        }
        resignObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                                        object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.cancelHold() }
        })
    }

    func cancelHold() {
        if let releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
        releaseMonitor = nil
        for observer in resignObservers { NotificationCenter.default.removeObserver(observer) }
        resignObservers.removeAll()
        guard tracking else { return }
        tracking = false
        highlight(false)
        onChange(false)
    }

    override func mouseExited(with event: NSEvent) {
        // Dragging off the button cancels the hold just as losing keyboard focus does.
        cancelHold()
        super.mouseExited(with: event)
    }
}

/// Wanda: a compact voice-first surface inspired by Open Skydive's Spotlight interaction, with Vision's native engine
/// and permission UI underneath. There is no Electron sidecar and no background screen or microphone capture.
struct WandaView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var expandedTools: Set<String> = []
    @State private var localVoice = LocalVoiceManager.shared
    @AppStorage(DictationSettings.engineKey) private var dictationEngine = DictationEngine.apple.rawValue
    @AppStorage(ReadAloudSettings.engineKey) private var speechEngine = SpeechVoiceEngine.system.rawValue
    @AppStorage(ReadAloudSettings.pocketVoiceKey) private var pocketVoice = PocketVoiceOption.default.id

    private var wanda: WandaController { model.wanda }
    private var dictation: DictationController { DictationController.shared }
    private var reader: SpeechReader { SpeechReader.shared }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            header
            Divider()
            status
            conversation
            if let gate = wanda.pendingGate {
                WandaGateCard(gate: gate) { wanda.answerGate(allow: $0) }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.thinMaterial)
            }
            composer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
        .onAppear { wanda.setVisible(true) }
        .task {
            await localVoice.refresh(.pocket, language: "en")
            await localVoice.refresh(.kitten, language: "en")
            await localVoice.refresh(.tinyasr, language: DictationSettings.localeIdentifier)
        }
        .onDisappear { wanda.setVisible(false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in wanda.setVisible(false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in wanda.setVisible(true) }
        .onChange(of: reader.isSpeaking) { was, isSpeaking in
            if was, !isSpeaking { wanda.speechDidStop() }
        }
        .onChange(of: dictation.phase) { was, phase in
            // Manual utterances and microphone route changes finish asynchronously. Resume only a clean end; an
            // authorization or recognizer error stays visible instead of causing a start/fail loop.
            if was != .idle, phase == .idle, dictation.errorMessage == nil, !reader.isSpeaking {
                wanda.scheduleListen()
            }
        }
        .onKeyPress(.escape) {
            wanda.interrupt()
            return .handled
        }
    }

    // MARK: Header and live state

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Theme.accent.opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 25))
                    .foregroundStyle(Theme.accent)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Wanda")
                    .font(.system(size: 17, weight: .semibold))
                Text("Talk naturally. See every action. Take back control instantly.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Picker("Computer control", selection: Binding(get: { wanda.controlMode }, set: { wanda.setControlMode($0) })) {
                ForEach(WandaControlMode.allCases, id: \.self) { mode in
                    Label(mode.label, systemImage: mode.icon).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help(wanda.controlMode.detail)
            Menu {
                Button("AI Models…") { model.settingsTab = .models; model.showSettings = true }
                Button("Voice & Local Models…") { model.settingsTab = .general; model.showSettings = true }
                Button("Computer & Voice Permissions…") { model.settingsTab = .computer; model.showSettings = true }
                Menu("Voice · \((PocketVoiceOption.option(id: pocketVoice) ?? .butler).label)") {
                    Picker("Pocket voice", selection: $pocketVoice) {
                        ForEach(PocketVoiceOption.all) { option in
                            Text(option.id == PocketVoiceOption.default.id ? "\(option.label) · Jarvis-style default" : option.label).tag(option.id)
                        }
                    }
                    Button("Use Pocket TTS + tinyASR") {
                        speechEngine = SpeechVoiceEngine.pocketTTS.rawValue
                        dictationEngine = DictationEngine.tinyASR.rawValue
                    }
                    Text("Original Butler preset, not a clone of Paul Bettany.")
                        .font(.caption)
                }
                if let recommendation = wanda.localSetup.currentRecommendation {
                    Button("Use Local Qwen · \(recommendation.nickname)") {
                        Task { await wanda.useRecommendedLocalModel() }
                    }
                    .disabled(wanda.localSetup.appliedRecommendation?.routeID == recommendation.routeID && model.config.wandaRoute == recommendation.routeID)
                } else {
                    Button("Find Best Local Model") { Task { await wanda.useRecommendedLocalModel() } }
                        .disabled(wanda.localSetup.isRefreshing)
                }
                Button("Prepare Local Voice Automatically") { Task { await wanda.prepareLocalVoices() } }
                    .disabled(wanda.localSetup.isPreparingVoices || localVoice.isInstalling)
                if localVoice.state(for: .pocket).ready && localVoice.state(for: .tinyasr).ready {
                    Button("Use Full-Duplex Local Voice (Butler + tinyASR)") {
                        dictationEngine = DictationEngine.tinyASR.rawValue
                        speechEngine = SpeechVoiceEngine.pocketTTS.rawValue
                    }
                    .disabled(dictationEngine == DictationEngine.tinyASR.rawValue && speechEngine == SpeechVoiceEngine.pocketTTS.rawValue)
                } else if localVoice.state(for: .kitten).ready && localVoice.state(for: .tinyasr).ready {
                    Button("Use Local Voice (KittenTTS + tinyASR)") {
                        dictationEngine = DictationEngine.tinyASR.rawValue
                        speechEngine = SpeechVoiceEngine.kittenTTS.rawValue
                    }
                    .disabled(dictationEngine == DictationEngine.tinyASR.rawValue && speechEngine == SpeechVoiceEngine.kittenTTS.rawValue)
                } else {
                    Button("Set Up Local Voice…") { model.settingsTab = .general; model.showSettings = true }
                }
                Divider()
                Toggle("Speak replies", isOn: Binding(get: { model.config.wandaReadReplies },
                                                       set: { model.config.wandaReadReplies = $0 }))
                Button("Clear Conversation", role: .destructive) { wanda.clearConversation() }
                    .disabled(!wanda.canClear)
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var status: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                WandaVoiceOrb(level: dictation.level,
                              active: dictation.isActive,
                              working: wanda.running,
                              speaking: reader.isSpeaking)
                VStack(alignment: .leading, spacing: 3) {
                    Text(wanda.statusLine)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Label(wanda.modelName, systemImage: "cpu")
                        Text("·")
                        Label(wanda.routeIsPrivate ? "Private route" : "Cloud route", systemImage: wanda.routeIsPrivate ? "lock.fill" : "cloud")
                        Text("·")
                        Label("\(DictationEngine(rawValue: dictationEngine)?.label ?? "Apple") ASR · \(SpeechVoiceEngine(rawValue: speechEngine)?.label ?? "System") TTS",
                              systemImage: "waveform")
                        Text("·")
                        Text(wanda.fullDuplex ? "Full duplex" : "Half duplex")
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 4) {
                    ContextGauge(used: wanda.contextUsed, limit: wanda.contextLimit,
                                 help: "Wanda uses \(wanda.contextSource). Auto-compaction starts at \(Int(Compaction.triggerFraction * 100))%; older screenshots roll off first.",
                                 compact: true)
                    Text(wanda.modelSupportsImages ? "Vision · \(wanda.imageLimit) image\(wanda.imageLimit == 1 ? "" : "s")/request" : "Text-only · accessibility fallback")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            if !wanda.routeIsPrivate {
                Label("Screen captures and task context go to \(wanda.routeName). Sensitive text is masked; pictures cannot be inspected for secrets.", systemImage: "eye.trianglebadge.exclamationmark")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.noticeTint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = dictation.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(error).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if dictation.errorPermission != nil {
                        Button("Open Permissions") { model.settingsTab = .computer; model.showSettings = true }
                    }
                    Button("Dismiss") { dictation.errorMessage = nil }
                }
                .font(.system(size: 10))
                .foregroundStyle(Theme.errorTint)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Theme.surface.opacity(0.65))
    }

    // MARK: Conversation

    @ViewBuilder
    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if wanda.entries.isEmpty {
                        emptyState
                    } else {
                        ForEach(wanda.entries.suffix(100)) { entry in
                            WandaEntryRow(entry: entry, expanded: expandedTools.contains(entry.id)) {
                                if expandedTools.contains(entry.id) { expandedTools.remove(entry.id) }
                                else { expandedTools.insert(entry.id) }
                            }
                            .id(entry.id)
                        }
                    }
                    Color.clear.frame(height: 1).id("wanda-bottom")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: 850)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: wanda.entries.count) {
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("wanda-bottom") }
            }
            .onChange(of: wanda.entries.last?.text) {
                proxy.scrollTo("wanda-bottom")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 30)
            Image(systemName: "waveform.badge.mic")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(Theme.accent)
            Text("What should Wanda do?")
                .font(.system(size: 20, weight: .semibold))
            Text("Try “Open Safari and go to my notifications”, “Compare these two windows”, or “Show me where to export this”.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 520)
            Label(wanda.controlMode.detail, systemImage: wanda.controlMode.icon)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560)
            Button(wanda.handsFree ? "Stop Listening" : "Start Talking", action: wanda.toggleHandsFree)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            WandaHoldButton(active: wanda.holdingToTalk) { pressed in
                wanda.setHoldToTalk(pressed)
            }
            .frame(width: 128, height: 26)
            .help("Press and hold the microphone, or use \(model.config.wandaHoldToTalk.display). Release to send.")
            Button(wanda.isMuted ? "Unmute Mic" : "Mute Mic") { wanda.toggleMute() }
                .keyboardShortcut(.init(model.config.wandaMuteShortcut.key.first ?? "m"),
                                  modifiers: model.config.wandaMuteShortcut.command ? [.command, .shift] : [])
                .help("Toggle microphone mute · \(model.config.wandaMuteShortcut.display)")
            Spacer(minLength: 30)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 8) {
            if !wanda.heard.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "quote.opening")
                        .foregroundStyle(Theme.accent)
                    Text(wanda.heard)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            }
            HStack(spacing: 10) {
                Button(action: wanda.toggleHandsFree) {
                    Image(systemName: wanda.handsFree || dictation.isActive ? "mic.fill" : "mic")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(wanda.handsFree || dictation.isActive ? Theme.errorTint : Theme.accent,
                                    in: Circle())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .help(wanda.handsFree ? "Stop hands-free listening" : "Start hands-free listening · pause to send")
                .accessibilityLabel(wanda.handsFree ? "Stop listening" : "Start listening")

                Button(action: wanda.toggleMute) {
                    Image(systemName: wanda.isMuted ? "mic.slash.fill" : "speaker.wave.1.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .foregroundStyle(wanda.isMuted ? Theme.errorTint : .secondary)
                }
                .buttonStyle(.plain)
                .help(wanda.isMuted ? "Unmute microphone · \(model.config.wandaMuteShortcut.display)" : "Mute microphone · \(model.config.wandaMuteShortcut.display)")
                .accessibilityLabel(wanda.isMuted ? "Unmute microphone" : "Mute microphone")

                TextField("Talk to Wanda, or type here…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairline))
                    .onSubmit(send)

                WandaHoldButton(active: wanda.holdingToTalk) { pressed in
                    wanda.setHoldToTalk(pressed)
                }
                .frame(width: 104, height: 26)
                .help("Hold to talk · release to send · \(model.config.wandaHoldToTalk.display)")

                if wanda.running || reader.isSpeaking {
                    Button(action: wanda.stopAll) {
                        Image(systemName: "stop.fill")
                            .frame(width: 34, height: 34)
                    }
                    .help("Stop work, speech and listening")
                    .accessibilityLabel("Stop Wanda")
                }
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary.opacity(0.4) : Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help(wanda.running ? "Interrupt and send this instead" : "Send")
                .accessibilityLabel("Send to Wanda")
            }
            HStack(spacing: 12) {
                Label("Esc interrupts", systemImage: "escape")
                Label("No capture while hidden", systemImage: "eye.slash")
                Spacer()
                Text(wanda.controlMode == .autoRun ? "Full access · Wanda can make mistakes" : "Wanda can make mistakes · approvals stay on")
            }
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        wanda.submit(text)
    }
}

// MARK: - Pieces

private struct WandaVoiceOrb: View {
    let level: Double
    let active: Bool
    let working: Bool
    let speaking: Bool

    var body: some View {
        let scale = active ? 1 + min(level, 1) * 0.22 : 1
        ZStack {
            Circle()
                .fill(color.opacity(0.12))
                .frame(width: 54, height: 54)
                .scaleEffect(scale)
            Circle()
                .strokeBorder(color.opacity(0.5), lineWidth: 1.5)
                .frame(width: 42, height: 42)
            Image(systemName: active ? "waveform" : speaking ? "speaker.wave.2.fill" : working ? "sparkles" : "mic")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(color)
                .symbolEffect(.pulse, options: .repeating, isActive: active || working || speaking)
        }
        .animation(.easeOut(duration: 0.1), value: level)
    }

    private var color: Color {
        if active { return Theme.errorTint }
        if speaking { return Theme.accent }
        if working { return Theme.noticeTint }
        return .secondary
    }
}

private struct WandaEntryRow: View {
    let entry: WandaEntry
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        switch entry.role {
        case .user:
            HStack {
                Spacer(minLength: 60)
                Text(entry.text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 13))
            }
        case .assistant:
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 2)
                Text(entry.text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 30)
            }
        case .tool:
            VStack(alignment: .leading, spacing: 6) {
                Button(action: toggle) {
                    HStack(spacing: 7) {
                        Image(systemName: entry.ok == false ? "xmark.circle" : entry.running ? "ellipsis.circle" : "checkmark.circle")
                            .foregroundStyle(entry.ok == false ? Theme.errorTint : Color.secondary)
                        Text(entry.name.map(Theme.toolLabel) ?? "Action")
                            .font(.system(size: 11, weight: .medium))
                        Text(entry.text)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if entry.detail?.isEmpty == false {
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .buttonStyle(.plain)
                if expanded, let detail = entry.detail {
                    ScrollView {
                        Text(detail)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 200)
                    .padding(9)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                }
                ForEach(Array(entry.images.enumerated()), id: \.offset) { _, data in
                    if let image = NSImage(data: data) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: 520, maxHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .padding(.leading, 12)
        case .compaction:
            DisclosureGroup {
                Text(entry.detail ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } label: {
                Label(entry.text, systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(10)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
        case .notice, .error:
            Label(entry.text, systemImage: entry.role == .error ? "exclamationmark.triangle.fill" : "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(entry.role == .error ? Theme.errorTint : Theme.noticeTint)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct WandaGateCard: View {
    let gate: WandaGate
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label("Wanda needs approval", systemImage: "exclamationmark.shield.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.noticeTint)
                Text(Theme.toolLabel(gate.name))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Deny") { answer(false) }
                    .keyboardShortcut(.escape, modifiers: [])
                Button("Allow Once") { answer(true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
            }
            ScrollView {
                Text(gate.detail)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
        }
        .padding(12)
        .background(Theme.noticeTint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.noticeTint.opacity(0.3)))
    }
}
