import SwiftUI
import AppKit
import VisionHarnessCore
import UniformTypeIdentifiers

/// Settings: model routes, permissions, editor and terminal, and the plugin
/// catalog. The wizard is the guided path; this is the direct one.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.settingsTab) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            ThemeSettings()
                .tabItem { Label("Themes", systemImage: "paintpalette") }
                .tag(SettingsTab.themes)
            ProviderSettings()
                .tabItem { Label("AI Models", systemImage: "cpu") }
                .tag(SettingsTab.models)
            SwapperSettings()
                .tabItem { Label("Model Servers", systemImage: "server.rack") }
                .tag(SettingsTab.spark)
            GuardianSettings()
                .tabItem { Label("Guardian", systemImage: "shield.lefthalf.filled") }
                .tag(SettingsTab.guardian)
            SkillsManagerView()
                .tabItem { Label("Skills", systemImage: "graduationcap") }
                .tag(SettingsTab.skills)
            PluginSettings()
                .tabItem { Label("Plugins", systemImage: "puzzlepiece.extension") }
                .tag(SettingsTab.plugins)
            IntegrationsSettings()
                .tabItem { Label("Integrations", systemImage: "key.horizontal") }
                .tag(SettingsTab.integrations)
            EditorSettings()
                .tabItem { Label("Editor", systemImage: "text.cursor") }
                .tag(SettingsTab.editor)
            ComputerSettings()
                .tabItem { Label("Computer", systemImage: "desktopcomputer") }
                .tag(SettingsTab.computer)
        }
        .frame(width: 860, height: 640)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

// MARK: - General

