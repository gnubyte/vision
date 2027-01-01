import AppKit
import SwiftUI
@preconcurrency import ScreenCaptureKit
import VisionHarnessCore

// MARK: - Screenshot mode
//
// `Vision --snapshot <folder>` opens the real app over a made-up workspace — a demo project, a few chats, a set of
// model routes — and saves each scene as a PNG at 2x: the chat with an agent's work, code mode, the setup wizard and
// Settings ▸ AI Models. The README's pictures come from here.
//
// It never touches the user's own things. Before anything reads a setting or a path, the launcher points
// `IsolatedRun` at a new throwaway folder: the settings file, the data folder and the home folder the app reads are
// inside it, Keychain items stay in memory, and the old-name migration doesn't run. Shells it starts get that folder
// as HOME. The folder is deleted when the app quits.
//
// Pictures are taken with ScreenCaptureKit's own-process capture (macOS 14.4+), which needs no Screen Recording
// permission, and fall back to drawing the window's views (`cacheDisplay`).
//
//   --snapshot <folder>         where the PNGs go (or VISION_SNAPSHOT_DIR)
//   --snapshot-scenes a,b       only these scenes (chat, wanda, code, code-agent, code-narrow, chat-new, prompt-history,
//                               setup, settings-models, settings-models-subagents, settings-models-single,
//                               settings-general, settings-turn-cap, code-focus, code-vscode, chat-steering,
//                               composer-history, settings-themes, theme-picker, mode-hop, goal-screenshot,
//                               goal-clip, plan-line, plan-done, goal-screenshot-large)
//   --snapshot-theme <id>       draw every scene in this colour theme (an id from ThemeCatalog)
//   --snapshot-live <profile>   run the chat for real first, on Amazon Bedrock with this AWS profile, and save what
//                               happened as chat-transcript.json (the seeded chat is made from such a run)
//   --snapshot-region <region>  the live run's Region (default us-west-2)
//   --snapshot-model <id>       the live run's model (default global.anthropic.claude-sonnet-5-5)

@MainActor
enum Snapshot {
    enum Scene: String, CaseIterable, Sendable {
        case chat, wanda, wandaControl = "wanda-control", code, setup
        case models = "settings-models"
        /// The same page when only the primary allows subagents: they run on its own provider, with another model.
        case modelsSubagents = "settings-models-subagents"
        /// The same page with one model in the list.
        case modelsSingle = "settings-models-single"
        /// Code mode with no file open: the editor pane is away and the agent has the room.
        case codeAgent = "code-agent"
        /// A hands-free Wanda call attached to the visible Code chat, with mute and End Call controls.
        case codeCall = "code-call"
        /// The prompt history, opened on the main chat, with one prompt unfolded.
        case history = "prompt-history"
        /// A brand-new chat: the starter and the composer, before anything is asked.
        case newChat = "chat-new"
        /// Code mode in a small window with a file open: the tightest the panes get.
        case codeNarrow = "code-narrow"
        /// Settings ▸ General.
        case general = "settings-general"
        /// Settings ▸ General ▸ Voice, with local dictation and speech selected.
        case voice = "settings-voice"
        /// Wanda's wake phrases, spoken updates and configurable microphone shortcuts.
        case settingsWanda = "settings-wanda"
        /// Further down in it: how the agent answers, with the turn cap switched on.
        case turnCap = "settings-turn-cap"
        /// Code mode as it opens by default: the conversation alone, the tree, editor and terminal a key away.
        case codeFocus = "code-focus"
        /// Code mode's VS Code layout: activity bar, explorer, tabbed editor, terminal panel, the agent on the
        /// right, the status bar.
        case codeVSCode = "code-vscode"
        /// A turn at work with two messages sent into it: one the agent has read, one waiting for its next step.
        case chatSteering = "chat-steering"
        /// The composer walking the prompt history (⌃↑).
        case composerHistory = "composer-history"
        /// Settings ▸ Themes: every colour theme, calm to unhinged.
        case themes = "settings-themes"
        /// The VS Code-style theme picker (⌃⌘T), previewing a theme on the chat behind it.
        case themePicker = "theme-picker"
        /// Agent mode, then Code mode, then the main chat opened from outside them (as the Active Agents list does):
        /// it opens in its own mode, at its last row.
        case modeHop = "mode-hop"
        /// A finished goal's picture in the chat, and the offer to take one above the composer.
        case goalShot = "goal-screenshot"
        /// A finished goal's clip in the chat: its first frame, a play mark and its length.
        case goalClip = "goal-clip"
        /// A long job at work: its ticked steps in the chat, and the step it is on above the composer.
        case planLine = "plan-line"
        /// The same job finished, every step ticked.
        case planDone = "plan-done"
        /// The picture of `goal-screenshot` opened in its popup. Last: nothing closes the popup again.
        case goalShotLarge = "goal-screenshot-large"
    }

    /// The rows the `chat-steering`, `goal-screenshot` and `goal-clip` scenes added to the main chat, from this index
    /// on (taken away again after).
    private static var stagedRowsFrom: Int?

    /// The main chat's rows and plan as they were before a `plan-…` scene changed them (put back after).
    private static var planBefore: (entries: [ChatEntry], todos: [TodoItem])?

    /// The model list as it was before a scene changed it (put back after).
    private static var routesBefore: [ProviderProfile]?
    private static var wandaRouteBefore: String?

    /// The small window the `code-narrow` scene uses.
    static let narrowWindowSize = NSSize(width: 980, height: 640)

    struct Live: Equatable, Sendable {
        var profile: String
        var region = "us-west-2"
        var model = "global.anthropic.claude-sonnet-5-5"
    }

    struct Options: Equatable, Sendable {
        var output: URL
        var scenes: [Scene] = Scene.allCases
        var live: Live?
        /// The colour theme every scene is drawn in (nil: the default).
        var theme: String?
    }

    /// The window's content size, in points; the PNGs are twice that.
    static let windowSize = NSSize(width: 1440, height: 900)

