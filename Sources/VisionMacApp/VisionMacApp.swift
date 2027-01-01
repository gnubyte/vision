import SwiftUI
import AppKit
import VisionHarnessCore

/// The entry point: what the app kept under its old name comes over before anything reads it. The screenshot mode
/// (`--snapshot <folder>`) instead moves everything into a throwaway folder first and touches nothing of the user's.
@main
enum VisionLauncher {
    @MainActor static func main() {
        // Before anything opens a file or a socket: room for 10-20 chats' commands and streams (the GUI default is
        // 256 open files), and a write to a closed pipe or socket fails instead of killing the app.
        ProcessHygiene.configureAtLaunch()
        if let snapshot = Snapshot.options(arguments: CommandLine.arguments,
                                           environment: ProcessInfo.processInfo.environment) {
            Snapshot.prepare(snapshot)
        } else {
            LaunchMigration.run()
        }
        VisionMacApp.main()
    }
}

struct VisionMacApp: App {
    @State private var model: AppModel
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        // Siri, Shortcuts, vision:// links and the menu-bar launcher reach the model through here.
        AgentLauncher.attach(model)
        // The menu-bar launcher's mic dictates through the app's voice input.
        TrayDictation.provider = DictationController.shared
        // Siri's "Start an agent on <project>" learns the recent projects.
        VisionShortcuts.projectsChanged()
    }

    var body: some Scene {
        WindowGroup(id: MainWindow.id) {
            RootView()
                .environment(model)
                // The warm accent (Theme) on buttons, toggles and selections.
                .tint(Theme.accent)
                .frame(minWidth: 900, minHeight: 560)
                .task {
                    // Register event taps only after NSApplication has finished launching. Installing them from
                    // AppModel.init put WindowServer/TCC work on the app's critical startup path.
                    model.wanda.configureShortcuts()
                    // Voice input's `.newChat` target (the menu bar, Siri) opens chats through the model.
                    DictationController.shared.openNewChat = { [model] in
                        if model.mode == .automations { model.mode = .chat }
                        // (With an empty prompt: what is said isn't sent along with something left unsent before.)
                        model.select(model.newChat(emptyBox: true).id)
                    }
                    if Snapshot.isActive { await Snapshot.drive(model) }
                }
        }
        .windowToolbarStyle(.unified)
        .commands { AppCommands(model: model) }

        // The daemon's handle: even with no window open (the queue,
        // automations, background agents and the API server keep working),
        // the launcher starts agents, shows what's working and brings the window back.
        MenuBarExtra {
            TrayLauncherView()
                .environment(model)
                .tint(Theme.accent)
        } label: {
            // Its own view, reading a value that changes only when it flips: the scene (and its menus) isn't
            // rebuilt every time a background agent's job list changes.
            MenuBarIcon(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Keeps the app alive when its last window closes (daemon mode), so the task
/// queue, automations, background agents and the API server keep working;
/// clicking the dock icon (or the menu-bar brain) brings the window back.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !MainActor.assumeIsolated { AppConfig.shared.daemonMode }
    }

    /// Dock click with no window: reopen rather than do nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        MainActor.assumeIsolated { Self.openMainWindow() }
        return true
    }

    @MainActor
    static func openMainWindow() {
        // The dock's reopen makes a window itself when there is none.
        MainWindow.open(makingOneIfNeeded: false)
    }

    /// vision:// links are taken here, before launch finishes, so one that launched the app isn't missed.
    func applicationWillFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { URLCommandHandler.shared.install() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // A launch to take a vision:// link (Shortcuts starting an agent) doesn't pull the window in front of what the
        // user is doing: the links that need the window bring it forward themselves (`MainWindow.open`), and one that
        // asks first activates the app for its alert.
        let forLink = MainActor.assumeIsolated { URLCommandHandler.shared.finishLaunching() }
        if !forLink { NSApp.activate(ignoringOtherApps: true) }
        // After "Reset & Re-request" reopened the app: ask macOS for the permissions once.
        MainActor.assumeIsolated { PermissionsCenter.requestAfterRelaunchIfNeeded() }
        // A new time zone (a flight): Foundation keeps the old one until told, so the stamps would too.
        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { _ in
            NSTimeZone.resetSystemTimeZone()
        }
    }

    /// Quitting with unsaved edits in the editor asks first: Save All, Discard, or Cancel the quit. Quitting while
    /// agents work asks too: Keep Working (the window hides and they carry on), Quit, or Cancel — except when the
    /// system is logging out, restarting or shutting down, which nothing holds up. (A chat cut off by a quit says so at
    /// the next launch either way.)
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if let code = CodeWorkspace.current,
               !code.resolveUnsaved(allowCancel: true, reason: "\(AppIdentity.name) is quitting.") {
                return .terminateCancel
            }
            guard !QuitGuard.isSystemQuit(reason: QuitGuard.currentReason()),
                  let work = AgentLauncher.model?.transport.workAtRisk,
                  let question = QuitGuard.message(chats: work.chats, backgroundAgents: work.backgroundAgents)
            else { return .terminateNow }
            // Asked once this call has returned, and answered with `reply(toApplicationShouldTerminate:)`.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch QuitGuard.ask(title: question.title, detail: question.detail) {
                    case .quit:
                        NSApp.reply(toApplicationShouldTerminate: true)
                    case .keepWorking:
                        NSApp.reply(toApplicationShouldTerminate: false)
                        NSApp.hide(nil)
                    case .cancel:
                        NSApp.reply(toApplicationShouldTerminate: false)
                    }
                }
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Background processes the agent started (game engines, servers) must
        // not outlive the app that owns their ptys.
        ProcessManager.shared.stopAll()
        // Conversation writes are coalesced; get the last ones on disk.
        MainActor.assumeIsolated {
            AgentLauncher.model?.wanda.stopAll()
            AgentLauncher.model?.chatVoice.stop()
            ConversationLog.shared.flush(wait: true)
            Snapshot.cleanUp()
            // "Reset & Re-request" is quitting to reopen: start the copy that asks again.
            PermissionsCenter.relaunchIfPending()
        }
        // Drafts, the prompt ledger and goal checkpoints are written on queues of their own; let the last writes land.
        AppTransport.waitForDraftWrites()
        AppTransport.waitForQueueWrites()
        PromptHistoryStore.waitForWrites()
        GoalCheckpointStore.waitForWrites()
    }
}

