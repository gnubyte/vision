import Foundation
import VisionHarnessCore

/// Persisted app configuration: providers, active model, permission preset,
/// recent projects, editor and terminal preferences. API keys are kept out of
/// the plist, in the Keychain, keyed by the provider's stable identity.
@MainActor
@Observable
public final class AppConfig {
    /// The app's settings: its own settings file and the Keychain (a throwaway file and memory in an isolated run).
    public static let shared = AppConfig(defaults: IsolatedRun.defaults)
    public init(defaults: UserDefaults = .standard, secrets: any SecretStore = AppSecrets.keychain) {
        self.defaults = defaults
        self.secrets = secrets
        load()
        // Custom terms an earlier build kept in the settings file move to the Keychain now.
        persistShield()
    }

    private enum Keys {
        static let providers = "providers.v2"
        static let activeModel = "activeModel.v2"
        static let sessionRoutes = "sessionRoutes.v1"
        static let preset = "permissionPreset.v1"
        static let recentProjects = "recentProjects.v1"
        static let wizardDone = "setupWizardCompleted.v1"
        static let editorFontSize = "editor.fontSize"
        static let editorWraps = "editor.wraps"
        static let editorLineNumbers = "editor.lineNumbers"
        static let terminalFontSize = "terminal.fontSize"
        static let terminalShell = "terminal.shell"
        static let lastMode = "workspace.mode"
        static let disabledSkills = "skills.disabled.v1"
        static let skillSources = "skills.sources.v1"
        static let sessionSkills = "skills.session.v1"
        static let computerTools = "computer.tools.v1"
        static let browserTools = "browser.tools.v1"
        static let queuePaused = "queue.paused.v1"
        static let queueResume = "queue.resumeOnLaunch.v1"
        static let subagentsUsePrimary = "subagents.usePrimary.v1"
        static let daemonMode = "daemon.mode.v1"
        static let gitAutoSync = "git.autoSync.v1"
        static let apiServerEnabled = "api.server.enabled.v1"
        static let apiServerPort = "api.server.port.v1"
        static let shield = "shield.v1"
        static let planPanelOpen = "planPanel.open.v1"
        static let planPanelWidth = "planPanel.width.v1"
        static let planPanelAutoOpen = "planPanel.autoOpen.v1"
        static let agentSavesSkills = "agent.savesSkills.v1"
        static let sidebarByRecent = "sidebar.byRecent.v1"
        static let sidebarCollapsed = "sidebar.collapsed.v1"
        static let editorPane = "code.editorPane.v1"
        static let windowLayout = "window.layout.v1"
        static let turnStyle = "turn.style.v1"
        static let theme = "appearance.theme.v1"
        static let chatNaming = "chats.naming.v1"
        static let maxImages = "images.perRequest.v1"
        static let learnedImageLimits = "images.learnedLimits.v1"
        static let additionalFolders = "additionalFolders.v1"
        static let keepAwake = "power.keepAwake.v1"
        static let keepDisplayAwake = "power.keepDisplayAwake.v1"
        static let periscopeCapture = "periscope.capture.v1"
        static let periscopeFolder = "periscope.folder.v1"
        static let waitOutUsageLimits = "limits.waitOut.v1"
        static let turnStepCap = "turn.stepCap.v1"
        /// (Until 0.26: a switch for the offer after a goal. Off there stays off.)
        static let goalScreenshots = "goal.offerScreenshot.v1"
        static let workPictures = "work.pictures.v1"
        static let knowledgeFolder = "knowledge.folder.v1"
        static let knowledgeDefaultPack = "knowledge.defaultPack.v1"
        static let knowledgeInChats = "knowledge.inChats.v1"
        static let knowledgeFromAccepts = "knowledge.fromAccepts.v1"
        static let wandaControlMode = "wanda.controlMode.v1"
        static let wandaReadReplies = "wanda.readReplies.v1"
        static let wandaRoute = "wanda.route.v1"
        static let wandaWakePhrases = "wanda.wakePhrases.v1"
        static let wandaWakeRequired = "wanda.wakeRequired.v1"
        static let wandaSpeakProgress = "wanda.speakProgress.v1"
        static let wandaHoldToTalk = "wanda.holdToTalk.shortcut.v1"
        static let wandaMuteShortcut = "wanda.mute.shortcut.v1"
    }

    private let defaults: UserDefaults
    /// Where API keys live: the Keychain (tests use memory).
    @ObservationIgnored let secrets: any SecretStore
    /// Set while `load()` runs so the property observers don't write back.
    private var loading = false
    /// The shield's custom terms as the Keychain holds them, as far as this app knows (nil: it couldn't be read),
    /// and as they were loaded — see `loadTerms`.
    @ObservationIgnored fileprivate var keychainTerms: [String]?
    @ObservationIgnored fileprivate var loadedTerms: [String] = []

    public var providers: [ProviderProfile] = [] {
        didSet { saveJSON(providers, Keys.providers); routesChanged() }
    }
    /// Identity of the active route: `"<provider name>|<model>"`. The active
    /// route is the *main model*: the chat talks to it and it hands out subagent
    /// tasks. Routes that allow subagents take those tasks, the main one included
    /// (see `allowsSubagents` and `AgentFleet`).
    public var activeRoute: String? {
        didSet { save(activeRoute, Keys.activeModel); routesChanged() }
    }
    /// A chat's explicit route, keyed by session id. Nil/absent means the app-wide primary. Running turns keep the
    /// route they started with; this choice applies to that chat's next turn and never rewrites another chat's route.
    public private(set) var sessionRoutes: [String: String] = [:] {
        didSet { saveJSON(sessionRoutes, Keys.sessionRoutes) }
    }
    /// When every subagent server is busy, let subagents use the main model's
    /// server too. False keeps it free for the main agent. Means something only
    /// when the main route allows subagents and other routes take them as well.
    public var subagentsUsePrimary: Bool = true {
        didSet { save(subagentsUsePrimary, Keys.subagentsUsePrimary); routesChanged() }
    }
    /// Called whenever the set of routes, the main model or the subagent
    /// settings change, so the fleet can be rebuilt. Not called while loading.
    @ObservationIgnored public var onRoutesChanged: (@MainActor () -> Void)?
    /// What the sensitive-data shield masks before a request goes to a model that isn't private.
    public var shield = ShieldSettings() {
        didSet {
            guard !loading else { return }
            persistShield()
            onShieldChanged?()
        }
    }
    /// Called when the shield's settings change (not while loading).
    @ObservationIgnored public var onShieldChanged: (@MainActor () -> Void)?
    /// A `PermissionPreset` raw value: workspaceWrite | plan | fullAccess.
    public var preset: String = PermissionPreset.workspaceWrite.rawValue {
        didSet { save(preset, Keys.preset) }
    }
    public var recentProjects: [String] = [] {
        didSet { save(recentProjects, Keys.recentProjects) }
    }
    /// Extra folders opened alongside each primary project (multi-folder
    /// sessions), keyed by the primary project's path — so reopening a project
    /// restores the whole working set.
    public var additionalFolders: [String: [String]] = [:] { didSet { saveJSON(additionalFolders, Keys.additionalFolders) } }
    public var wizardCompleted: Bool = false {
        didSet { if !loading { defaults.set(wizardCompleted, forKey: Keys.wizardDone) } }
    }