    private(set) static var options: Options?
    private(set) static var root: URL?
    /// The chat the live run made (nil: the seeded one).
    private static var liveChatID: String?
    private static var driving = false
    private static var inputBlocker: Any?
    private static var notes: [String] = []
    /// The app's own settings domain, and the keys it held before this run (AppKit writes a window frame or two
    /// there; they are taken out again on the way out). Nil when the domain didn't exist.
    private static var standardDomain = ""
    private static var standardKeysBefore: Set<String>?

    static var isActive: Bool { options != nil }

    // MARK: Command line

    /// What the command line asks for; nil for a normal launch.
    nonisolated static func options(arguments: [String], environment: [String: String]) -> Options? {
        var output = environment["VISION_SNAPSHOT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        var scenes: [Scene]?
        var live: Live?
        var region: String?
        var model: String?
        var theme: String?
        var index = 1
        func value() -> String? {
            index += 1
            return index < arguments.count ? arguments[index] : nil
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--snapshot": output = value()
            case "--snapshot-scenes":
                scenes = value()?.split(separator: ",").compactMap { Scene(rawValue: String($0).trimmingCharacters(in: .whitespaces)) }
            case "--snapshot-live": live = value().map { Live(profile: $0) }
            case "--snapshot-region": region = value()
            case "--snapshot-model": model = value()
            case "--snapshot-theme": theme = value()
            default: break
            }
            index += 1
        }
        guard let output, !output.isEmpty else { return nil }
        if let region, live != nil { live?.region = region }
        if let model, live != nil { live?.model = model }
        let folder = URL(fileURLWithPath: (output as NSString).expandingTildeInPath, isDirectory: true)
        return Options(output: folder.standardizedFileURL, scenes: scenes?.isEmpty == false ? scenes! : Scene.allCases,
                       live: live, theme: theme)
    }

    // MARK: Before the app starts