/// The menu-bar brain: filled while anything works, with a count beside it while chats need the user.
private struct MenuBarIcon: View {
    let model: AppModel

    var body: some View {
        TrayIcon(running: model.transport.anyWorkRunning, attention: model.transport.attentionCount)
    }
}

// MARK: - Menus

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { model.select(model.newChat().id) }
                .keyboardShortcut("n", modifiers: .command)
            Button("New Chat Without a Project") { model.newPlainChat() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("New Chat in a Worktree…") { model.requestWorktreeChat() }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(model.project == nil)
            Button("Open Project Folder…") { model.chooseProject() }
                .keyboardShortcut("o", modifiers: .command)
            Button("Add Folder to This Chat…") { model.addFolder() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(model.project == nil)
            Divider()
            Button("New Terminal") {
                model.mode = .code
                model.code.newTerminal()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(model.project == nil)
        }

        // Nothing here prints; leaving Page Setup out keeps ⇧⌘P for the plan.
        CommandGroup(replacing: .printItem) {}

        CommandGroup(replacing: .saveItem) {
            Button("Save") { model.code.saveActive() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model.code.activeBuffer == nil)
            // (Not "has unsaved changes": that compares every open editor's text, and the menus would watch it on
            // every keystroke. Save All with nothing to save does nothing.)
            Button("Save All") { model.code.saveAll() }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(model.code.buffers.isEmpty)
            Button("Close Editor") { model.code.closeActiveBuffer() }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(model.code.activeBuffer == nil)
        }

        // ⇧⌘S: voice input, and stopping a reply being read aloud (DictationViews.swift).
        CommandGroup(after: .textEditing) { VoiceMenuItems(model: model) }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { model.showSettings = true }
                .keyboardShortcut(",", modifiers: .command)
        }

        CommandMenu("Session") {
            Button("Stop Turn") {
                if model.mode == .wanda {
                    model.wanda.stopAll()
                } else {
                    let running = model.selectedSession.flatMap { $0.running ? $0.id : nil }
                    model.stopSelected()
                    SpeechReader.shared.stop(hushing: running)
                }
            }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(model.mode == .wanda
                          ? !(model.wanda.running || model.wanda.handsFree || SpeechReader.shared.isSpeaking)
                          : !(model.selectedSession?.running ?? false) && !SpeechReader.shared.isSpeaking)
            Button("Stop All Agents") {
                model.wanda.stopAll()
                model.stopAll()
            }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(!model.transport.anyWorkRunning && !model.wanda.running && !model.wanda.handsFree)
            // ⌘Z in the prompt brings the text back.
            Button("Clear Prompt") { model.clearPrompt() }
                .keyboardShortcut(.delete, modifiers: [.command, .option])
                .disabled(model.selectedSession == nil || model.mode == .automations || model.mode == .wanda)
            Divider()
            Button("Memory & Skills…") { model.showMemoryAndSkills = true }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Chat Archive…") { model.showArchive = true }
            Button("Send to Guardian…") { model.sendingToGuardian = model.selectedSession }
                .disabled(model.selectedSession == nil || !model.guardian.isSignedIn)
            Button("Credentials Vault…") { model.showVault = true }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Knowledge Packs…") { model.showKnowledge = true }
                .keyboardShortcut("j", modifiers: [.command, .shift])
            Button("Prompt History…") { model.openPromptHistory(chatID: nil) }
                .keyboardShortcut("p", modifiers: [.command, .control])
            Button("This Chat's Prompts…") { model.openPromptHistory(chatID: model.selectedSession?.id) }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(model.selectedSession == nil)
            Button("Reload Project Context") { model.transport.refreshProjectContext() }
                .disabled(model.project == nil)
        }

        CommandGroup(after: .toolbar) {
            Button("Color Theme…") { model.showThemePicker = true }
                .keyboardShortcut("t", modifiers: [.command, .control])
            Divider()
            Button("Chat Mode") { model.mode = .chat }
                .keyboardShortcut("1", modifiers: .command)
            Button("Wanda Mode") { model.mode = .wanda }
                .keyboardShortcut("5", modifiers: .command)
            Button("Code Mode") { model.mode = .code }
                .keyboardShortcut("2", modifiers: .command)
            Button("Agent Mode") { model.mode = .agent }
                .keyboardShortcut("3", modifiers: .command)
            Button("Automations Mode") { model.mode = .automations }
                .keyboardShortcut("4", modifiers: .command)
            Divider()
            Button(model.config.planPanelOpen ? "Hide Plan" : "Show Plan") { model.togglePlan() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button(model.showDevicePane ? "Hide Device" : "Show Device") { model.toggleDevicePane() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button(model.showChangedFiles ? "Hide Changed Files" : "Show Changed Files") { model.toggleChangedFiles() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model.mode == .automations)
            // (Not ⇧⌘Q: that is the system's Log Out.)
            Button(model.showQueuePanel ? "Hide Task Queue" : "Show Task Queue") { model.showQueuePanel.toggle() }
                .keyboardShortcut("u", modifiers: [.command, .shift])
            Button("Toggle File Tree") { model.code.showTree.toggle() }
                .keyboardShortcut("b", modifiers: .command)
            Button("Toggle Editor") {
                model.mode = .code
                model.toggleEditorPane()
            }
            .keyboardShortcut("e", modifiers: [.command, .option])
            Button("Toggle Terminal") {
                model.mode = .code
                model.code.toggleTerminal()
            }
            .keyboardShortcut("`", modifiers: .control)
            .disabled(model.project == nil)
            Divider()
            Button(model.config.windowLayout == .vscode ? "Chat-First Layout" : "VS Code Layout") {
                model.toggleVSCodeLayout()
            }
            .keyboardShortcut("l", modifiers: [.command, .option])
        }

        CommandGroup(replacing: .help) {
            Button("Run Setup Wizard…") { model.showWizard = true }
            Button("Re-request Permissions…") {
                model.settingsTab = .computer
                model.showSettings = true
            }
        }
    }
}

// MARK: - Root

struct RootView: View {
    /// Whether the plan panel can sit beside the work without squeezing it past what it can show: a chat needs
    /// about 460 points, code mode's panes about 620.
    nonisolated static func planFitsBeside(width: CGFloat, planWidth: Double, codeMode: Bool) -> Bool {
        width - CGFloat(planWidth) >= workMinimum(codeMode: codeMode)
    }

    /// The narrowest the chat (or code mode's panes) may get before a side column goes over it instead of beside.
    nonisolated static func workMinimum(codeMode: Bool) -> CGFloat { codeMode ? 620 : 460 }

    @Environment(AppModel.self) private var model
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The banner's "Sign in to AWS…" is running (the browser is open).
    @State private var signingInToAWS = false

    var body: some View {
        @Bindable var model = model
        let theme = model.activeTheme
        // Before anything below draws: the dynamic colours read it.
        let _ = { ThemeStore.current = theme }()

        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 340)
        } detail: {
            GeometryReader { proxy in
                // The plan and the task queue share the right edge: the queue, while it is open, is in front.
                let planOpen = model.config.planPanelOpen && !model.showQueuePanel && model.mode != .wanda
                // Beside the work when there is room for both; over it when the window is too small — never
                // squeezing the chat until its edges are cut off.
                // The changed files follow the selected chat: not shown over the automations screen.
                let changedOpen = model.showChangedFiles && model.mode != .automations && model.mode != .wanda
                let deviceOnly: CGFloat = model.showDevicePane ? DevicePane.width + 1 : 0
                // The changed files sit beside the work when it keeps its minimum width, else over its edge.
                let changedBeside = changedOpen
                    && proxy.size.width - deviceOnly - (ChangedFilesPanel.width + 1)
                        >= Self.workMinimum(codeMode: model.mode == .code)
                let deviceWidth: CGFloat = deviceOnly + (changedBeside ? ChangedFilesPanel.width + 1 : 0)
                let beside = planOpen && Self.planFitsBeside(width: proxy.size.width - deviceWidth,
                                                             planWidth: model.config.planPanelWidth,
                                                             codeMode: model.mode == .code)
                HStack(spacing: 0) {
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .trailing) {
                            if changedOpen, !changedBeside {
                                ChangedFilesPanel()
                                    .shadow(color: .black.opacity(0.35), radius: 14, x: -4)
                                    .transition(.move(edge: .trailing))
                            }
                        }
                    if changedBeside {
                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(width: 1)
                        ChangedFilesPanel()
                            .transition(.move(edge: .trailing))
                    }
                    if model.showDevicePane {
                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(width: 1)
                        DevicePane()
                            .transition(.move(edge: .trailing))
                    }
                    if beside {
                        PlanPanelColumn(maxWidth: Double(proxy.size.width - deviceWidth)
                                            - Double(Self.workMinimum(codeMode: model.mode == .code)))
                            .transition(.move(edge: .trailing))
                    }
                }
                .overlay(alignment: .trailing) {
                    if planOpen, !beside {
                        PlanPanelColumn(maxWidth: Double(proxy.size.width - 60))
                            .frame(maxWidth: max(240, proxy.size.width - 60), alignment: .trailing)
                            .shadow(color: .black.opacity(0.35), radius: 14, x: -4)
                            .transition(.move(edge: .trailing))
                    }
                }
            }
            .toolbar { toolbar }
        }
        // A new theme rebuilds the window's views, so every colour, the type and the text colour change at once
        // (the colours are dynamic AppKit colours, which SwiftUI otherwise keeps until something else redraws).
        // Sheets hang below this, so the theme picker stays open while it previews.
        .themed(theme)
        .id(theme.id)
        .onChange(of: theme.id, initial: true) { ThemeStore.apply(theme) }
        .inspector(isPresented: $model.showQueuePanel) {
            QueueView()
                .environment(model)
                .inspectorColumnWidth(min: 300, ideal: 340, max: 480)
        }
        .sheet(isPresented: $model.showWizard) {
            SetupWizard().environment(model)
        }
        .sheet(isPresented: $model.showSettings) {
            SettingsView().environment(model)
        }
        .sheet(isPresented: $model.showMemoryAndSkills) {
            MemorySkillsView().environment(model)
        }
        .sheet(isPresented: $model.showVault) {
            VaultView().environment(model)
        }
        .sheet(isPresented: $model.showKnowledge) {
            KnowledgePacksSheet().environment(model)
        }
        .sheet(isPresented: $model.showArchive) {
            ChatArchiveView().environment(model)
        }
        .sheet(isPresented: $model.showPromptHistory) {
            PromptHistorySheet().environment(model)
        }
        .sheet(isPresented: $model.showThemePicker, onDismiss: { model.previewThemeID = nil }) {
            ThemeQuickPick().environment(model)
        }
        .sheet(item: $model.worktreeRequest) { request in
            NewWorktreeSheet(request: request).environment(model)
        }
        .sheet(item: $model.finishingWorktree) { session in
            FinishWorktreeSheet(session: session).environment(model)
        }
        .sheet(item: $model.sendingToGuardian) { session in
            SendToGuardianSheet(session: session).environment(model)
        }
        .sheet(item: $model.bedrockGuide) { request in
            BedrockGuideView(request: request, appModel: model).environment(model)
        }
        .sheet(item: $model.swapperGuide) { request in
            SwapperGuideView(request: request, appModel: model).environment(model)
        }
        .sheet(item: $model.planGuide) { request in
            PlanGuideView(request: request, appModel: model).environment(model)
        }
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                renameNotice
                banner
            }
        }
    }

    /// Once, after the move from the app's old name: what came along, and what macOS will ask again.
    @ViewBuilder
    private var renameNotice: some View {
        if let notice = model.renameNotice {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                Text(notice)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Got It") { model.dismissRenameNotice() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Color.accentColor.opacity(0.35)))
            .shadow(radius: 8, y: 2)
            .padding(12)
            .frame(maxWidth: 620)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.mode {
        case .chat:
            if let session = model.selectedSession, !session.isAgent {
                ChatView(session: session)
            } else {
                EmptyStateView(icon: "sparkles",
                               title: "Vision",
                               message: "Chat with your AI, or open a folder to work on code.") {
                    HStack {
                        Button("Open Folder…") { model.chooseProject() }
                        Button("New Chat") { model.newChat() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        case .wanda:
            WandaView()
        case .code:
            CodeModeView()
        case .agent:
            if let session = model.selectedSession, session.isAgent {
                ChatView(session: session)
            } else {
                EmptyStateView(icon: "brain.head.profile", title: "Agent",
                               message: "A long-running conversation that remembers you and keeps its own skills.") {
                    Button("Start") { model.openMainAgentThread() }
                        .buttonStyle(.borderedProminent)
                }
            }
        case .automations:
            AutomationsView()
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Picker("Mode", selection: Binding(get: { model.mode }, set: { model.mode = $0 })) {
                ForEach(WorkspaceMode.allCases) { mode in
                    Label(mode.label, systemImage: mode.icon).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Chat (⌘1), Code (⌘2), Agent (⌘3), Automations (⌘4) or Wanda (⌘5)")
        }

        ToolbarItem(placement: .principal) {
            if model.additionalProjects.isEmpty {
                Button {
                    model.chooseProject()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                        Text(model.project?.lastPathComponent ?? "No project")
                            .lineLimit(1)
                    }
                }
                .help(model.project?.path ?? "Open a project folder (⌘O)")
            } else {
                // Multi-folder session: the working set, with add/remove.
                Menu {
                    Section("Working folders") {
                        if let project = model.project {
                            Label(project.lastPathComponent, systemImage: "folder.fill")
                        }
                        ForEach(model.additionalProjects, id: \.standardizedFileURL) { extra in
                            Button {
                                model.removeFolder(extra)
                            } label: {
                                Label("Remove \(extra.lastPathComponent)", systemImage: "folder.badge.minus")
                            }
                        }
                    }
                    Divider()
                    Button("Add Folder…") { model.addFolder() }
                    Button("Open Another Project…") { model.chooseProject() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.badge.plus")
                        Text(model.project?.lastPathComponent ?? "No project")
                            .lineLimit(1)
                        Text("+\(model.additionalProjects.count)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.borderlessButton)
                .help("Folders the agent works across")
            }
        }

        ToolbarItem {
            ModelMenu()
        }

        ToolbarItem {
            if model.mode != .wanda { PresetMenu() }
        }

        // Keep computer awake: click to turn it on or off; the menu keeps the display on too.
        ToolbarItem {
            Menu {
                Toggle("Keep Computer Awake", isOn: Binding(get: { model.config.keepComputerAwake },
                                                            set: { model.transport.setKeepComputerAwake($0) }))
                Toggle("Keep the Display On Too", isOn: Binding(get: { model.config.keepDisplayAwake },
                                                               set: { model.transport.setKeepComputerAwake(model.config.keepComputerAwake || $0, display: $0) }))
            } label: {
                Label("Keep Awake", systemImage: model.config.keepComputerAwake ? "cup.and.saucer.fill" : "cup.and.saucer")
            } primaryAction: {
                model.transport.setKeepComputerAwake(!model.config.keepComputerAwake)
            }
            .tint(model.config.keepComputerAwake ? .orange : nil)
            .help(model.config.keepComputerAwake
                  ? "Keep computer awake is on\(model.config.keepDisplayAwake ? ", display included" : "") — click to let the Mac sleep again (/awake off)"
                  : "Keep computer awake: click so the Mac doesn't sleep until you turn it off (/awake on)")
        }

        // The vault and the layout switch, folded into one menu: both are also in the menus with keys of their own.
        ToolbarItem {
            Menu {
                Button {
                    model.showVault = true
                } label: {
                    Label("Credentials Vault…", systemImage: "key.horizontal")
                }
                Button {
                    model.showKnowledge = true
                } label: {
                    Label("Knowledge Packs…", systemImage: "books.vertical")
                }
                .help("What your private models should know and do, shared with Periscope (⇧⌘J)")
                .help("API keys and passwords the agent can use without seeing them (⇧⌘K)")
                Button {
                    model.toggleVSCodeLayout()
                } label: {
                    Label(model.config.windowLayout == .vscode ? "Chat-First Layout" : "VS Code Layout",
                          systemImage: model.config.windowLayout == .vscode ? "text.bubble" : "rectangle.split.3x1")
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .help("The credentials vault (⇧⌘K) and the window layout (⌥⌘L)")
        }

        // The side panels, as toggles: each shows whether its panel is open.
        ToolbarItem {
            ControlGroup {
                Toggle(isOn: Binding(get: { model.showDevicePane }, set: { if $0 != model.showDevicePane { model.toggleDevicePane() } })) {
                    Label("Device", systemImage: "iphone")
                }
                .help(model.showDevicePane ? "Hide the Device pane (⇧⌘D)"
                      : "Show the Device pane (⇧⌘D): an iOS simulator's or Android device's screen, live — click it to tap")
                Toggle(isOn: Binding(get: { model.showChangedFiles }, set: { if $0 != model.showChangedFiles { model.toggleChangedFiles() } })) {
                    Label("Changed Files", systemImage: "doc.badge.gearshape")
                }
                .disabled(model.mode == .automations)
                .help(model.showChangedFiles ? "Hide the changed files (⇧⌘E)"
                      : "Show the changed files (⇧⌘E): every file the agent created, edited or deleted in this chat")
                Toggle(isOn: Binding(get: { model.config.planPanelOpen && !model.showQueuePanel }, set: { _ in model.togglePlan() })) {
                    Label("Plan", systemImage: "checklist")
                }
                .help(model.config.planPanelOpen && !model.showQueuePanel ? "Hide the plan (⇧⌘P)" : "Show the plan (⇧⌘P)")
                Toggle(isOn: Binding(get: { model.showQueuePanel }, set: { model.showQueuePanel = $0 })) {
                    Label("Task Queue", systemImage: model.transport.queueRunningNow
                          ? "play.circle.fill" : "list.bullet.rectangle")
                }
                .help("Task queue (⇧⌘U) — queue up work and let the harness run it unattended")
            }
            .toggleStyle(.button)
        }
        // (No Stop here: it came and went with every turn, shifting the toolbar, and the composer's stop button,
        // the sidebar row, Active Agents and ⌘. all stop the turn.)
    }

    /// The banner's "Sign in to AWS…": the AWS sign-in behind a Bedrock route ran out. Sign the same
    /// profile in again (the browser opens), then the next message just works.
    private func signInToAWS(_ profile: String) {
        guard !signingInToAWS else { return }
        let region = model.config.providers.first { $0.kind == .bedrock && ($0.awsProfile ?? AWSSignIn.defaultProfile) == profile }?.awsRegion
        signingInToAWS = true
        model.transport.banner = "Finish signing in to AWS in the browser window that just opened…"
        model.transport.awsSignInProfile = profile
        Task {
            let result = await AWSAccounts.signInAgain(profile: profile, region: region)
            signingInToAWS = false
            if result.succeeded {
                model.transport.banner = nil
                model.transport.broadcast("Signed in to AWS again (profile “\(profile)”). Send your message again to carry on.")
            } else {
                model.transport.banner = result.message
                model.transport.awsSignInProfile = profile
            }
        }
    }

    @ViewBuilder
    private var banner: some View {
        if let message = model.transport.banner {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(message)
                    .font(.callout)
                    .lineLimit(2)
                Spacer()
                if !model.config.isConfigured {
                    Button("Set Up…") {
                        model.transport.banner = nil
                        model.showWizard = true
                    }
                    .controlSize(.small)
                }
                if let profile = model.transport.awsSignInProfile {
                    Button(signingInToAWS ? "Signing in…" : "Sign in to AWS…") { signInToAWS(profile) }
                        .controlSize(.small)
                        .disabled(signingInToAWS)
                        .help("Opens your browser to sign in to AWS again; your next message then goes through.")
                }
                Button {
                    model.transport.banner = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.errorTint.opacity(0.4)))
            .shadow(radius: 8, y: 2)
            .padding(12)
            .frame(maxWidth: 620)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

// MARK: - Toolbar menus

private struct ModelMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let session = model.selectedSession
        let route = model.config.storedRoute(for: session?.id)
        ModelPickerButton(sessionID: session?.id) {
            Label(session?.person?.displayName ?? route?.displayName ?? "No model",
                  systemImage: session?.person != nil ? "person.fill" : "cpu")
                .labelStyle(.titleAndIcon)
        }
        .fixedSize()
        .help(route.map { "This chat: \($0.displayLabel(resolvedModel: model.transport.effective($0).model).combined)" }
              ?? "No model configured")
    }
}

private struct PresetMenu: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingFullAccess = false

    var body: some View {
        Menu {
            Section("Every chat, open ones included") {
                ForEach(PermissionPreset.allCases, id: \.self) { preset in
                    Button {
                        if preset == .fullAccess {
                            confirmingFullAccess = true
                        } else {
                            model.transport.applyPreset(preset)
                        }
                    } label: {
                        if current == preset {
                            Label(preset.label, systemImage: "checkmark")
                        } else {
                            Text(preset.label)
                        }
                    }
                }
            }
        } label: {
            Label(current.label, systemImage: current.icon)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .tint(current == .fullAccess ? .red : nil)
        .help(current.detail)
        .alert("Turn on full access?", isPresented: $confirmingFullAccess) {
            Button("Cancel", role: .cancel) {}
            Button("Enable Full Access", role: .destructive) {
                model.transport.applyPreset(.fullAccess)
            }
        } message: {
            Text("""
            Every chat — the ones already open included — writes files, runs commands, and uses plugins, \
            devices, model servers, paid integrations and "ask first" vault credentials without asking, \
            anywhere your user account can reach. Questions already waiting are answered yes.
            """)
        }
    }

    /// The open chat's preset when there is one — that is what is actually in
    /// force — otherwise the default for new chats.
    private var current: PermissionPreset {
        model.selectedSession?.preset ?? model.config.asPreset
    }
}