/// How many steps one turn may take: no cap unless the user wants one.
private struct TurnCapSetting: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Toggle(isOn: Binding(get: { model.config.turnStepCap != nil },
                             set: { model.config.turnStepCap = $0 ? AppConfig.suggestedTurnStepCap : nil })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Cap how long a turn can run")
                Text(model.config.turnStepCap == nil
                     ? "Off: a chat works until it's done, or you press Stop."
                     : "From the next message, the chat pauses there and “continue” carries on. The cap doesn't apply to a /goal or a queue task.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .help("A step is one reply from the model and the tools it asks for. A cap is worth having on a model you pay for by the token.")
        if let cap = model.config.turnStepCap {
            Stepper(value: Binding(get: { cap }, set: { model.config.turnStepCap = $0 }),
                    in: AppConfig.turnStepCapRange, step: 5) {
                HStack(spacing: 6) {
                    Text("Steps per turn")
                    TextField("Steps per turn", value: Binding(
                        get: { cap },
                        set: {
                            // (A number still being typed is committed as the field goes away: not after the cap
                            // was switched off.)
                            guard model.config.turnStepCap != nil else { return }
                            model.config.turnStepCap = min(max($0, AppConfig.turnStepCapRange.lowerBound),
                                                           AppConfig.turnStepCapRange.upperBound)
                        }),
                              format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                }
            }
        }
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var exporting = false
    @State private var importing: BackupImport.Contents?
    @State private var exportStatus: String?

    var body: some View {
        ScrollViewReader { proxy in
        Form {
            Section("Permissions (every chat, open ones included)") {
                ForEach(PermissionPreset.allCases, id: \.self) { preset in
                    // The whole row — circle, name and description — is the button.
                    Button {
                        model.transport.applyPreset(preset)
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: model.config.asPreset == preset
                                  ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(model.config.asPreset == preset ? preset.tint : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.label)
                                Text(preset.detail)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.config.asPreset == preset ? .isSelected : [])
                    .padding(.vertical, 2)
                }
            }

            VoiceSettingsSection()
                .id("vision-voice-settings")

            Section("Power") {
                Toggle(isOn: Binding(get: { model.config.keepComputerAwake },
                                     set: { model.transport.setKeepComputerAwake($0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep computer awake")
                        Text("While it's on, the Mac doesn't idle-sleep, whether or not an agent is working (Vision always stays up while agents work). Closing the lid still sleeps a Mac on battery. Also in the toolbar's cup and /awake.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle("Keep the display on too", isOn: Binding(get: { model.config.keepDisplayAwake },
                                                               set: { model.transport.setKeepComputerAwake(model.config.keepComputerAwake, display: $0) }))
                    .disabled(!model.config.keepComputerAwake)
            }
            Section("Usage limits") {
                Toggle(isOn: Binding(get: { model.config.waitOutUsageLimits }, set: { model.config.waitOutUsageLimits = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wait out usage limits and carry on")
                        Text("When a provider says its usage window is spent (HTTP 429 — Kimi Code's five-hour limit, for one), the chat waits until the window resets, with a countdown, and then picks up where it stopped by itself.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section("Knowledge packs") {
                Toggle(isOn: Binding(get: { model.config.knowledgeInChats }, set: { model.config.knowledgeInChats = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Use my knowledge packs in chats")
                        Text("Each message gets the confirmed facts from your packs that match it, so every model knows them now — before Periscope trains them in.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle("Add answers I mark right to the default pack",
                       isOn: Binding(get: { model.config.knowledgeFromAccepts }, set: { model.config.knowledgeFromAccepts = $0 }))
                TextField("Default pack", text: Binding(get: { model.config.knowledgeDefaultPack }, set: { model.config.knowledgeDefaultPack = $0 }))
                HStack {
                    TextField("Folder", text: Binding(get: { model.config.knowledgeFolder }, set: { model.config.knowledgeFolder = $0 }),
                              prompt: Text(KnowledgePacks.defaultRoots().first?.path ?? "~/KnowledgePacks"))
                    Button("Open…") { model.showKnowledge = true }
                }
                Text("Periscope reads the same folder. To let Periscope use one of your models here as its teacher, turn on the Local API server below: it serves every model you've set up, by name.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Periscope") {
                Toggle(isOn: Binding(get: { model.config.periscopeCapture }, set: { model.config.periscopeCapture = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Record open-model chats for Periscope")
                        Text("Each answer from an open model (the Spark, a local server, Qwen, Gemma, Llama, GLM, Kimi, DeepSeek…) is saved with the conversation it answered and the point you accepted or corrected it — your next message, a reply's right-click menu, or /periscope accept|reject. Periscope ▸ Strands turns these into weights. Hosted closed models are never recorded.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack {
                    TextField("Folder", text: Binding(get: { model.config.periscopeFolder }, set: { model.config.periscopeFolder = $0 }),
                              prompt: Text(PeriscopeCapture.defaultFolder.path))
                    Button("Show") {
                        let folder = model.transport.periscopeFolder
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(folder)
                    }
                }
            }
            Section("Chats") {
                Picker("Name chats", selection: Binding(
                    get: { model.config.chatNaming },
                    set: { model.config.chatNaming = $0 })) {
                    ForEach(ChatNamingMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Text(model.config.chatNaming.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("The naming request goes to the chat's own model, through the same sensitive-data shield as its turns, after the turn has finished. Rename… in the sidebar sets a title that stays; Rename with AI names the chat now and lets it keep up again.")
            }

            Section("How the agent answers") {
                Picker("Planning", selection: Binding(
                    get: { model.config.turnStyle },
                    set: { model.config.turnStyle = $0 })) {
                    ForEach(TurnStyle.allCases, id: \.self) { style in
                        Text(style.label).tag(style)
                    }
                }
                Text(model.config.turnStyle.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TurnCapSetting()
                Picker("Show the work after each iteration", selection: Binding(
                    get: { model.config.workPictures },
                    set: { model.config.workPictures = $0 })) {
                    ForEach(WorkPictures.allCases, id: \.self) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                Text(model.config.workPictures.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("After a message, and after each round of a /goal or a queue task, that changed something you can see. The pictures and videos are taken by the agent with the chat's own model. It uses only what the chat may do already; anything else is offered above the message box.")
                Stepper(value: Binding(
                    get: { model.config.maxImagesPerRequest },
                    set: { model.config.maxImagesPerRequest = $0 }), in: 1...32) {
                    Text("Pictures per request: \(model.config.maxImagesPerRequest)")
                }
                Text("The newest stay in view; older ones roll off and can be asked for again\(model.config.learnedImageLimits.isEmpty ? "." : " (\(model.config.learnedImageLimits.count) server limit\(model.config.learnedImageLimits.count == 1 ? "" : "s") learned).")")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("How many screenshots, attached pictures and PDF pages travel with one request. The newest stay in view; older ones roll off to disk and the model can ask for one again. A server that takes fewer says so once and Vision remembers it for that model.")
                if !model.config.learnedImageLimits.isEmpty {
                    Button("Forget learned picture limits") { model.config.learnedImageLimits = [:] }
                }
            }

            Section("Harness") {
                Toggle(isOn: Binding(
                    get: { model.config.browserToolsEnabled },
                    set: { model.config.browserToolsEnabled = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let the agent use my browser")
                        Text("Drives your own Ludworks Browser; acting on a page asks once per site.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help("The browser_* tools. The agent drives your own Ludworks Browser — its own tabs, your signed-in sites. Acting on a page asks once per site (plan mode asks every time). Needs Ludworks Browser with AI agent access on: \(LudworksBrowser.accessHint).")
                Toggle(isOn: Binding(
                    get: { model.config.daemonMode },
                    set: { model.config.daemonMode = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep running when the window is closed")
                        Text("The queue, automations, background agents and API server keep working.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help("Daemon mode: the task queue, automations, background agents and the API server keep working; a brain icon in the menu bar brings the window back.")
                Toggle(isOn: Binding(
                    get: { model.config.gitAutoSync },
                    set: { model.config.gitAutoSync = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep the working branch synced with origin")
                        Text("Fetch, fast-forward when clean, push when ahead — never force.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help("Before turns: fetch, fast-forward when clean, push when ahead — never force, never touch uncommitted work. Per-chat /git-sync overrides this.")
                Toggle(isOn: Binding(
                    get: { model.transport.worktreePreferences.cleanUpWhenArchived },
                    set: { model.transport.worktreePreferences.cleanUpWhenArchived = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clean up a worktree when its chat is archived")
                        Text("Only when everything is merged; otherwise Finish… opens.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help("Worktree chats can be archived from the sidebar; the worktree and branch go with them only when they hold nothing that isn't merged. Unmerged work is never deleted — Finish… opens instead.")
                Toggle(isOn: Binding(
                    get: { model.config.apiServerEnabled },
                    set: { newValue in
                        model.config.apiServerEnabled = newValue
                        model.apiServerSettingChanged()
                    })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local API server")
                        Text(model.apiServerRunning
                             ? "Serving on 127.0.0.1:\(model.apiServerPort ?? model.config.apiServerPort) — POST /v1/chat/completions, GET /v1/models, GET /health"
                             : "Off. Lets other programs — Periscope's teacher, scripts — use your models.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help("An OpenAI-compatible endpoint on 127.0.0.1. A request with no model gets the main model; one naming any route you've set up (by name or model id) gets that route — so Periscope can use a big hosted model as its teacher.")
                if model.config.apiServerEnabled {
                    Stepper(value: Binding(
                        get: { model.config.apiServerPort },
                        set: { newValue in
                            model.config.apiServerPort = newValue
                            model.apiServerSettingChanged()
                        }), in: 1024...65_535) {
                        Text("Port \(model.config.apiServerPort)")
                            .font(.caption)
                    }
                }
                Toggle(isOn: Binding(get: { model.config.agentSavesSkills },
                                     set: { model.config.agentSavesSkills = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let the agent save skills on its own (Agent mode)")
                        Text("Off: skills it writes wait in Skills as drafts for you to approve.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help("On: skills the agent writes in Agent mode go live straight away. Off: they wait in Skills as drafts for you to approve.")
            }

            backupSection
            Section("Setup") {
                LabeledContent("Configuration wizard") {
                    Button("Run Again…") { model.showWizard = true }
                }
                LabeledContent("Project") {
                    HStack {
                        Text(model.project?.path ?? "none open")
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.head)
                        Button("Change…") { model.chooseProject() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } })) {
            if let importing {
                BackupImportSheet(contents: importing).environment(model)
            }
        }
        .onAppear {
            let wanda = Snapshot.options?.scenes.contains(.settingsWanda) == true
            guard wanda || Snapshot.options?.scenes.contains(.voice) == true else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                proxy.scrollTo(wanda ? "wanda-conversation-settings" : "vision-voice-settings", anchor: wanda ? .top : .bottom)
            }
        }
        }
    }

    private var backupSection: some View {
            Section("Backup, Export & Import") {
                LabeledContent {
                    Button(exporting ? "Exporting…" : "Export Everything…") { chooseExportDestination() }
                        .disabled(exporting)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Full backup")
                        Text("Chats, skills, memory, vault, keychain, automations, settings and OpenClaw.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .help("Writes a timestamped folder + zip. Includes both the Vision and DSHMac data folders, keychain secrets, preference plists, and OpenClaw's durable state (skills, memory, secrets, credentials, cron — never the caches).")
                }
                LabeledContent {
                    Button("Import…", action: chooseImport)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Import a backup")
                        Text("From another DSH or Vision — choose what to take.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .help("Choose what to take from its folder or zip. The backup holds your secrets in readable form, so keep it somewhere safe and delete it when you're done.")
                }
                if let exportStatus {
                    Text(exportStatus).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
    }

    private func chooseImport() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.zip, .folder]
        panel.prompt = "Open Backup"
        panel.message = "Choose a Vision-Backup folder or zip."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            importing = try BackupImport.inspect(url)
        } catch {
            exportStatus = error.localizedDescription
        }
    }

    private func chooseExportDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose where the backup folder and zip are written (a thumb drive works)."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        exporting = true
        exportStatus = "Exporting to \(folder.path)…"
        Task.detached(priority: .userInitiated) {
            do {
                let manifest = try BackupExport.exportEverything(to: folder)
                let mb = ByteCountFormatter.string(fromByteCount: manifest.totalBytes, countStyle: .file)
                let files = manifest.sections.reduce(0) { $0 + $1.files }
                var summary = "Done — \(files) files, \(mb)"
                for section in manifest.sections { summary += "\n· \(section.name): \(section.files) files" }
                if let zipName = manifest.zippedPath { summary += "\nZip: \(zipName)" }
                if !manifest.errors.isEmpty { summary += "\n\(manifest.errors.count) warning(s) — see manifest.json" }
                await MainActor.run {
                    exporting = false
                    exportStatus = summary
                    if let zipName = manifest.zippedPath {
                        NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent(zipName)])
                    } else {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }
            } catch {
                await MainActor.run {
                    exporting = false
                    exportStatus = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Provider editor

struct ProviderEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var draft: ProviderProfile
    @State private var apiKey: String = ""
    @State private var status: String?
    @State private var models: [String] = []
    @State private var headerRows: [HeaderRow] = []
    @State private var reasoning: String = ""
    @State private var detected: String?
    /// A certificate the server presented that this Mac doesn't trust (offered for pinning).
    @State private var untrusted: String?
    private let original: ProviderProfile

    init(profile: ProviderProfile) {
        _draft = State(initialValue: profile)
        original = profile
        _headerRows = State(initialValue:
            (profile.customHeaders ?? [:]).map { HeaderRow(key: $0.key, value: $0.value) })
        _reasoning = State(initialValue: profile.reasoningEffort ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("API") {
                    Picker("Kind", selection: $draft.kind) {
                        ForEach(draft.kind == .bedrock ? [ProviderProfile.Kind.bedrock] : ProviderProfile.Kind.manual, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    .disabled(draft.kind == .bedrock)
                    TextField("Name", text: $draft.name)
                    TextField("Base URL", text: $draft.baseURL)
                        .font(Theme.mono(11)).fontDesign(.monospaced)
                        .disabled(draft.kind == .bedrock)
                    if draft.kind == .bedrock {
                        Text("Bedrock's endpoint for the Region. To change the Region, model or AWS sign-in, use Change… on the Models page.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if draft.needsAPIKey {
                        SecureField("API key", text: $apiKey)
                        Text("Stored locally and only used to make API requests from this app.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if draft.kind != .bedrock, draft.pinnedCertificate != nil || untrusted != nil {
                    certificateSection
                }
                Section("Model") {
                    TextField("Model", text: $draft.model)
                        .font(Theme.mono(11)).fontDesign(.monospaced)
                    if !models.isEmpty {
                        Picker("Discovered", selection: $draft.model) {
                            ForEach(models, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    LabeledContent("Temperature") {
                        TextField("default", value: $draft.temperature, format: .number)
                            .frame(width: 80)
                    }
                    LabeledContent("Max output tokens") {
                        TextField("default", value: $draft.maxOutputTokens, format: .number)
                            .frame(width: 100)
                    }
                    LabeledContent("Context window") {
                        HStack {
                            TextField("auto", value: $draft.contextWindow, format: .number)
                                .frame(width: 100)
                            Button("Detect") { Task { await detect() } }
                        }
                    }
                    Text(detected ?? "Leave blank to auto-detect from the server (vLLM/SGLang report max_model_len). Only set it to force a smaller window.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    imagesPerRequestRow
                    Picker("Default thinking", selection: $reasoning) {
                        Text("Server default").tag("")
                        ForEach(ThinkingLevel.allCases, id: \.self) { level in
                            Text("\(level.label) — \(level.blurb)").tag(level.rawValue)
                        }
                    }
                    Text("Sent as enable_thinking / reasoning_effort. Each chat can override it from the composer or with /think.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle("Interactive use only (plan terms)", isOn: Binding(
                        get: { draft.interactiveOnly ?? false },
                        set: { draft.interactiveOnly = $0 ? true : nil }))
                    Text("Some plans (Alibaba's Qwen Coding Plan) allow only interactive use: the task queue, /goal and other unattended work won't run on this route while it's the primary.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                subagentsSection
                Section("Custom Headers") {
                    ForEach($headerRows) { $row in
                        HStack(spacing: 8) {
                            TextField("name", text: $row.key)
                                .font(Theme.mono(11)).fontDesign(.monospaced)
                            TextField("value", text: $row.value)
                                .font(Theme.mono(11)).fontDesign(.monospaced)
                        }
                    }
                    .onDelete { headerRows.remove(atOffsets: $0) }
                    Button("Add Header") { headerRows.append(HeaderRow()) }
                    if !headerRows.isEmpty {
                        Text("Extra HTTP headers sent with every request.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Discover Models") { Task { await discover() } }
                if let status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.model.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(12)
        }
        .frame(width: 480)
        .onAppear { apiKey = model.config.apiKey(for: original) }
    }

    /// The choices the "Images per request" menu offers: Auto (-1), none (0), and counts — the stored one too.
    static func imageChoices(including current: Int?) -> [Int] {
        var choices = [-1, 0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 16, 20, 32]
        if let current, current > 0, !choices.contains(current) {
            choices.append(current)
            choices.sort()
        }
        return choices
    }

    /// "Images per request": Auto, none, or a number — and what the server said, when it said something.
    @ViewBuilder
    private var imagesPerRequestRow: some View {
        Picker("Images per request", selection: Binding(
            get: { draft.imagesPerRequest ?? -1 },
            set: { draft.imagesPerRequest = $0 < 0 ? nil : $0 })) {
            ForEach(Self.imageChoices(including: draft.imagesPerRequest), id: \.self) { count in
                switch count {
                case -1: Text("Auto").tag(count)
                case 0: Text("None (text only)").tag(count)
                default: Text("\(count)").tag(count)
                }
            }
        }
        let learned = model.config.learnedImageLimits[original.routeID]
        if let learned {
            LabeledContent("The server said") {
                HStack {
                    Text(learned == 0 ? "no pictures" : "at most \(learned)")
                        .foregroundStyle(.secondary)
                    Button("Forget") { model.config.learnedImageLimits[original.routeID] = nil }
                }
            }
        }
        Text("Auto sends up to \(model.config.maxImagesPerRequest) (General settings) and learns a lower limit the first time the server refuses a request for its pictures — vLLM's --limit-mm-per-prompt, llama.cpp without its projector, SGLang. None sends text only; screenshots become a note.")
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Whether this route leads, which decides what "never chosen" means for subagents: it is the main model, or a new
    /// route (saving one makes it the main model).
    private var leads: Bool {
        original.routeID == model.config.activeRoute
            || !model.config.providers.contains { $0.routeID == original.routeID }
    }

    /// Whether subagents may run here, how many at once, and which model they use.
    @ViewBuilder
    private var subagentsSection: some View {
        let allowed = !draft.isGuardianChatOnly && draft.allowsSubagents(leading: leads)
        Section("Subagents") {
            Toggle("Allow subagents", isOn: Binding(get: { allowed }, set: { draft.subagentWorker = $0 }))
                .disabled(draft.isGuardianChatOnly)
            Text(draft.isGuardianChatOnly
                 ? "This model can only chat: it can't run the tools a subagent needs."
                 : "The chat hands parts of a job to subagents, which run side by side. While this is the primary model they work next to the chat, under the same address and key; otherwise this route takes them for whichever model leads.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if allowed { subagentRows }
        }
    }

    @ViewBuilder
    private var subagentRows: some View {
        Picker("At the same time", selection: Binding(
            get: { draft.subagentLimit(leading: leads) },
            set: { draft.subagentParallel = $0 })) {
            ForEach(AppConfig.subagentChoices(for: draft, leading: leads), id: \.self) { count in
                Text("\(count)").tag(count)
            }
        }
        if !AppConfig.isMetered(draft) {
            Text(AppConfig.oneSlotAdvice)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        TextField("Subagents' model", text: Binding(get: { draft.subagentModel ?? "" }, set: { draft.subagentModel = $0 }),
                  prompt: Text("same as above"))
            .font(Theme.mono(11)).fontDesign(.monospaced)
        if !models.isEmpty {
            Picker("Discovered", selection: Binding(
                get: { AppConfig.otherSubagentModel(of: draft) ?? "" },
                set: { draft.subagentModel = $0 })) {
                Text("Same as above").tag("")
                ForEach(AppConfig.subagentModelChoices(for: draft, served: models), id: \.self) { Text($0).tag($0) }
            }
        }
        Text("Leave blank for the model above. Another one the same server offers can be cheaper or faster; its context window is the server's figure, not the one set above. A server of your own that serves a single model keeps using that one.")
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        if let cost = AppConfig.subagentCost(of: [draft]) {
            Text(cost)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// What is typed in the editor, as it is stored: no stray spaces, the key left out (it lives in the Keychain),
    /// and a model for subagents only when it is another one than the route's own.
    nonisolated static func tidied(_ draft: ProviderProfile) -> ProviderProfile {
        var profile = draft
        profile.apiKey = nil
        profile.name = profile.name.trimmingCharacters(in: .whitespaces)
        profile.model = profile.model.trimmingCharacters(in: .whitespaces)
        profile.baseURL = profile.baseURL.trimmingCharacters(in: .whitespaces)
        profile.subagentModel = AppConfig.otherSubagentModel(of: profile)
        return profile
    }

    /// The self-signed certificate this route trusts, with a way to forget it — or, when the server showed one
    /// this Mac doesn't trust, the fingerprint and a way to trust it.
    @ViewBuilder
    private var certificateSection: some View {
        Section("Security certificate") {
            if let pin = draft.pinnedCertificate {
                LabeledContent("Trusted (SHA-256)") {
                    HStack(alignment: .top) {
                        Text(pin).font(Theme.mono(10)).fontDesign(.monospaced).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Forget") { draft.pinnedCertificate = nil }
                    }
                }
                Text("The server uses its own (self-signed) certificate, trusted by this fingerprint. Forget it to trust only certificates your Mac trusts.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let fingerprint = untrusted {
                Text("The server showed a certificate your Mac doesn't trust. Trust it only if this fingerprint matches the server's own:")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                Text(fingerprint).font(Theme.mono(10)).fontDesign(.monospaced).textSelection(.enabled)
                Button("Trust This Certificate") {
                    draft.pinnedCertificate = fingerprint
                    untrusted = nil
                    status = nil
                }
            }
        }
    }

    private func discover() async {
        status = "Connecting…"
        untrusted = nil
        var probe = draft
        probe.apiKey = apiKey.isEmpty ? nil : apiKey
        do {
            models = try await ProviderClients.make(probe).listModels().sorted()
            status = "Found \(models.count) model(s)"
            if draft.model.isEmpty, let first = models.first { draft.model = first }
        } catch {
            models = []
            status = AppTransport.describe(error)
            if case LLMError.rejected(OpenAIClient.untrustedCertificateStatus, _, _, _) = error,
               let url = URL(string: probe.endpoint(path: "models")) {
                untrusted = await CertificatePin.probe(url)
            }
        }
    }

    private func detect() async {
        detected = "Asking the server…"
        var probe = draft
        probe.apiKey = apiKey.isEmpty ? nil : apiKey
        let info = await ProviderClients.make(probe).modelInfo(nil)
        if let limit = info?.contextWindow {
            let follow = (info?.id).flatMap { $0 != draft.model ? " (serving `\($0)`)" : nil } ?? ""
            detected = "Detected \(limit.formatted()) tokens\(follow). Leave the field blank to always use the live value."
        } else if let served = info?.servedModels, !served.isEmpty {
            detected = "The server answered but reports no window for \(draft.model); set one here."
        } else {
            detected = "Could not reach the server to detect the window."
        }
    }

    private func save() {
        var profile = Self.tidied(draft)
        let config = model.config

        if profile.name.isEmpty || profile.model.isEmpty || profile.baseURL.isEmpty {
            status = "A name, a base URL and a model are required."
            return
        }
        guard let url = URL(string: profile.baseURL), ["http", "https"].contains(url.scheme?.lowercased()) else {
            status = "The base URL must start with http:// or https://."
            return
        }
        // A route is identified by its name and model: two Sparks both called "DGX Spark" serving
        // the same model would silently become one. Say so instead of overwriting the other.
        let existed = config.providers.contains { $0.routeID == original.routeID }
        if profile.routeID != original.routeID || !existed,
           let clash = config.providers.first(where: { $0.routeID == profile.routeID }) {
            status = "“\(clash.name)” already serves \(clash.model). Give this route a different name (for example “Spark 2”)."
            return
        }
        let headers = headerRows
            .filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
            .reduce(into: [String: String]()) { $0[$1.key] = $1.value }
        profile.customHeaders = headers.isEmpty ? nil : headers
        profile.reasoningEffort = reasoning.isEmpty ? nil : reasoning
        // A new picture setting starts over: what the server said before (perhaps under another launch flag)
        // no longer holds it down.
        if profile.imagesPerRequest != original.imagesPerRequest {
            config.learnedImageLimits[original.routeID] = nil
            config.learnedImageLimits[profile.routeID] = nil
        }
        // A new address may change what "private" means for this route (see `AppConfig.privacy(after:was:)`).
        profile.isPrivate = AppConfig.privacy(after: profile, was: original)

        // A new route becomes the main model; editing an existing one leaves it what it was — the
        // main model, a spare — in its place in the list, with subagents as chosen here.
        if existed {
            config.replace(original, with: profile)
            if profile.routeID != original.routeID { config.setAPIKey("", for: original) }
        } else {
            config.activate(profile)
        }
        config.setAPIKey(apiKey, for: profile)
        model.transport.resetRouteCache()
        dismiss()
    }
}

/// One editable custom HTTP header.
private struct HeaderRow: Identifiable {
    var id = UUID()
    var key: String
    var value: String
    init(key: String = "", value: String = "") {
        self.key = key
        self.value = value
    }
}

// MARK: - Plugins

private struct PluginSettings: View {
    @Environment(AppModel.self) private var model

    private var transport: AppTransport { model.transport }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List {
                Section("Loaded") {
                    if transport.plugins.isEmpty {
                        Text("No plugins loaded.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(transport.plugins) { plugin in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Image(systemName: "puzzlepiece.extension.fill")
                                    .foregroundStyle(.tint)
                                Text(plugin.name).font(.callout.weight(.medium))
                                if let version = plugin.version {
                                    Text("v\(version)").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(plugin.tools.count) tool(s)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let description = plugin.description {
                                Text(description).font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(plugin.tools, id: \.name) { tool in
                                HStack(spacing: 5) {
                                    Image(systemName: "wrench.and.screwdriver")
                                        .font(.system(size: 9)).foregroundStyle(.tertiary)
                                    Text(tool.name).font(Theme.mono(10)).fontDesign(.monospaced)
                                    Text(tool.description)
                                        .font(.caption2).foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.leading, 6)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }

                if !transport.pluginErrors.isEmpty {
                    Section("Could not load") {
                        ForEach(transport.pluginErrors, id: \.self) { error in
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(Theme.errorTint)
                        }
                    }
                }
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("A plugin is a JSON manifest declaring tools backed by shell commands. Drop one in either folder and reload.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open Plugins Folder") {
                        try? FileManager.default.createDirectory(at: PluginLoader.userDirectory,
                                                                 withIntermediateDirectories: true)
                        NSWorkspace.shared.open(PluginLoader.userDirectory)
                    }
                    Button("Add Example") {
                        _ = try? PluginLoader.installExample()
                        transport.refreshProjectContext()
                    }
                    Spacer()
                    Button("Reload") { transport.refreshProjectContext() }
                }
            }
            .padding(12)
        }
    }
}

// MARK: - Editor

private struct EditorSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var config = model.config
        Form {
            Section("Editor") {
                LabeledContent("Font size") {
                    HStack {
                        Slider(value: $config.editorFontSize, in: 9...24, step: 1)
                        Text("\(Int(config.editorFontSize))pt")
                            .font(Theme.metaFont).monospacedDigit().frame(width: 34)
                    }
                }
                Picker("Show the editor in code mode", selection: $config.editorPane) {
                    ForEach(EditorPaneMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Text("“When a file is open” gives the room to the agent until you open something. The toolbar's editor button (⌥⌘E) hides or shows it at any time.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Wrap long lines", isOn: $config.editorWraps)
                Toggle("Show line numbers", isOn: $config.editorLineNumbers)
            }
            Section("Terminal") {
                LabeledContent("Font size") {
                    HStack {
                        Slider(value: $config.terminalFontSize, in: 9...24, step: 1)
                        Text("\(Int(config.terminalFontSize))pt")
                            .font(Theme.metaFont).monospacedDigit().frame(width: 34)
                    }
                }
                LabeledContent("Shell") {
                    TextField(PTY.defaultShell, text: $config.terminalShell)
                        .font(Theme.mono(11)).fontDesign(.monospaced)
                }
                Text("Leave the shell blank to use your login shell (\(PTY.defaultShell)). New terminals pick this up.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