    /// Move every setting, path and secret the app uses into a new throwaway folder, then fill it with the demo
    /// workspace. Runs before anything else reads one; stops the app if the move didn't take.
    static func prepare(_ options: Options) {
        let fileManager = FileManager.default
        if let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
               .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            fail("\(AppIdentity.name) is open; quit it first (both would share its window settings)")
        }
        // The real path (/private/var/…, not the /var link): paths read back from the disk then start with it.
        let temporary = fileManager.temporaryDirectory
        let real = temporary.withUnsafeFileSystemRepresentation { path -> String? in
            guard let path, let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let root = URL(fileURLWithPath: real ?? temporary.path, isDirectory: true)
            .appendingPathComponent("vision-snapshot-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: options.output, withIntermediateDirectories: true)
        } catch {
            fail("could not make the folders: \(error.localizedDescription)")
        }
        setenv(IsolatedRun.environmentVariable, root.path, 1)
        // The first read settles it for the whole run: it must be the throwaway folder, or nothing goes ahead.
        guard IsolatedRun.root?.path == root.standardized.path,
              let home = IsolatedRun.home,
              AppPaths.support.path.hasPrefix(root.standardized.path + "/") else {
            fail("the isolated folder did not take; nothing of the user's was touched")
        }
        Self.root = root
        Self.options = options

        // AppKit keeps window frames and restorable state in the app's own settings domain; ask it not to, and note
        // what is there now so anything it adds anyway can be taken out when the app quits.
        standardDomain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        standardKeysBefore = UserDefaults.standard.persistentDomain(forName: standardDomain).map { Set($0.keys) }
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false,
                                                  "ApplePersistenceIgnoreState": true])

        // Shells the app starts (the terminal, the agent's commands) get the throwaway home and a plain zsh.
        try? fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        let zshrc = """
            PROMPT='%F{green}%1~%f %# '
            path=(/opt/homebrew/bin(N) /usr/local/bin(N) $path)

            """
        try? zshrc.write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        if options.live != nil {
            // The live run signs in with the user's AWS CLI profile: point the CLI at their files (read only).
            let aws = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".aws", isDirectory: true)
            setenv("AWS_CONFIG_FILE", aws.appendingPathComponent("config").path, 1)
            setenv("AWS_SHARED_CREDENTIALS_FILE", aws.appendingPathComponent("credentials").path, 1)
        }
        setenv("HOME", home.path, 1)
        setenv("ZDOTDIR", home.path, 1)
        setenv("SHELL", "/bin/zsh", 1)
        // An app opened from Finder has no Homebrew on its PATH; the demo's `python3` may live there.
        let path = ["/opt/homebrew/bin", "/usr/local/bin"].filter { fileManager.fileExists(atPath: $0) }
            + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var seen = Set<String>()
        setenv("PATH", path.filter { seen.insert($0).inserted }.joined(separator: ":"), 1)
        unsetenv("HISTFILE")

        SnapshotSeed.install(home: home, live: options.live)
    }

    /// The run is over (or the app is quitting early): the throwaway folder goes, and so does anything AppKit added
    /// to the app's own settings domain.
    static func cleanUp() {
        guard let root else { return }
        try? FileManager.default.removeItem(at: root)
        Self.root = nil
        let after = UserDefaults.standard.persistentDomain(forName: standardDomain) ?? [:]
        if let before = standardKeysBefore, !before.isEmpty {
            for key in after.keys where !before.contains(key) { UserDefaults.standard.removeObject(forKey: key) }
        } else {
            // Nothing was there before this run: the whole domain goes. (The preferences daemon may still leave an
            // empty settings file behind; it holds no keys.)
            UserDefaults.standard.removePersistentDomain(forName: standardDomain)
        }
        UserDefaults.standard.synchronize()
    }

    // MARK: Scenes

    /// Show each scene, save its picture, quit. Called once the main window is up.
    static func drive(_ model: AppModel) async {
        guard let options, !driving else { return }
        driving = true
        // Unattended (CI): a run that hangs ends instead of holding the machine.
        let limit: TimeInterval = options.live == nil ? 180 : 25 * 60
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) {
            MainActor.assumeIsolated {
                cleanUp()
                fail("gave up after \(Int(limit)) s")
            }
        }
        // Nobody works in this window: keys and clicks meant for another app while it is in front go nowhere (the
        // terminal it opens must never take someone's typing).
        inputBlocker = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .scrollWheel,
        ]) { _ in nil }
        NSApp.appearance = NSAppearance(named: .darkAqua)
        guard let window = await mainWindow() else { fail("the main window never appeared") }
        window.isRestorable = false
        stopAutosaving(window)
        window.setContentSize(windowSize)
        window.center()
        await pause(1.5)

        if let live = options.live {
            await runLive(model, live, output: options.output)
        }
        if let theme = options.theme {
            model.config.themeID = theme
            await pause(1.0)
        }

        for scene in options.scenes {
            await stage(scene, model, window: window)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            await pause(scene == .code || scene == .codeVSCode ? 3.0 : 1.5)
            let file = options.output.appendingPathComponent("\(scene.rawValue).png")
            do {
                let image = try await capture(window)
                try png(image, points: window.frame.size).write(to: file, options: .atomic)
                note("\(scene.rawValue): \(image.width)x\(image.height) → \(file.path)")
            } catch {
                note("\(scene.rawValue): FAILED — \(error.localizedDescription)")
            }
            if scene == .wandaControl {
                if let panel = NSApp.windows.first(where: {
                    $0 is NSPanel && $0.title == "Wanda Status" && $0.isVisible
                }) {
                    do {
                        let image = try await capture(panel)
                        let overlayFile = options.output.appendingPathComponent("wanda-overlay.png")
                        try png(image, points: panel.frame.size).write(to: overlayFile, options: .atomic)
                        note("wanda-overlay: \(image.width)x\(image.height) at \(panel.frame.origin) → \(overlayFile.path)")
                    } catch {
                        note("wanda-overlay: FAILED — \(error.localizedDescription)")
                    }
                } else {
                    note("wanda-overlay: FAILED — the real panel is not visible")
                }
            }
            await unstage(scene, model, window: window)
            await pause(0.8)
        }

        let summary = notes.joined(separator: "\n") + "\n"
        try? summary.write(to: options.output.appendingPathComponent("snapshot.log"), atomically: true, encoding: .utf8)
        FileHandle.standardError.write(Data(summary.utf8))
        // Quit without AppKit's goodbye: it would save the window's frame and split widths in the app's own settings
        // domain after anything here could take them out again. Nothing of this run needs saving.
        for terminal in model.code.terminals { terminal.terminate() }
        ProcessManager.shared.stopAll()
        // AppKit saves frames a moment after they change, and settings reach the preferences daemon asynchronously:
        // put the window away, let its last saves land, take them out, and let that land too.
        stopAutosaving(window)
        window.orderOut(nil)
        await pause(1.5)
        cleanUp()
        await pause(1.0)
        exit(0)
    }

    private static func stage(_ scene: Scene, _ model: AppModel, window: NSWindow) async {
        let chatID = liveChatID ?? SnapshotSeed.mainChatID
        switch scene {
        case .chat:
            model.mode = .chat
            showMainChat(chatID, model)
            model.config.planPanelOpen = true
        case .wanda:
            model.config.planPanelOpen = false
            // The all-local voice state in the picture; no microphone or speech is started by snapshot mode.
            UserDefaults.standard.set(DictationEngine.tinyASR.rawValue, forKey: DictationSettings.engineKey)
            UserDefaults.standard.set(SpeechVoiceEngine.pocketTTS.rawValue, forKey: ReadAloudSettings.engineKey)
            model.config.wandaReadReplies = true
            let local = ProviderProfile(kind: .openAICompat, name: "Atomic Qwen4", baseURL: "http://127.0.0.1:3829/v1",
                                        model: "atomic/qwen4-unsloth-text", isPrivate: true)
            routesBefore = model.config.providers
            wandaRouteBefore = model.config.wandaRoute
            if !model.config.providers.contains(where: { $0.routeID == local.routeID }) {
                model.config.providers.append(local)
            }
            model.config.wandaRoute = local.routeID
            model.mode = .wanda
        case .wandaControl:
            model.config.planPanelOpen = false
            model.mode = .chat
            showMainChat(chatID, model)
            // Drive the real nonactivating NSPanel over another workspace. Snapshot mode never starts a microphone,
            // a model turn, or a click; Wanda's own controller is hidden and cannot overwrite this staged state.
            WandaOverlayController.shared.setActions(stop: {}, interrupt: {}, open: {})
            WandaOverlayController.shared.update(.working(toolName: "mouse",
                                                          action: "Clicking New chat · keeping Stop available"))
        case .code:
            model.config.planPanelOpen = false
            // The picture of every pane at work: the tree and the editor on (code mode opens without them).
            model.config.windowLayout = .focus
            model.config.editorPane = .whenFileOpen
            model.code.showTree = true
            showMainChat(chatID, model)
            model.mode = .code
            // The file tree stands in for the chat list here.
            setSidebarCollapsed(true, in: window)
            if let project = model.project {
                for file in SnapshotSeed.codeSceneFiles {
                    model.code.reveal(project.appendingPathComponent(file))
                }
                await pause(1.0)
                // Again, now that the tree has loaded: the open file's folder unfolds.
                if let last = SnapshotSeed.codeSceneFiles.last { model.code.reveal(project.appendingPathComponent(last)) }
                arrangeCodeSplits(in: window)
                if model.code.terminals.isEmpty, model.code.newTerminal() != nil {
                    await pause(0.5)
                    arrangeCodeSplits(in: window)
                    await pause(1.0)
                    model.code.activeTerminal?.send("\u{0C}")
                    await pause(0.3)
                    model.code.activeTerminal?.send(SnapshotSeed.terminalCommand + "\r")
                }
                scrollEditor(in: window, toLineContaining: SnapshotSeed.codeSceneAnchor)
            }
        case .setup:
            model.mode = .chat
            model.config.planPanelOpen = false
            model.showWizard = true
        case .models:
            model.mode = .chat
            model.settingsTab = .models
            model.showSettings = true
        case .modelsSubagents:
            model.mode = .chat
            let config = model.config
            routesBefore = config.providers
            for worker in config.workerRoutes { config.setSubagentWorker(worker.routeID, false) }
            if let main = config.mainRoute {
                config.setSubagentWorker(main.routeID, true)
                config.setSubagentModel(main.routeID, "openai.gpt-oss-120b-1:0")
            }
            model.settingsTab = .models
            model.showSettings = true
        case .modelsSingle:
            model.mode = .chat
            routesBefore = model.config.providers
            if let main = model.config.mainRoute { model.config.providers = [main] }
            model.settingsTab = .models
            model.showSettings = true
        case .codeAgent:
            model.config.planPanelOpen = false
            model.config.editorPane = .whenFileOpen
            showMainChat(chatID, model)
            model.mode = .code
            setSidebarCollapsed(true, in: window)
            for buffer in model.code.buffers { model.code.closeBuffer(buffer.id) }
            model.code.terminalVisible = false
        case .codeCall:
            model.config.planPanelOpen = false
            model.config.editorPane = .hidden
            model.code.terminalVisible = false
            UserDefaults.standard.set(DictationEngine.tinyASR.rawValue, forKey: DictationSettings.engineKey)
            UserDefaults.standard.set(SpeechVoiceEngine.pocketTTS.rawValue, forKey: ReadAloudSettings.engineKey)
            showMainChat(chatID, model)
            model.mode = .code
            if let session = model.transport.sessions.first(where: { $0.id == chatID }) {
                model.chatVoice.stageForSnapshot(in: session, heard: "Summarize the next change in one sentence.")
            }
        case .history:
            model.mode = .chat
            model.config.planPanelOpen = false
            showMainChat(chatID, model)
            model.promptHistoryFocus = seedPromptHistory(chatID, model)
            model.openPromptHistory(chatID: chatID)
        case .newChat:
            model.mode = .chat
            model.config.planPanelOpen = false
            let fresh = model.newChat()
            model.select(fresh.id)
        case .modeHop:
            model.config.planPanelOpen = false
            model.mode = .agent
            try? await Task.sleep(nanoseconds: 300_000_000)
            model.mode = .code
            try? await Task.sleep(nanoseconds: 300_000_000)
            model.reveal(sessionID: chatID)
            if liveChatID == nil, let vm = model.transport.sessions.first(where: { $0.id == chatID }) {
                SnapshotSeed.restoreLiveState(of: vm)
            }
        case .codeNarrow:
            model.config.planPanelOpen = false
            model.config.editorPane = .whenFileOpen
            showMainChat(chatID, model)
            model.mode = .code
            window.setContentSize(narrowWindowSize)
            window.center()
            if let project = model.project, let last = SnapshotSeed.codeSceneFiles.last {
                model.code.reveal(project.appendingPathComponent(last))
            }
            model.code.terminalVisible = false
        case .general:
            model.mode = .chat
            model.settingsTab = .general
            model.showSettings = true
        case .voice, .settingsWanda:
            window.setContentSize(NSSize(width: 1440, height: 1_100))
            window.center()
            model.mode = .chat
            UserDefaults.standard.set(DictationEngine.tinyASR.rawValue, forKey: DictationSettings.engineKey)
            UserDefaults.standard.set(SpeechVoiceEngine.pocketTTS.rawValue, forKey: ReadAloudSettings.engineKey)
            model.settingsTab = .general
            model.showSettings = true
            await pause(0.8)
        case .turnCap:
            model.mode = .chat
            model.config.turnStepCap = AppConfig.suggestedTurnStepCap
            model.settingsTab = .general
            model.showSettings = true
            await pause(1.0)
            await scrollSettings(of: window, toFieldHolding: "\(AppConfig.suggestedTurnStepCap)")
        case .themes:
            model.mode = .chat
            model.settingsTab = .themes
            model.showSettings = true
        case .themePicker:
            model.mode = .chat
            model.config.planPanelOpen = false
            showMainChat(chatID, model)
            model.showThemePicker = true
            await pause(0.6)
            // Two steps down from the current theme: the window behind shows the one being previewed.
            model.previewThemeID = "neon-sunset"
        case .codeFocus:
            model.config.planPanelOpen = false
            model.config.windowLayout = .focus
            model.config.editorPane = .hidden
            model.code.showTree = false
            model.code.terminalVisible = false
            showMainChat(chatID, model)
            model.mode = .code
            setSidebarCollapsed(true, in: window)
        case .codeVSCode:
            model.config.planPanelOpen = false
            model.config.windowLayout = .vscode
            model.code.showTree = true
            showMainChat(chatID, model)
            model.mode = .code
            setSidebarCollapsed(true, in: window)
            if let project = model.project {
                for file in SnapshotSeed.codeSceneFiles {
                    model.code.reveal(project.appendingPathComponent(file))
                }
                await pause(1.0)
                if let last = SnapshotSeed.codeSceneFiles.last { model.code.reveal(project.appendingPathComponent(last)) }
                if model.code.terminals.isEmpty {
                    model.code.newTerminal()
                } else {
                    model.code.terminalVisible = true
                }
                await pause(0.5)
                arrangeCodeSplits(in: window)
                scrollEditor(in: window, toLineContaining: SnapshotSeed.codeSceneAnchor)
            }
        case .chatSteering:
            model.mode = .chat
            model.config.planPanelOpen = false
            showMainChat(chatID, model)
            if let vm = model.transport.sessions.first(where: { $0.id == chatID }) {
                stageSteering(vm)
            }
        case .planLine, .planDone:
            model.mode = .chat
            model.config.planPanelOpen = false
            showMainChat(chatID, model)
            if let vm = model.transport.sessions.first(where: { $0.id == chatID }) {
                stagePlan(vm, finished: scene == .planDone)
            }
        case .composerHistory:
            model.mode = .chat
            model.config.planPanelOpen = false
            showMainChat(chatID, model)
            _ = seedPromptHistory(chatID, model)
            await pause(0.5)
            // Two presses of ⌃↑: the chat's newest prompt, then the one before it.
            model.pendingHistorySteps = 2
        case .goalClip:
            model.mode = .chat
            model.config.planPanelOpen = false
            showMainChat(chatID, model)
            if let vm = model.transport.sessions.first(where: { $0.id == chatID }) {
                await stageGoalClip(vm, kept: model.transport.attachments)
            }
        case .goalShot, .goalShotLarge:
            model.mode = .chat
            model.config.planPanelOpen = false
            showMainChat(chatID, model)
            if let vm = model.transport.sessions.first(where: { $0.id == chatID }) {
                stageGoalShot(vm, kept: model.transport.attachments)
            }
            guard scene == .goalShotLarge else { break }
            await pause(1.5)
            // A click on the picture, which sits this far above the window's lower edge at the end of the chat.
            // Once it is there: on a busy machine it is read and decoded a while after the row shows.
            for _ in 0..<8 where window.attachedSheet == nil {
                click(NSPoint(x: 718, y: 376), in: window)
                await pause(1.0)
            }
            note("goal-screenshot-large: the popup is \(window.attachedSheet.map { "\($0.frame.size)" } ?? "not open")")
        }
    }

    /// The main chat as if a turn were at work with two messages sent into it — one the agent has read (it changed
    /// course), one still waiting for its next step. Only the chat's rows and flags: no turn runs.
    private static func stageSteering(_ vm: SessionVM) {
        stagedRowsFrom = vm.entries.count
        vm.running = true
        vm.acceptsSteering = true
        vm.appendSteer(id: "snapshot-steer-read", text: "Keep the old column order — only add the totals row at the bottom.")
        vm.markSteersRead(ids: ["snapshot-steer-read"])
        vm.appendMessage(.assistant, "Understood — the columns stay as they were; I'm adding just the totals row and running the tests again.")
        vm.startTool(id: "snapshot-steer-tool", name: "run_shell_command", preview: "python3 -m pytest -q")
        vm.appendSteer(id: "snapshot-steer-waiting", text: "And mention the totals row in the README when you're done.")
    }

    /// A click in the window itself (the app's own event queue drops clicks while scenes are shown).
    private static func click(_ point: NSPoint, in window: NSWindow) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            window.sendEvent(event)
        }
    }

    /// The main chat after a goal whose picture was taken, with the offer for the next one.
    private static func stageGoalShot(_ vm: SessionVM, kept: AttachmentStore) {
        stagedRowsFrom = vm.entries.count
        let goal = "Show the monthly report as a web page"
        vm.appendMessage(.user, "🎯 /goal \(goal)")
        vm.appendMessage(.assistant, "`report.html` lists every category with its total, and `style.css` gives it a dark look. The tests pass.")
        vm.note("✅ Goal complete after 1 round — elapsed 4m 12s.")
        vm.appendMessage(.user, GoalScreenshot.prompt)
        vm.appendMessage(.assistant, "The report page: five categories, each with its total for October.")
        vm.appendShots(WorkShots(goal: goal, subject: "report.html", pictures: [
            kept.reference(MessageAttachment(kind: .image, name: "report.png", data: samplePicture(scale: 5))),
        ]))
        vm.screenshotOffer = .init(goal: goal, reason: .files(["report.html", "style.css"]))
    }

    /// The main chat after a goal whose result moves, with the clip of it.
    private static func stageGoalClip(_ vm: SessionVM, kept: AttachmentStore) async {
        stagedRowsFrom = vm.entries.count
        let goal = "Make the ball bounce over the gaps"
        vm.appendMessage(.user, "🎯 /goal \(goal)")
        vm.appendMessage(.assistant, "The ball takes the first two gaps with a jump each and keeps its speed when it lands.")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-clip-\(UUID().uuidString.prefix(8)).mp4")
        do {
            try await DrawnClip.write(to: file, width: 960, height: 540, frames: 45) { drawBall($0, frame: $1) }
        } catch {
            note("goal-clip: no clip — \(error)")
        }
        guard let clip = kept.keep(fileAt: file, name: "Platformer.mp4", moving: true) else { return }
        vm.appendShots(WorkShots(goal: goal, subject: "Platformer", pictures: [clip]))
    }

    /// One frame of a small made-up game: a ball jumping over the gaps in the ground.
    nonisolated private static func drawBall(_ context: CGContext, frame: Int) {
        context.setFillColor(CGColor(red: 0.10, green: 0.13, blue: 0.22, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
        context.setFillColor(CGColor(red: 0.33, green: 0.62, blue: 0.42, alpha: 1))
        for left in [0, 360, 720] { context.fill(CGRect(x: left, y: 0, width: 280, height: 120)) }
        let height = abs(sin(Double(frame) / 45 * 2 * Double.pi)) * 170
        context.setFillColor(CGColor(red: 1.0, green: 0.62, blue: 0.25, alpha: 1))
        context.fillEllipse(in: CGRect(x: 120 + Double(frame) * 14, y: 120 + height, width: 64, height: 64))
    }

    /// The main chat with a long job in it: the plan, and each step ticked off where it was done. Only the chat's rows
    /// and flags: no turn runs.
    private static func stagePlan(_ vm: SessionVM, finished: Bool) {
        planBefore = (entries: vm.entries, todos: vm.todos)
        let steps = ["Read how the report is built", "Write the page's template", "Fill it with the month's totals",
                     "Style it for dark mode", "Check it in the browser"]
        func plan(done: Int) -> [TodoItem] {
            steps.enumerated().map { index, words in
                let status: TodoItem.Status = index < done ? .completed : (index == done ? .inProgress : .pending)
                return TodoItem(id: "\(index + 1)", content: words, status: status)
            }
        }
        vm.appendMessage(.user, "Turn the monthly report into a web page with a dark look.")
        vm.appendMessage(.assistant, "That is a few steps, so here is a plan. First, how the report is built.")
        vm.setTodos(plan(done: 0))
        vm.setTodos(plan(done: 1))
        vm.appendMessage(.assistant, "`report.py` makes the rows in one place, so the page can use the same ones. Now the template.")
        vm.setTodos(plan(done: 2))
        if finished {
            vm.appendMessage(.assistant, "The template renders. Filling it, then the dark colours.")
            vm.setTodos(plan(done: 4))
            vm.appendMessage(.assistant, "`report.html` lists every category with its total, on a dark background. It opens in the browser as it should, and the tests pass.")
            vm.setTodos(plan(done: 5))
        } else {
            vm.running = true
            vm.appendMessage(.assistant, "The template renders. Next it gets the month's totals.")
            vm.startTool(id: "snapshot-plan-tool", name: "run_shell_command", preview: "python3 -m ledger report --html")
        }
    }

    private static func unstagePlan(_ model: AppModel) {
        let chatID = liveChatID ?? SnapshotSeed.mainChatID
        guard let before = planBefore, let vm = model.transport.sessions.first(where: { $0.id == chatID }) else { return }
        vm.running = false
        vm.planIsCurrent = false
        vm.entries = before.entries
        vm.todos = before.todos
        planBefore = nil
    }

    /// Take the rows and flags of the `chat-steering`, `goal-screenshot` and `goal-clip` scenes away again.
    private static func unstageRows(_ model: AppModel) {
        let chatID = liveChatID ?? SnapshotSeed.mainChatID
        guard let from = stagedRowsFrom, let vm = model.transport.sessions.first(where: { $0.id == chatID }) else { return }
        if from < vm.entries.count { vm.entries.removeSubrange(from...) }
        vm.running = false
        vm.acceptsSteering = false
        vm.screenshotOffer = nil
        stagedRowsFrom = nil
    }

    /// A few prompts for the main chat's history (the seeded chat has none on record), one of them carrying a
    /// picture and a file. Returns the one to unfold.
    private static func seedPromptHistory(_ chatID: String, _ model: AppModel) -> String? {
        let store = model.transport.promptHistory
        if let existing = store.records(inChat: chatID).last(where: { $0.attachmentFiles?.isEmpty == false }) {
            return existing.id
        }
        let title = model.transport.sessions.first { $0.id == chatID }?.title ?? "Chat"
        let kept = model.transport.attachments
        let picture = kept.reference(MessageAttachment(kind: .image, name: "report-before.png", data: samplePicture()))
        let notes = kept.reference(MessageAttachment(kind: .file, name: "categories.csv",
                                                     data: Data("category,total\nfood,412.50\nrent,1800.00\n".utf8)))
        let now = Date()
        let served = "qwen3.8-flash-next"
        store.add(.init(chatID: chatID, chatTitle: title, mode: .code, text: SnapshotSeed.prompt,
                        at: now.addingTimeInterval(-5_400), duration: 312, outcome: .completed(evidence: 2),
                        changedFiles: ["report.py", "test_report.py"], model: served))
        let focus = store.add(.init(chatID: chatID, chatTitle: title, mode: .code,
                                    text: "The totals in this screenshot look off by a row. Compare them with the attached CSV and fix the report.",
                                    at: now.addingTimeInterval(-2_700), duration: 148, outcome: .completed(evidence: 1),
                                    changedFiles: ["report.py"], attachments: [picture.name, notes.name],
                                    model: served, attachmentFiles: [picture, notes]))
        store.add(.init(chatID: chatID, chatTitle: title, mode: .code, text: "Why does the by-category view sort by name and not by amount?",
                        at: now.addingTimeInterval(-900), duration: 11, outcome: .completed(evidence: 0), model: served))
        store.add(.init(chatID: chatID, chatTitle: title, mode: .code, text: "Run the whole test suite once more.",
                        at: now.addingTimeInterval(-240), duration: 37, outcome: .stopped, model: served))
        return focus.id
    }

    /// A small made-up picture: a table of rows on a card. `scale`: pixels a point.
    private static func samplePicture(scale: Int = 1) -> Data {
        let size = NSSize(width: 480, height: 300)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return Data() }
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.15, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(calibratedWhite: 0.2, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 24, y: 24, width: 432, height: 252), xRadius: 12, yRadius: 12).fill()
        for row in 0..<5 {
            NSColor(calibratedWhite: row == 0 ? 0.75 : 0.45, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 48, y: 232 - row * 42, width: 220, height: 14), xRadius: 5, yRadius: 5).fill()
            NSColor(calibratedRed: 0.3, green: 0.6, blue: 1, alpha: row == 0 ? 0 : 0.9).setFill()
            NSBezierPath(roundedRect: NSRect(x: 340, y: 232 - row * 42, width: 92, height: 14), xRadius: 5, yRadius: 5).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    /// Open the chat the pictures are about; the seeded one gets back what a stored chat doesn't keep.
    private static func showMainChat(_ chatID: String, _ model: AppModel) {
        model.select(chatID)
        if liveChatID == nil, let vm = model.transport.sessions.first(where: { $0.id == chatID }) {
            SnapshotSeed.restoreLiveState(of: vm)
        }
    }

    private static func unstage(_ scene: Scene, _ model: AppModel, window: NSWindow) async {
        switch scene {
        case .setup: model.showWizard = false
        case .models, .general, .voice, .settingsWanda, .themes: model.showSettings = false
        case .modelsSubagents, .modelsSingle:
            model.showSettings = false
            if let routes = routesBefore { model.config.providers = routes }
            routesBefore = nil
        case .turnCap:
            model.showSettings = false
            model.config.turnStepCap = nil
        case .themePicker:
            model.showThemePicker = false
            model.previewThemeID = nil
        case .newChat: break
        case .modeHop: model.mode = .chat
        case .wanda:
            if let routes = routesBefore { model.config.providers = routes }
            model.config.wandaRoute = wandaRouteBefore
            routesBefore = nil
            wandaRouteBefore = nil
            model.mode = .chat
        case .wandaControl:
            WandaOverlayController.shared.hide()
            WandaOverlayController.shared.setActions()
            model.mode = .chat
        case .codeNarrow:
            model.mode = .chat
            window.setContentSize(windowSize)
            window.center()
        case .code, .codeAgent, .codeFocus:
            model.mode = .chat
            setSidebarCollapsed(false, in: window)
        case .codeCall:
            model.chatVoice.stop()
            model.mode = .chat
        case .codeVSCode:
            model.config.windowLayout = .focus
            model.mode = .chat
            setSidebarCollapsed(false, in: window)
        case .history: model.showPromptHistory = false
        case .chat: break
        case .chatSteering, .goalShot, .goalShotLarge, .goalClip: unstageRows(model)
        case .planLine, .planDone: unstagePlan(model)
        case .composerHistory:
            // Back past the newest prompt: the box holds what it held before.
            model.pendingHistorySteps = -10
            await pause(0.3)
        }
    }

    // MARK: The live run

    /// Ask the agent for real, in the demo project, and keep what happened (the seeded chat is made from it).
    private static func runLive(_ model: AppModel, _ live: Live, output: URL) async {
        guard let project = model.project else { note("live: no project open"); return }
        copyProject(project, to: output.appendingPathComponent("project-before", isDirectory: true))
        let vm = model.newChat()
        liveChatID = vm.id
        let started = Date()
        model.send(SnapshotSeed.prompt, in: vm)
        var sawRunning = false
        while Date().timeIntervalSince(started) < 20 * 60 {
            // Answered as a careful person would: yes to work inside the demo project, no to anything else.
            for gate in vm.pendingGates {
                let allow = mayAllow(gate.detail, project: project)
                note("live: \(allow ? "allowed" : "refused") \(gate.name) — \(gate.detail)")
                model.transport.answerGate(sessionID: vm.id, gateID: gate.id, allow: allow)
            }
            if vm.running { sawRunning = true }
            if sawRunning, !vm.running { break }
            if !sawRunning, Date().timeIntervalSince(started) > 30 { break }
            await pause(0.5)
        }
        note("live: finished in \(Int(Date().timeIntervalSince(started))) s, \(vm.entries.count) rows, running: \(vm.running)")
        let transcript = SnapshotTranscript(from: vm, started: started)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(transcript) {
            try? data.write(to: output.appendingPathComponent("chat-transcript.json"), options: .atomic)
        }
        // The project as the agent left it, for the seeded code scene (assets/screenshots/seed-from-live-run.py).
        copyProject(project, to: output.appendingPathComponent("project-after", isDirectory: true))
    }

    private static func copyProject(_ project: URL, to copy: URL) {
        try? FileManager.default.removeItem(at: copy)
        try? FileManager.default.copyItem(at: project, to: copy)
        try? FileManager.default.removeItem(at: copy.appendingPathComponent(".git"))
    }

    /// Whether the live run says yes to a permission question: only when every path it names is inside the
    /// project or the system's scratch folder (/tmp, /dev/null), and it doesn't reach for the network, a remote or
    /// root.
    nonisolated static func mayAllow(_ detail: String, project: URL) -> Bool {
        let lowered = detail.lowercased()
        for word in ["sudo", "git push", "curl ", "wget ", "ssh ", "scp ", "open "] where lowered.contains(word) {
            return false
        }
        let root = project.standardizedFileURL.path
        let tokens = detail.split { " \t\n'\"=;|&()<>`".contains($0) }.map(String.init)
        for token in tokens where token.hasPrefix("/") || token.hasPrefix("~") || token.hasPrefix("$")
            || token.split(separator: "/").contains("..") {
            let scratch = ["/tmp/", "/private/tmp/"].contains { token.hasPrefix($0) } && !token.contains("..")
                || ["/dev/null", "/dev/stdout", "/dev/stderr"].contains(token)
            guard scratch || token == root || token.hasPrefix(root + "/") else { return false }
        }
        return true
    }

    // MARK: Pictures

    enum CaptureError: LocalizedError {
        case noWindow, noImage
        var errorDescription: String? {
            switch self {
            case .noWindow: "the window is not in the list of this app's windows"
            case .noImage: "the window could not be drawn"
            }
        }
    }

    /// The window as it is on screen, with an attached sheet over it.
    static func capture(_ window: NSWindow) async throws -> CGImage {
        if #available(macOS 14.4, *) {
            do {
                // The capture includes the window's sheet.
                return try await screenCapture(window)
            } catch {
                note("ScreenCaptureKit could not take the window (\(error.localizedDescription)); drawing it instead")
            }
        }
        let base = try drawn(window)
        guard let sheet = window.attachedSheet else { return base }
        return composite(base, frame: window.frame, sheet: try drawn(sheet), sheetFrame: sheet.frame) ?? base
    }

    /// ScreenCaptureKit's capture of one of this app's own windows: what is on screen, materials and all. Needs no
    /// Screen Recording permission.
    @available(macOS 14.4, *)
    private static func screenCapture(_ window: NSWindow) async throws -> CGImage {
        let content = try await SCShareableContent.currentProcess
        guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw CaptureError.noWindow
        }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let configuration = SCStreamConfiguration()
        // At the display's own scale: on a 1x display (a CI runner) a 2x canvas leaves the window in one corner.
        let scale = max(1, window.backingScaleFactor)
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    /// The window's views drawn into a bitmap at 2x (no compositor: materials come out flat).
    private static func drawn(_ window: NSWindow) throws -> CGImage {
        guard let view = window.contentView?.superview ?? window.contentView else { throw CaptureError.noImage }
        let bounds = view.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2),
                                         pixelsHigh: Int(bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { throw CaptureError.noImage }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        guard let image = rep.cgImage else { throw CaptureError.noImage }
        return image
    }

    /// The sheet drawn over its window where it sits, with a shadow.
    static func composite(_ base: CGImage, frame: NSRect, sheet: CGImage, sheetFrame: NSRect) -> CGImage? {
        guard frame.width > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let scale = CGFloat(base.width) / frame.width
        context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        let rect = CGRect(x: (sheetFrame.minX - frame.minX) * scale, y: (sheetFrame.minY - frame.minY) * scale,
                          width: sheetFrame.width * scale, height: sheetFrame.height * scale)
        context.setShadow(offset: CGSize(width: 0, height: -8 * scale), blur: 30 * scale,
                          color: NSColor.black.withAlphaComponent(0.55).cgColor)
        context.draw(sheet, in: rect)
        return context.makeImage()
    }

    /// PNG bytes, marked with the window's size in points (so it opens at its real size).
    static func png(_ image: CGImage, points: NSSize) throws -> Data {
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = points
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CaptureError.noImage }
        return data
    }

    /// Code mode's panes at the widths a person would drag them to: a narrow file tree, the editor, the agent; the
    /// terminal under the editor.
    private static func arrangeCodeSplits(in window: NSWindow) {
        // Code mode's own split views, not the window's (the one whose controller holds the sidebar).
        let splits = splitViews(in: window).filter { split in
            !((split.delegate as? NSSplitViewController)?.splitViewItems.contains { $0.behavior == .sidebar } ?? false)
        }
        for split in splits where split.isVertical && split.arrangedSubviews.count == 3 {
            split.setPosition(190, ofDividerAt: 0)
            split.setPosition(split.bounds.width - 430, ofDividerAt: 1)
        }
        for split in splits where !split.isVertical && split.arrangedSubviews.count == 2 {
            split.setPosition((split.bounds.height * 0.52).rounded(), ofDividerAt: 0)
        }
    }

    /// AppKit keeps a window's frame and its split views' widths in the app's own settings; not for this window.
    private static func stopAutosaving(_ window: NSWindow) {
        window.setFrameAutosaveName("")
        for split in splitViews(in: window) { split.autosaveName = nil }
    }

    /// Scroll the editor so the line holding `text` (what the agent added) is near the top.
    private static func scrollEditor(in window: NSWindow, toLineContaining text: String) {
        var views: [NSTextView] = []
        func walk(_ view: NSView) {
            if let textView = view as? NSTextView, textView.isEditable { views.append(textView) }
            view.subviews.forEach(walk)
        }
        if let root = window.contentView { walk(root) }
        for textView in views {
            let string = textView.string as NSString
            let found = string.range(of: text)
            guard found.location != NSNotFound, let layout = textView.layoutManager,
                  let container = textView.textContainer, let clip = textView.enclosingScrollView?.contentView else { continue }
            let glyphs = layout.glyphRange(forCharacterRange: found, actualCharacterRange: nil)
            let line = layout.boundingRect(forGlyphRange: glyphs, in: container)
            clip.scroll(to: NSPoint(x: 0, y: max(0, line.minY + textView.textContainerOrigin.y - line.height * 1.5)))
            textView.enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    /// Bring the text field that holds `value` to the middle of the settings sheet. (Its form makes rows as they come
    /// near the view, so it is gone through a page at a time.)
    private static func scrollSettings(of window: NSWindow, toFieldHolding value: String) async {
        guard let root = window.attachedSheet?.contentView else { note("settings: no sheet"); return }
        func wanted() -> NSTextField? {
            allViews(in: root).compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.stringValue == value }
        }
        guard let scroller = allViews(in: root).compactMap({ $0 as? NSScrollView })
            .max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
              let document = scroller.documentView else { note("settings: nothing to scroll"); return }
        let clip = scroller.contentView
        for _ in 0..<12 where wanted() == nil {
            clip.scroll(to: NSPoint(x: 0, y: min(clip.bounds.minY + clip.bounds.height * 0.8,
                                                 max(0, document.frame.height - clip.bounds.height))))
            scroller.reflectScrolledClipView(clip)
            await pause(0.2)
        }
        guard let field = wanted() else { note("settings: no field holding \(value)"); return }
        let place = field.convert(field.bounds, to: document)
        clip.scroll(to: NSPoint(x: 0, y: max(0, min(place.midY - clip.bounds.height / 2, document.frame.height - clip.bounds.height))))
        scroller.reflectScrolledClipView(clip)
        await pause(0.3)
    }

    private static func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    /// Fold the window's sidebar (the chat list) away, or bring it back.
    private static func setSidebarCollapsed(_ collapsed: Bool, in window: NSWindow) {
        for split in splitViews(in: window) {
            guard let controller = split.delegate as? NSSplitViewController,
                  let item = controller.splitViewItems.first(where: { $0.behavior == .sidebar }) else { continue }
            item.isCollapsed = collapsed
            return
        }
    }

    private static func splitViews(in window: NSWindow) -> [NSSplitView] {
        var splits: [NSSplitView] = []
        func walk(_ view: NSView) {
            if let split = view as? NSSplitView { splits.append(split) }
            view.subviews.forEach(walk)
        }
        if let root = window.contentView?.superview ?? window.contentView { walk(root) }
        return splits
    }

    // MARK: Helpers

    private static func mainWindow() async -> NSWindow? {
        for _ in 0..<100 {
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil && $0.contentView != nil
                && $0.frame.width > 400 }) {
                return window
            }
            await pause(0.1)
        }
        return nil
    }

    static func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func note(_ line: String) {
        notes.append(line)
    }

    private static func fail(_ reason: String) -> Never {
        FileHandle.standardError.write(Data("\(AppIdentity.name) --snapshot: \(reason)\n".utf8))
        exit(2)
    }
}