    // Editor / terminal preferences.
    public var editorFontSize: Double = 13 { didSet { save(editorFontSize, Keys.editorFontSize) } }
    public var editorWraps: Bool = false { didSet { save(editorWraps, Keys.editorWraps) } }
    public var editorLineNumbers: Bool = true { didSet { save(editorLineNumbers, Keys.editorLineNumbers) } }
    public var terminalFontSize: Double = 12 { didSet { save(terminalFontSize, Keys.terminalFontSize) } }
    public var terminalShell: String = "" { didSet { save(terminalShell, Keys.terminalShell) } }
    /// "chat" or "code" — the workspace reopens where you left it.
    public var lastMode: String = "chat" { didSet { save(lastMode, Keys.lastMode) } }

    // Skills.
    /// Skill ids (file paths) switched off everywhere.
    public var disabledSkills: Set<String> = [] { didSet { save(Array(disabledSkills).sorted(), Keys.disabledSkills) } }
    /// Which foreign layouts are read in place (.claude, .cursor, .agents, .qwen).
    public var skillSources: SkillSources = .all { didSet { save(skillSources.rawValue, Keys.skillSources) } }
    /// Per-chat skill choices: what's selected by hand, and whether the model may pick.
    public var sessionSkills: [String: SessionSkillSelection] = [:] { didSet { saveJSON(sessionSkills, Keys.sessionSkills) } }

    /// Screen, mouse/keyboard and background-process tools offered to the agent.
    public var computerToolsEnabled: Bool = true { didSet { save(computerToolsEnabled, Keys.computerTools) } }
    /// The browser_* tools offered to the agent, through the user's own browser (Ludworks Browser).
    public var browserToolsEnabled: Bool = true { didSet { save(browserToolsEnabled, Keys.browserTools) } }

    // Wanda: conversational computer control. Auto-run is full access; Confirm Each Step and Guide Only retain restrictions.
    public var wandaControlMode: WandaControlMode = .autoRun { didSet { save(wandaControlMode.rawValue, Keys.wandaControlMode) } }
    /// Speak a concise part of the full text reply, then resume listening. Starting voice input stops playback first.
    public var wandaReadReplies: Bool = true { didSet { save(wandaReadReplies, Keys.wandaReadReplies) } }
    /// Wanda's own route; nil means recommend a ready private local/LAN model without changing ordinary chats.
    public var wandaRoute: String? { didSet { save(wandaRoute, Keys.wandaRoute) } }
    /// Comma/newline-separated phrases recognized at the start of an utterance.
    public var wandaWakePhrases: String = WandaInput.defaultWakePhrases.joined(separator: ", ") { didSet { save(wandaWakePhrases, Keys.wandaWakePhrases) } }
    /// If false, ordinary speech is accepted too and a phrase is simply stripped when present.
    public var wandaWakeRequired: Bool = false { didSet { save(wandaWakeRequired, Keys.wandaWakeRequired) } }
    /// Occasional short spoken updates while Wanda performs computer work.
    public var wandaSpeakProgress: Bool = true { didSet { save(wandaSpeakProgress, Keys.wandaSpeakProgress) } }
    public var wandaHoldToTalk: WandaInput.Shortcut = .defaultHoldToTalk { didSet { saveJSON(wandaHoldToTalk, Keys.wandaHoldToTalk) } }
    public var wandaMuteShortcut: WandaInput.Shortcut = .defaultMute { didSet { saveJSON(wandaMuteShortcut, Keys.wandaMuteShortcut) } }

    // Power.
    /// "Keep computer awake": while on, the Mac doesn't idle-sleep at all, whether or not an agent is working (on top
    /// of the hold Vision always takes while agents work). See `AppTransport.reconcileKeepComputerAwake`.
    public var keepComputerAwake = false { didSet { save(keepComputerAwake, Keys.keepAwake) } }
    /// With `keepComputerAwake`: the display stays on too.
    public var keepDisplayAwake = false { didSet { save(keepDisplayAwake, Keys.keepDisplayAwake) } }

    // Periscope (training capture for open models).
    /// Record open-model chats for Periscope: each turn's transcript and the point the user accepted the answer
    /// (see `PeriscopeCapture`).
    public var periscopeCapture = false { didSet { save(periscopeCapture, Keys.periscopeCapture) } }
    /// Where captures are written; empty means the default (`PeriscopeCapture.defaultFolder`).
    public var periscopeFolder = "" { didSet { save(periscopeFolder, Keys.periscopeFolder) } }

    // Knowledge packs (see `KnowledgePacks`): what the user's private models should know, shared with Periscope.
    /// Where packs live; empty means the default (`~/KnowledgePacks`, or `$KNOWLEDGE_PACKS`).
    public var knowledgeFolder = "" { didSet { save(knowledgeFolder, Keys.knowledgeFolder) } }
    /// The pack "Teach This…", `/teach` and the agent add to when no pack is named.
    public var knowledgeDefaultPack = "My Knowledge" { didSet { save(knowledgeDefaultPack, Keys.knowledgeDefaultPack) } }
    /// Each turn, the confirmed facts that match the message are put in front of it (retrieval: the model knows
    /// them now, before any training).
    public var knowledgeInChats = true { didSet { save(knowledgeInChats, Keys.knowledgeInChats) } }
    /// An answer marked right (a reply's menu, `/periscope accept`) is also added to the default pack as a behaviour.
    public var knowledgeFromAccepts = true { didSet { save(knowledgeFromAccepts, Keys.knowledgeFromAccepts) } }

    /// The pack folders in force.
    public var knowledgeRoots: [URL] {
        let custom = knowledgeFolder.trimmingCharacters(in: .whitespaces)
        return custom.isEmpty ? KnowledgePacks.defaultRoots()
            : [URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)]
    }

    // Usage limits.
    /// When a provider answers 429 with a usage window (Kimi Code's five-hour limit and the like), wait until it
    /// resets and carry on by itself, instead of failing the turn.
    public var waitOutUsageLimits = true { didSet { save(waitOutUsageLimits, Keys.waitOutUsageLimits) } }

    // How far one turn goes.
    /// The most steps (a model call and the tools it asks for) one turn of a chat takes before it pauses for the
    /// user. Nil, the default: no cap — it works until it is done, the user stops it or an error ends it, as a
    /// `/goal` does. A `/goal` or a queue task isn't held to it (see `AppTransport.stepCap`).
    public var turnStepCap: Int? { didSet { save(turnStepCap, Keys.turnStepCap) } }
    /// What the cap starts at when it is switched on. (It was the fixed limit until 0.24. Work on the screen takes
    /// two steps an action — act, then look — so a much smaller one pauses a GUI task after a few clicks.)
    public static let suggestedTurnStepCap = 100
    public static let turnStepCapRange = 5...10_000

    /// Whether the chat shows what the work looks like after each turn and each round of a goal.
    public var workPictures: WorkPictures = .automatic { didSet { save(workPictures.rawValue, Keys.workPictures) } }

    // The plan panel.
    /// Whether the plan panel is showing (it follows whichever chat is selected).
    public var planPanelOpen = false { didSet { save(planPanelOpen, Keys.planPanelOpen) } }
    /// Its width, as the user last dragged it.
    public var planPanelWidth: Double = 320 { didSet { save(planPanelWidth, Keys.planPanelWidth) } }
    /// "Show when the agent makes a plan": the panel opens by itself the first time a chat's agent writes a todo
    /// list or proposes a plan.
    public var planPanelAutoOpen = true { didSet { save(planPanelAutoOpen, Keys.planPanelAutoOpen) } }

    // Code mode's editor pane.
    /// When the editor shows in code mode (see `EditorPaneMode`): only while a file is open, always, or never.
    public var editorPane: EditorPaneMode = .hidden { didSet { save(editorPane.rawValue, Keys.editorPane) } }
    /// How code mode is arranged: chat-first (the default) or the VS Code-style layout (see `WindowLayout`).
    public var windowLayout: WindowLayout = .focus { didSet { save(windowLayout.rawValue, Keys.windowLayout) } }

    /// The colour theme (an id from `ThemeCatalog`; Settings ▸ Themes, or ⌃⌘T).
    public var themeID: String = ThemeCatalog.defaultID {
        didSet {
            save(themeID, Keys.theme)
            ThemeStore.current = ThemeCatalog.theme(themeID)
        }
    }

    // How a turn is presented.
    /// Whether a turn gets the Planning → Execution → Results card (see `TurnStyle`).
    public var turnStyle: TurnStyle = .automatic { didSet { save(turnStyle.rawValue, Keys.turnStyle) } }
    /// How the model names chats: not at all, once from the first reply, or keeping up as the work moves on.
    public var chatNaming: ChatNamingMode = .keepUp { didSet { save(chatNaming.rawValue, Keys.chatNaming) } }

    // Pictures.
    /// The most pictures sent in one request, for a server that hasn't said otherwise. Older ones roll off.
    public var maxImagesPerRequest: Int = ImageBudget.defaultMaxImages { didSet { save(maxImagesPerRequest, Keys.maxImages) } }
    /// What servers said they take, by route id — learned from a refusal, used from then on.
    public var learnedImageLimits: [String: Int] = [:] { didSet { save(learnedImageLimits, Keys.learnedImageLimits) } }

    /// The task queue is deliberately paused (the user pressed Stop). A crash
    /// or restart does *not* set this, so an interrupted queue resumes on
    /// launch — a stopped one stays stopped.
    public var queuePaused: Bool = false { didSet { save(queuePaused, Keys.queuePaused) } }

    /// The task queue was working when the app last quit (or crashed), so it
    /// picks up again on launch. Set by Start, cleared by Stop, by a pause
    /// and when the queue runs dry — tasks merely *added* never auto-start.
    public var queueResumeOnLaunch: Bool = false { didSet { save(queueResumeOnLaunch, Keys.queueResume) } }

    /// Keep running when the last window closes (daemon mode): the task
    /// queue, automations, the API server and background agents stay alive;
    /// the menu-bar extra brings the window back.
    public var daemonMode: Bool = true { didSet { save(daemonMode, Keys.daemonMode) } }

    /// Keep the AI's working branch synced with its git origin before turns
    /// (fetch, fast-forward when clean, push when ahead — never force).
    public var gitAutoSync: Bool = true { didSet { save(gitAutoSync, Keys.gitAutoSync) } }

    /// Expose the default model on 127.0.0.1 for other programs.
    public var apiServerEnabled: Bool = false { didSet { save(apiServerEnabled, Keys.apiServerEnabled) } }
    public var apiServerPort: Int = 8337 { didSet { save(apiServerPort, Keys.apiServerPort) } }
    /// In Agent mode, skills the agent writes go live at once. Off: they wait
    /// as drafts for approval, like every other chat.
    public var agentSavesSkills: Bool = true { didSet { save(agentSavesSkills, Keys.agentSavesSkills) } }
    /// The sidebar lists chats newest-first instead of under their projects.
    public var sidebarByRecent: Bool = false { didSet { save(sidebarByRecent, Keys.sidebarByRecent) } }
    /// Projects folded shut in the sidebar, by path.
    public var sidebarCollapsed: Set<String> = [] { didSet { save(Array(sidebarCollapsed).sorted(), Keys.sidebarCollapsed) } }

    // MARK: - Active route

    /// The provider/model pair the next session will use, with its API key
    /// filled in from the Keychain.
    public var activeProvider: ProviderProfile? {
        guard let activeRoute, let stored = providers.first(where: { $0.routeID == activeRoute })
        else { return nil }
        var resolved = stored
        let key = apiKey(for: stored)
        resolved.apiKey = key.isEmpty ? nil : key
        return resolved
    }

    public var isConfigured: Bool { activeProvider != nil }

    /// The stored route a chat uses, without a Keychain read. Missing, deleted or disabled overrides fall back to the
    /// primary so an old chat can never silently keep sending to a route the user switched off.
    public func storedRoute(for sessionID: String?) -> ProviderProfile? {
        if let sessionID, let id = sessionRoutes[sessionID],
           let route = providers.first(where: { $0.routeID == id && $0.isEnabled }) {
            return route
        }
        return mainRoute
    }

    /// The route a chat's next turn uses, with its key resolved only when a request is actually prepared.
    public func provider(for sessionID: String?) -> ProviderProfile? {
        guard let stored = storedRoute(for: sessionID) else { return nil }
        var resolved = stored
        let key = apiKey(for: stored)
        resolved.apiKey = key.isEmpty ? nil : key
        return resolved
    }

    /// Select a model for one chat only. Returns false for unknown/disabled routes; the UI can then leave its
    /// selection unchanged. Passing nil explicitly restores this chat to follow the primary.
    @discardableResult
    public func selectRoute(_ routeID: String?, for sessionID: String) -> Bool {
        if let routeID {
            guard providers.contains(where: { $0.routeID == routeID && $0.isEnabled }) else { return false }
            sessionRoutes[sessionID] = routeID
        } else {
            sessionRoutes.removeValue(forKey: sessionID)
        }
        return true
    }

    public func forgetSessionRoute(_ sessionID: String) {
        sessionRoutes.removeValue(forKey: sessionID)
    }

    /// Every route set up here, each with its key from the Keychain — what the local API server serves by name.
    public var keyedRoutes: [ProviderProfile] {
        providers.map { stored in
            var resolved = stored
            let key = apiKey(for: stored)
            resolved.apiKey = key.isEmpty ? nil : key
            return resolved
        }
    }

    /// Make this provider the active route.
    public func activate(_ provider: ProviderProfile) {
        if let index = providers.firstIndex(where: { $0.routeID == provider.routeID }) {
            providers[index] = provider
        } else {
            providers.append(provider)
        }
        activeRoute = provider.routeID
    }

    /// Save a route without changing which one is the main model: a new route is
    /// added, an existing one (same identity) replaced.
    public func store(_ provider: ProviderProfile) {
        if let index = providers.firstIndex(where: { $0.routeID == provider.routeID }) {
            providers[index] = provider
        } else {
            providers.append(provider)
        }
    }

    /// Save a route a guide made without trampling one the user already has.
    ///
    /// When a route of the same name and model exists and `isSame` says it is this one (the same box; the same
    /// plan with the same key), it is updated with what the guide knows — its address, certificate and key, and its
    /// privacy when `privacyChosen` — and keeps everything else the user set on it: context window, thinking,
    /// temperature, headers, subagents (allowed, how many at once, their model), interactive-only, roles. One that
    /// isn't the same is left alone, and the new route gets a name of its own ("Strix Halo (evo-x2) 2"). The key goes
    /// to the Keychain.
    @discardableResult
    public func saveGuided(_ route: ProviderProfile, key: String, privacyChosen: Bool,
                           isSame: (ProviderProfile) -> Bool) -> (route: ProviderProfile, isNew: Bool) {
        var route = route
        route.apiKey = nil
        if let index = providers.firstIndex(where: { $0.routeID == route.routeID }) {
            if isSame(providers[index]) {
                var merged = providers[index]
                merged.baseURL = route.baseURL
                merged.pinnedCertificate = route.pinnedCertificate
                if let vision = route.vision { merged.vision = vision }
                if route.interactiveOnly == true { merged.interactiveOnly = true }
                if privacyChosen { merged.isPrivate = Self.privacy(route.isPrivateRoute, for: merged) }
                providers[index] = merged
                setAPIKey(key, for: merged)
                return (merged, false)
            }
            let base = route.name
            var n = 2
            while providers.contains(where: { $0.routeID == ProviderProfile.routeID(name: "\(base) \(n)", model: route.model) }) {
                n += 1
            }
            route.name = "\(base) \(n)"
        }
        providers.append(route)
        setAPIKey(key, for: route)
        return (route, true)
    }

    /// The stored value for a privacy choice: nil when it is what the route's address gives anyway, so the route
    /// keeps following its address.
    public nonisolated static func privacy(_ on: Bool, for route: ProviderProfile) -> Bool? {
        on == RoutePrivacy.isPrivateByDefault(route) ? nil : on
    }

    /// Swap one route for an edited or re-picked one *in place*: it keeps its position and, if it was the
    /// main model, stays the main model — the guide uses this to change a Bedrock route's model without
    /// disturbing the arrangement (a route serving subagents keeps serving them, because the new route
    /// carries the old one's flags). If `new` has the identity of a different existing route, that
    /// route is the one that remains, updated.
    public func replace(_ old: ProviderProfile, with new: ProviderProfile) {
        let wasMain = activeRoute == old.routeID
        guard let index = providers.firstIndex(where: { $0.routeID == old.routeID }) else {
            store(new)
            return
        }
        if new.routeID != old.routeID, let clash = providers.firstIndex(where: { $0.routeID == new.routeID }) {
            // The wanted route already exists: drop the old one and update the other.
            providers[clash] = new
            providers.remove(at: index)
        } else {
            providers[index] = new
        }
        if wasMain { activeRoute = new.routeID }
        for (sessionID, routeID) in sessionRoutes where routeID == old.routeID {
            sessionRoutes[sessionID] = new.routeID
        }
    }

    public func removeProvider(_ provider: ProviderProfile) {
        providers.removeAll { $0.routeID == provider.routeID }
        sessionRoutes = sessionRoutes.filter { $0.value != provider.routeID }
        if activeRoute == provider.routeID {
            // The lead goes to a route that is switched on — or, with none on, to the first one, switched on: the
            // main model is always on.
            guard let next = providers.firstIndex(where: \.isEnabled) ?? providers.indices.first else {
                activeRoute = nil
                return
            }
            if !providers[next].isEnabled { providers[next].enabled = nil }
            activeRoute = providers[next].routeID
        }
    }

    // MARK: - The fleet

    /// The routes as the user arranged them: which is the main model and which
    /// serve subagents. Read by the settings and the model menu.
    public var mainRoute: ProviderProfile? { providers.first { $0.routeID == activeRoute } }

    /// Routes flagged to serve subagents, the main model excluded (it is the
    /// fleet's primary, not one of its workers — see `mainTakesSubagents`) and
    /// so are routes that are switched off. The fleet
    /// may still collapse machines that are the same server — see
    /// `AppTransport.workerRoutes`.
    public var flaggedWorkers: [ProviderProfile] {
        providers.filter { $0.isEnabled && $0.isSubagentWorker && $0.routeID != activeRoute }
    }

    /// The routes that take over, in order, when the main model stops answering: switched on, marked
    /// "Use if the primary fails", and not the main model itself.
    public var backupRoutes: [ProviderProfile] {
        providers.filter { $0.isEnabled && $0.isBackup && $0.routeID != activeRoute }
    }

    /// Switch a route on or off. The main model can't be switched off (pick another one first): returns false.
    @discardableResult
    public func setEnabled(_ routeID: String, _ on: Bool) -> Bool {
        guard let index = providers.firstIndex(where: { $0.routeID == routeID }) else { return false }
        if !on, routeID == activeRoute { return false }
        guard providers[index].isEnabled != on else { return true }
        providers[index].enabled = on ? nil : false
        if !on { sessionRoutes = sessionRoutes.filter { $0.value != routeID } }
        return true
    }

    /// Tick or untick "Use if the primary fails" on a route.
    public func setBackup(_ routeID: String, _ on: Bool) {
        guard let index = providers.firstIndex(where: { $0.routeID == routeID }),
              providers[index].isBackup != on else { return }
        providers[index].backup = on ? true : nil
    }

    /// The user's own choice of whether a route may see sensitive data. A choice that differs from what the
    /// route's address gives is stored and wins; one that equals it is stored as nil, so the route keeps following
    /// its address.
    public func setPrivate(_ routeID: String, _ on: Bool) {
        guard let index = providers.firstIndex(where: { $0.routeID == routeID }) else { return }
        let value = Self.privacy(on, for: providers[index])
        guard providers[index].isPrivate != value else { return }
        providers[index].isPrivate = value
    }

    /// A route's stored privacy after it was edited: a choice that only said what the old address gave anyway is
    /// dropped when the address moves to another host (the new host decides), and one that equals the new default
    /// is nil.
    public nonisolated static func privacy(after edited: ProviderProfile, was old: ProviderProfile) -> Bool? {
        guard let choice = edited.isPrivate else { return nil }
        let oldHost = URL(string: old.baseURL)?.host?.lowercased(), newHost = URL(string: edited.baseURL)?.host?.lowercased()
        if oldHost != newHost, choice == RoutePrivacy.isPrivateByDefault(old) { return nil }
        return privacy(choice, for: edited)
    }

    /// The main model's route when the plan behind it is for interactive use only; nil otherwise.
    public var interactiveOnlyMain: ProviderProfile? {
        mainRoute.flatMap { $0.isInteractiveOnly ? $0 : nil }
    }

    public func interactiveOnlyRoute(for sessionID: String?) -> ProviderProfile? {
        storedRoute(for: sessionID).flatMap { $0.isInteractiveOnly ? $0 : nil }
    }

    // MARK: Subagents

    /// Whether subagents may run on a route: the user's choice on it or, when they never made one, whether it is the
    /// main model (a lone model has always run its own subagents). A chat-only route can't run the tools a subagent
    /// needs, whatever is stored on it. A switched-off route still says what its switch says; it just takes none.
    public func allowsSubagents(_ route: ProviderProfile) -> Bool {
        !route.isGuardianChatOnly && route.allowsSubagents(leading: route.routeID == activeRoute)
    }

    /// How many subagents may work on a route at once.
    public func subagentLimit(_ route: ProviderProfile) -> Int {
        route.subagentLimit(leading: route.routeID == activeRoute)
    }

    /// Whether subagents may run on the main model's own provider, next to the chat.
    public var mainTakesSubagents: Bool {
        guard let main = mainRoute else { return false }
        return allowsSubagents(main)
    }

    /// The routes subagents run on, in the order they are used: the others, then the main one when it allows them
    /// (alone, or also as overflow for the others). Empty: subagents are off.
    public var subagentRoutes: [ProviderProfile] {
        var routes = workerRoutes
        if let main = mainRoute, allowsSubagents(main), routes.isEmpty || subagentsUsePrimary { routes.append(main) }
        return routes
    }

    /// Whether more work at once on a route costs more or runs into a limit sooner: a service that bills by use, or
    /// a plan with a quota. Your own hardware is neither.
    public nonisolated static func isMetered(_ route: ProviderProfile) -> Bool {
        route.kind == .bedrock || route.kind == .guardian || route.isInteractiveOnly || !route.isSelfHosted
    }

    /// The model subagents use on a route when it isn't the route's own; nil when it is (nothing set, a blank, or
    /// the same model again).
    public nonisolated static func otherSubagentModel(of route: ProviderProfile) -> String? {
        let model = (route.subagentModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty || model == route.model ? nil : model
    }

    /// How a route is named next to a subagent: the route's own name (e.g. "Spark 2").
    public nonisolated static func routeLabel(_ route: ProviderProfile) -> String {
        route.name.isEmpty ? route.model : route.name
    }

    /// The routes subagents currently run on (workers). One self-hosted machine is one worker however
    /// many models it is listed with (a Spark serves one at a time, so a second route there would only
    /// queue behind the first), and the main route's own machine is never its own worker. A hosted
    /// service (Bedrock, OpenAI …) serves every model at once: those are told apart by route, so a
    /// cheaper model in the same Region can take the side tasks while a stronger one is the main model.
    public var workerRoutes: [ProviderProfile] {
        var seen = Set<String>()
        if let main = mainRoute { seen.insert(Self.machineOf(main)) }
        // A chat-only route can't run tools, which is all a subagent does.
        return flaggedWorkers.filter { !$0.isGuardianChatOnly && seen.insert(Self.machineOf($0)).inserted }
    }

    /// What counts as "the same server": a self-hosted route is its base URL; a hosted service
    /// (Bedrock, OpenAI, …) is its own route.
    public nonisolated static func machineOf(_ route: ProviderProfile) -> String {
        route.kind != .bedrock && route.isSelfHosted
            ? route.baseURL.trimmingCharacters(in: .whitespaces).lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            : "route:" + route.routeID
    }

    /// Make another route the main model — the *conductor*.
    ///
    /// When a fleet is running (some other route serves subagents) the previous
    /// main model stays in it as a subagent server, so swapping who leads never
    /// drops a machine: three servers before, three servers after. Its own
    /// settings are untouched, and a route that was a subagent server keeps
    /// that flag for when it steps down again. One the user said no to for
    /// subagents stays off them.
    public func makeMain(_ routeID: String) {
        guard routeID != activeRoute, let index = providers.firstIndex(where: { $0.routeID == routeID }) else { return }
        // The main model is always switched on.
        if !providers[index].isEnabled { providers[index].enabled = nil }
        if let old = providers.firstIndex(where: { $0.routeID == activeRoute }),
           // Only a route nobody decided about: a stored no is the user's.
           providers[old].subagentWorker == nil,
           // A fleet exists when some route besides the current main serves subagents — the route
           // about to become main included: {A main, B worker} must stay two servers after B leads.
           providers.contains(where: { $0.isEnabled && $0.isSubagentWorker && $0.routeID != activeRoute }) {
            providers[old].subagentWorker = true
        }
        activeRoute = routeID
    }

    /// Allow subagents on a route, or not. Both answers are stored, so a route the user said no to stays off
    /// subagents when it becomes the main model too.
    public func setSubagentWorker(_ routeID: String, _ on: Bool) {
        guard let index = providers.firstIndex(where: { $0.routeID == routeID }),
              providers[index].subagentWorker != on else { return }
        providers[index].subagentWorker = on
    }

    /// How many subagents may work on a route at once (nil = the default).
    public func setSubagentParallel(_ routeID: String, _ count: Int?) {
        guard let index = providers.firstIndex(where: { $0.routeID == routeID }),
              providers[index].subagentParallel != count else { return }
        providers[index].subagentParallel = count
    }

    /// The model subagents use on a route; nil, a blank or the route's own model = the route's own.
    public func setSubagentModel(_ routeID: String, _ model: String?) {
        guard let index = providers.firstIndex(where: { $0.routeID == routeID }) else { return }
        var edited = providers[index]
        edited.subagentModel = model
        let value = Self.otherSubagentModel(of: edited)
        guard providers[index].subagentModel != value else { return }
        providers[index].subagentModel = value
    }

    private func routesChanged() {
        guard !loading else { return }
        onRoutesChanged?()
    }

    /// The client to drive sessions with.
    /// Throws `LLMError.noModel` when nothing is configured, which the UI uses
    /// to route back to the setup wizard.
    public func makeClient() throws -> any ProviderClient {
        guard let provider = activeProvider else { throw LLMError.noModel }
        return ProviderClients.make(provider)
    }

    public var asPreset: PermissionPreset {
        PermissionPreset(rawValue: preset) ?? .workspaceWrite
    }

    // MARK: - Keychain
    //
    // Keyed by the provider's stable identity rather than its position, so
    // reordering or deleting a provider never hands its key to another one.

    private static let keychainService = AppIdentity.KeychainService.provider

    /// Routes moved off a retired model while the settings loaded, until their followers have been updated.
    private var retiredModelMoves: [(from: ProviderProfile, to: ProviderProfile)] = []

    /// A moved route keeps everything stored under its old identity: its API key is copied to the new one (the old
    /// entry stays, harmless), and if it was the main model it still is. Then the routes and the main model are saved.
    private func followRetiredModelMoves() {
        guard !retiredModelMoves.isEmpty else { return }
        for move in retiredModelMoves {
            if let key = secrets.read(service: Self.keychainService, account: move.from.routeID), !key.isEmpty,
               (secrets.read(service: Self.keychainService, account: move.to.routeID) ?? "").isEmpty {
                secrets.write(key, service: Self.keychainService, account: move.to.routeID)
            }
            if activeRoute == move.from.routeID { activeRoute = move.to.routeID }
            for (sessionID, routeID) in sessionRoutes where routeID == move.from.routeID {
                sessionRoutes[sessionID] = move.to.routeID
            }
        }
        retiredModelMoves = []
        if let data = try? JSONEncoder().encode(providers) { defaults.set(data, forKey: Keys.providers) }
        if let activeRoute { defaults.set(activeRoute, forKey: Keys.activeModel) }
    }

    public func setAPIKey(_ key: String, for provider: ProviderProfile) {
        secrets.write(key, service: Self.keychainService, account: provider.routeID)
    }

    public func apiKey(for provider: ProviderProfile) -> String {
        // Guardian routes share the sign-in's token. A route saved by the setup wizard has its own.
        if provider.kind == .guardian, let token = secrets.read(service: AppIdentity.KeychainService.guardian, account: "token"),
           !token.isEmpty {
            return token
        }
        return secrets.read(service: Self.keychainService, account: provider.routeID) ?? ""
    }

    // MARK: - Integrations

    /// The integrations whose API key is saved (ElevenLabs, Meshy): their tools are offered to the agent. Read from
    /// the Keychain when the settings load and kept current by `setIntegrationKey`.
    public private(set) var configuredIntegrations: Set<Integration> = []

    /// The integrations' keys, in the same Keychain as the routes' (memory in tests).
    public var integrationKeys: IntegrationKeys { IntegrationKeys(store: secrets) }

    /// Save an integration's key, or remove it with nil. The key goes to the Keychain only.
    public func setIntegrationKey(_ key: String?, for integration: Integration) {
        let keys = integrationKeys
        keys.setKey(key, for: integration)
        if keys.hasKey(integration) {
            configuredIntegrations.insert(integration)
        } else {
            configuredIntegrations.remove(integration)
        }
    }

    // MARK: - Projects

    /// Record a folder as recently opened (newest first, capped).
    public func touchProject(_ path: String) {
        recentProjects.removeAll { $0 == path }
        recentProjects.insert(path, at: 0)
        if recentProjects.count > 12 { recentProjects = Array(recentProjects.prefix(12)) }
    }

    public func forgetProject(_ path: String) {
        recentProjects.removeAll { $0 == path }
    }

    /// Recent projects that still exist on disk.
    public var liveRecentProjects: [URL] {
        recentProjects
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    // MARK: - Persistence

    private func load() {
        loading = true
        defer { loading = false }
        if let data = defaults.data(forKey: Keys.providers),
           let decoded = try? JSONDecoder().decode([ProviderProfile].self, from: data),
           !decoded.isEmpty {
            // A route on a model its service retired moves to the replacement (see `followRetiredModelMoves`).
            let moved = PlanCatalog.movingOffRetiredModels(decoded)
            providers = moved.routes
            retiredModelMoves = moved.moves
        } else {
            providers = ProviderProfile.presets
        }
        activeRoute = defaults.string(forKey: Keys.activeModel)
        if let data = defaults.data(forKey: Keys.sessionRoutes),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            sessionRoutes = decoded
        }
        followRetiredModelMoves()
        // The main model can't be switched off: a settings file that says otherwise has it on.
        if let main = providers.firstIndex(where: { $0.routeID == activeRoute }), !providers[main].isEnabled {
            providers[main].enabled = nil
        }
        preset = defaults.string(forKey: Keys.preset) ?? PermissionPreset.workspaceWrite.rawValue
        recentProjects = defaults.stringArray(forKey: Keys.recentProjects) ?? []
        if let data = defaults.data(forKey: Keys.additionalFolders),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            additionalFolders = decoded
        }
        wizardCompleted = defaults.bool(forKey: Keys.wizardDone)
        editorFontSize = defaults.object(forKey: Keys.editorFontSize) as? Double ?? 13
        editorWraps = defaults.object(forKey: Keys.editorWraps) as? Bool ?? false
        editorLineNumbers = defaults.object(forKey: Keys.editorLineNumbers) as? Bool ?? true
        terminalFontSize = defaults.object(forKey: Keys.terminalFontSize) as? Double ?? 12
        terminalShell = defaults.string(forKey: Keys.terminalShell) ?? ""
        lastMode = defaults.string(forKey: Keys.lastMode) ?? "chat"
        disabledSkills = Set(defaults.stringArray(forKey: Keys.disabledSkills) ?? [])
        skillSources = SkillSources(rawValue: defaults.object(forKey: Keys.skillSources) as? Int ?? SkillSources.all.rawValue)
        if let data = defaults.data(forKey: Keys.sessionSkills),
           let decoded = try? JSONDecoder().decode([String: SessionSkillSelection].self, from: data) {
            sessionSkills = decoded
        }
        computerToolsEnabled = defaults.object(forKey: Keys.computerTools) as? Bool ?? true
        browserToolsEnabled = defaults.object(forKey: Keys.browserTools) as? Bool ?? true
        queuePaused = defaults.bool(forKey: Keys.queuePaused)
        queueResumeOnLaunch = defaults.bool(forKey: Keys.queueResume)
        subagentsUsePrimary = defaults.object(forKey: Keys.subagentsUsePrimary) as? Bool ?? true
        daemonMode = defaults.object(forKey: Keys.daemonMode) as? Bool ?? true
        gitAutoSync = defaults.object(forKey: Keys.gitAutoSync) as? Bool ?? true
        apiServerEnabled = defaults.bool(forKey: Keys.apiServerEnabled)
        apiServerPort = defaults.object(forKey: Keys.apiServerPort) as? Int ?? 8337
        if let data = defaults.data(forKey: Keys.shield), let decoded = try? JSONDecoder().decode(ShieldSettings.self, from: data) {
            shield = decoded
        }
        loadTerms()
        configuredIntegrations = integrationKeys.configured
        planPanelOpen = defaults.bool(forKey: Keys.planPanelOpen)
        planPanelWidth = defaults.object(forKey: Keys.planPanelWidth) as? Double ?? 320
        planPanelAutoOpen = defaults.object(forKey: Keys.planPanelAutoOpen) as? Bool ?? true
        agentSavesSkills = defaults.object(forKey: Keys.agentSavesSkills) as? Bool ?? true
        sidebarByRecent = defaults.bool(forKey: Keys.sidebarByRecent)
        sidebarCollapsed = Set(defaults.stringArray(forKey: Keys.sidebarCollapsed) ?? [])
        editorPane = EditorPaneMode(rawValue: defaults.string(forKey: Keys.editorPane) ?? "") ?? .hidden
        windowLayout = WindowLayout(rawValue: defaults.string(forKey: Keys.windowLayout) ?? "") ?? .focus
        // v2: the chat talks by default (v1 defaulted to Automatic, which put a plan card on too many turns).
        turnStyle = TurnStyle(rawValue: defaults.string(forKey: Keys.turnStyle) ?? "") ?? .automatic
        themeID = ThemeCatalog.theme(defaults.string(forKey: Keys.theme)).id
        chatNaming = ChatNamingMode(rawValue: defaults.string(forKey: Keys.chatNaming) ?? "") ?? .keepUp
        maxImagesPerRequest = defaults.object(forKey: Keys.maxImages) as? Int ?? ImageBudget.defaultMaxImages
        learnedImageLimits = defaults.dictionary(forKey: Keys.learnedImageLimits) as? [String: Int] ?? [:]
        keepComputerAwake = defaults.bool(forKey: Keys.keepAwake)
        keepDisplayAwake = defaults.bool(forKey: Keys.keepDisplayAwake)
        periscopeCapture = defaults.bool(forKey: Keys.periscopeCapture)
        periscopeFolder = defaults.string(forKey: Keys.periscopeFolder) ?? ""
        waitOutUsageLimits = defaults.object(forKey: Keys.waitOutUsageLimits) as? Bool ?? true
        turnStepCap = (defaults.object(forKey: Keys.turnStepCap) as? Int).map {
            min(max($0, Self.turnStepCapRange.lowerBound), Self.turnStepCapRange.upperBound)
        }
        let offeredPictures = defaults.object(forKey: Keys.goalScreenshots) as? Bool ?? true
        workPictures = WorkPictures(rawValue: defaults.string(forKey: Keys.workPictures) ?? "")
            ?? (offeredPictures ? .automatic : .off)
        knowledgeFolder = defaults.string(forKey: Keys.knowledgeFolder) ?? ""
        knowledgeDefaultPack = defaults.string(forKey: Keys.knowledgeDefaultPack) ?? "My Knowledge"
        knowledgeInChats = defaults.object(forKey: Keys.knowledgeInChats) as? Bool ?? true
        knowledgeFromAccepts = defaults.object(forKey: Keys.knowledgeFromAccepts) as? Bool ?? true
        wandaControlMode = WandaControlMode(rawValue: defaults.string(forKey: Keys.wandaControlMode) ?? "") ?? .autoRun
        wandaReadReplies = defaults.object(forKey: Keys.wandaReadReplies) as? Bool ?? true
        wandaRoute = defaults.string(forKey: Keys.wandaRoute)
        wandaWakePhrases = defaults.string(forKey: Keys.wandaWakePhrases) ?? WandaInput.defaultWakePhrases.joined(separator: ", ")
        wandaWakeRequired = defaults.object(forKey: Keys.wandaWakeRequired) as? Bool ?? false
        wandaSpeakProgress = defaults.object(forKey: Keys.wandaSpeakProgress) as? Bool ?? true
        if let data = defaults.data(forKey: Keys.wandaHoldToTalk),
           let shortcut = try? JSONDecoder().decode(WandaInput.Shortcut.self, from: data), shortcut.isValid {
            wandaHoldToTalk = shortcut
        }
        if let data = defaults.data(forKey: Keys.wandaMuteShortcut),
           let shortcut = try? JSONDecoder().decode(WandaInput.Shortcut.self, from: data), shortcut.isValid {
            wandaMuteShortcut = shortcut
        }
    }

    // Each setting writes only its own key when it changes. Rewriting the whole configuration on every set (all
    // routes and per-chat skill choices JSON-encoded, ~40 defaults writes and a Keychain round trip for the
    // shield's terms) made a drag of the plan panel or a slider tick cost a full encode on the main thread.

    private func save(_ value: Any?, _ key: String) {
        guard !loading else { return }
        defaults.set(value, forKey: key)
    }

    private func saveJSON<T: Encodable>(_ value: T, _ key: String) {
        guard !loading, let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}

/// When code mode shows its editor pane. The agent is the point of the window; the editor is there when it is
/// useful and out of the way when it isn't.
public enum EditorPaneMode: String, CaseIterable, Sendable {
    /// Shown while a file is open; with none open the agent takes the room.
    case whenFileOpen
    /// Always shown, an empty "No file open" pane included.
    case always
    /// Hidden until switched back on; files the agent changes don't bring it up.
    case hidden

    public var label: String {
        switch self {
        case .whenFileOpen: "When a file is open"
        case .always: "Always"
        case .hidden: "Hidden"
        }
    }
}

/// How code mode is arranged.
public enum WindowLayout: String, CaseIterable, Sendable {
    /// The conversation is the window: a centred transcript and the composer, with the file tree, the editor and
    /// the terminal there only when asked for.
    case focus
    /// The VS Code arrangement: an activity bar, the explorer, tabbed editors, the terminal panel underneath, the
    /// agent as a panel on the right and a status bar.
    case vscode

    public var label: String {
        switch self {
        case .focus: "Chat first"
        case .vscode: "VS Code layout"
        }
    }
}

/// How much ceremony a turn gets.
public enum TurnStyle: String, CaseIterable, Sendable {
    /// A question or a small task is just answered — text, tool calls, an answer. The phase card and the plan
    /// panel appear only when the work is big enough to be planned: the agent wrote a step list, a goal, a
    /// queue task. The default.
    case automatic
    /// Every turn gets the Planning → Execution → Results card.
    case alwaysPlan
    /// No ordinary turn gets it (a /goal and a queue task still do).
    case conversational

    public var label: String {
        switch self {
        case .automatic: "Automatic"
        case .alwaysPlan: "Always plan"
        case .conversational: "Just talk"
        }
    }

    public var detail: String {
        switch self {
        case .automatic: "Questions and small tasks are simply answered. The plan card appears when the agent lays out steps, or for a goal or a queue task."
        case .alwaysPlan: "Every turn shows Planning → Execution → Validation → Results."
        case .conversational: "The agent talks, uses its tools and answers — no plan card. A /goal or a queue task still gets one."
        }
    }
}

extension AppConfig {
    // MARK: - The shield's custom terms
    //
    // Custom terms are client and patient names, so they live in the Keychain (one item), not in the settings
    // file. An earlier build kept them in the file: they move over once, and leave the file only when the Keychain
    // has them. A Keychain that can't be read never costs terms — the file keeps its copy, and nothing is written
    // over what the Keychain may still hold unless the user changes the terms.

    static let termsService = AppIdentity.KeychainService.shield
    static let termsAccount = "terms"

    /// Read the terms: the Keychain's — unless the settings file still has a list, which is then the newer one (the
    /// file keeps terms only while the Keychain couldn't take them).
    fileprivate func loadTerms() {
        let inFile = shield.customTerms
        loadedTerms = inFile
        switch secrets.lookup(service: Self.termsService, account: Self.termsAccount) {
        case .found(let stored):
            let saved = Self.decodeTerms(stored)
            keychainTerms = saved
            if inFile.isEmpty {
                shield.customTerms = saved
                loadedTerms = saved
            }
        case .missing:
            keychainTerms = []
        case .unavailable:
            keychainTerms = nil
        }
    }

    /// The shield's settings to the file, its terms to the Keychain.
    fileprivate func persistShield() {
        let terms = shield.customTerms
        if keychainTerms != terms, keychainTerms != nil || terms != loadedTerms, writeTerms(terms) {
            keychainTerms = terms
        }
        var file = shield
        if keychainTerms == terms { file.customTerms = [] }
        if let data = try? JSONEncoder().encode(file) { defaults.set(data, forKey: Keys.shield) }
    }

    /// Write the terms and read them back: only a Keychain that has them lets the file's copy go.
    private func writeTerms(_ terms: [String]) -> Bool {
        let value = terms.isEmpty ? nil : (try? JSONEncoder().encode(terms)).map { String(decoding: $0, as: UTF8.self) }
        secrets.write(value, service: Self.termsService, account: Self.termsAccount)
        switch secrets.lookup(service: Self.termsService, account: Self.termsAccount) {
        case .found(let stored): return Self.decodeTerms(stored) == terms
        case .missing: return terms.isEmpty
        case .unavailable: return false
        }
    }

    nonisolated static func decodeTerms(_ stored: String) -> [String] {
        if let list = try? JSONDecoder().decode([String].self, from: Data(stored.utf8)) { return list }
        return stored.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

/// What the user chose for one chat: skills selected by hand, and whether the
/// model may also pick skills itself.
public struct SessionSkillSelection: Codable, Hashable, Sendable {
    public var pinned: [String] = []
    public var auto: Bool = true
    public init(pinned: [String] = [], auto: Bool = true) {
        self.pinned = pinned
        self.auto = auto
    }
}

/// How a configured route is named in model controls: the user's nickname first, then the model only when it adds
/// information. `resolvedModel` is the live id a server reported (a Swapper can change it without editing the route).
public struct RouteDisplayLabel: Equatable, Sendable {
    public let title: String
    public let model: String?

    public init(route: ProviderProfile, resolvedModel: String? = nil) {
        var resolved = route
        if let live = resolvedModel?.trimmingCharacters(in: .whitespacesAndNewlines), !live.isEmpty {
            resolved.model = live
        }
        let model = resolved.friendlyModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let nickname = route.name.trimmingCharacters(in: .whitespacesAndNewlines)
        title = nickname.isEmpty ? (model.isEmpty ? "No model" : model) : nickname
        self.model = model.isEmpty || model == title ? nil : model
    }

    /// The compact form for a one-line status such as Active Agents: "Work box · qwen3.8".
    public var combined: String { [title, model].compactMap { $0 }.joined(separator: " · ") }
}

public extension ProviderProfile {
    /// A local server needs no key and should not be nagged for one.
    var needsAPIKey: Bool {
        switch kind {
        case .ollama, .lmStudio: return false
        case .openAICompat: return !isLoopbackOrLAN
        case .openAI, .openRouter: return true
        // A Bedrock route signs with an AWS sign-in; only one without a profile uses a Bedrock API key.
        case .bedrock: return awsProfile == nil
        // Guardian signs in with the account login; the session token is stored like a key.
        case .guardian: return false
        }
    }

    var isLoopbackOrLAN: Bool {
        guard let host = URL(string: baseURL)?.host else { return false }
        if host == "localhost" || host.hasSuffix(".local") { return true }
        if host.hasPrefix("127.") || host.hasPrefix("10.") || host.hasPrefix("192.168.") { return true }
        // 172.16.0.0 – 172.31.255.255
        if host.hasPrefix("172.") {
            let second = host.split(separator: ".").dropFirst().first.flatMap { Int($0) } ?? 0
            return (16...31).contains(second)
        }
        return false
    }

    /// The user's route nickname, with the model as the fallback only when no nickname was saved.
    var displayName: String { RouteDisplayLabel(route: self).title }

    /// A nickname-first label, optionally using the model id the server resolves this route to right now.
    func displayLabel(resolvedModel: String? = nil) -> RouteDisplayLabel {
        RouteDisplayLabel(route: self, resolvedModel: resolvedModel)
    }
}
