import AppKit
import SwiftUI
import VisionHarnessCore

/// The one way in for everything that starts agents from outside the window: Siri and Shortcuts (SiriIntents), a
/// `vision://` link (URLCommands) and the menu-bar launcher (TrayLauncher). They all reach the running app's model
/// here, and start an agent the same way — in its own chat, in the background, without taking the window.
@MainActor
enum AgentLauncher {
    /// The app's model, once the app has made it.
    private(set) static weak var model: AppModel?

    static func attach(_ model: AppModel) {
        self.model = model
    }

    /// The model, waiting a little for it when the app was launched just to answer (Siri can start it).
    static func waitForModel(timeout: TimeInterval = 15) async -> AppModel? {
        let deadline = Date().addingTimeInterval(timeout)
        while model == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return model
    }
}

/// Where a launched agent's chat lives, worked out from the request alone (no app state), so it can be tested.
struct AgentLaunchPlan: Equatable {
    /// The explicitly chosen project/folder, or nil for a session without one.
    var cwd: String?
    /// Which history a project chat is listed in.
    var bucket: SessionVM.HistoryBucket
    /// An Agent thread (Agent mode) rather than a chat.
    var isAgentThread: Bool
    /// What is sent: the prompt, or `/goal <prompt>`.
    var text: String

    static func make(_ request: AgentLaunchRequest, currentProject: String?) -> AgentLaunchPlan {
        let text = request.asGoal ? "/goal \(request.prompt)" : request.prompt
        // No mode named: code when there is a project to work in (the one asked for, else the open one).
        let mode = request.mode ?? (request.projectPath ?? currentProject != nil ? .code : .chat)
        switch mode {
        case .agent:
            // Agent mode never inherits the open Code project. A folder on the request was explicitly chosen and is
            // honored; without one the thread stays folderless.
            return AgentLaunchPlan(cwd: request.projectPath, bucket: .chat, isAgentThread: true, text: text)
        case .code:
            // Code mode with no project to work in is a chat without one.
            guard let folder = request.projectPath ?? currentProject else {
                return AgentLaunchPlan(cwd: nil, bucket: .chat, isAgentThread: false, text: text)
            }
            return AgentLaunchPlan(cwd: folder, bucket: .code, isAgentThread: false, text: text)
        case .chat:
            return AgentLaunchPlan(cwd: request.projectPath, bucket: .chat, isAgentThread: false, text: text)
        }
    }

    /// Source compatibility for the URL-confirmation caller. The old shared Agent folder is deliberately ignored;
    /// explicit folders now travel on the request itself.
    static func make(_ request: AgentLaunchRequest, currentProject: String?, agentFolder: String) -> AgentLaunchPlan {
        make(request, currentProject: currentProject)
    }
}

/// How a launch went.
enum AgentLaunchOutcome {
    case started(SessionVM)
    case failed(String)
}

/// What Siri says back, and what the launcher shows: short, in the app's voice.
enum LaunchReplies {
    static func started(_ request: AgentLaunchRequest, projectName: String?) -> String {
        let kind = request.asGoal ? "the goal " : ""
        let place = projectName.map { " on \($0)" } ?? ""
        return "Started \(kind)‘\(request.shortPrompt)’\(place) in \(AppIdentity.name)."
    }

    /// "Nothing is working in Vision." / "2 agents are working: ‘fix tests’ (Execution), ‘docs’."
    static func active(_ agents: [ActiveAgent], limit: Int = 5) -> String {
        guard !agents.isEmpty else { return "Nothing is working in \(AppIdentity.name) right now." }
        let head = agents.count == 1 ? "1 agent is working" : "\(agents.count) agents are working"
        var names = agents.prefix(limit).map { agent in
            let title = "‘\(AgentLaunchRequest.shorten(agent.title, limit: 40))’"
            if agent.needsAttention { return title + " (waiting for you)" }
            return agent.phase.map { "\(title) (\($0))" } ?? title
        }
        if agents.count > limit { names.append("and \(agents.count - limit) more") }
        return head + ": " + names.joined(separator: ", ") + "."
    }

    static func stopped(_ count: Int) -> String {
        switch count {
        case 0: "Nothing was working in \(AppIdentity.name)."
        case 1: "Stopped the agent that was working."
        default: "Stopped all \(count) agents."
        }
    }
}

extension AppModel {
    /// Start an agent for `request` in its own new chat and send it the prompt. The chat isn't selected and the
    /// window isn't brought forward unless `reveal` — Siri's agents work in the background, listed under Active
    /// Agents and in the sidebar like any other chat.
    @discardableResult
    func launchAgent(_ request: AgentLaunchRequest, reveal revealChat: Bool = false) -> AgentLaunchOutcome {
        guard config.isConfigured else {
            return .failed("\(AppIdentity.name) has no model set up yet — open it and finish setting up first.")
        }
        let plan = AgentLaunchPlan.make(request, currentProject: project?.path)
        let session: SessionVM
        if plan.isAgentThread {
            session = transport.newAgentSession(cwd: plan.cwd, select: false)
        } else {
            session = transport.newSession(cwd: plan.cwd, select: false)
            transport.setBucket(plan.bucket, of: session)
        }
        // A refused send leaves a note in the new chat saying why (the server is switching models, …).
        guard transport.send(plan.text, sessionID: session.id) else {
            return .failed("\(AppIdentity.name) couldn't start ‘\(request.shortPrompt)’ — its chat says why.")
        }
        if revealChat {
            reveal(sessionID: session.id)
            MainWindow.open()
        }
        return .started(session)
    }

    /// What is working right now, read once (the same rows as the sidebar's Active Agents).
    func activeAgentsNow() -> [ActiveAgent] {
        let registry = ActiveAgentsRegistry()
        registry.start(transport)
        defer { registry.stop() }
        return registry.agents
    }

    /// Unfold the sidebar's Active Agents list (it remembers being folded in this setting).
    func showActiveAgentsInSidebar() {
        UserDefaults.standard.set(false, forKey: "sidebarActiveAgentsCollapsed")
    }
}

/// Bringing the main window back from anywhere: the menu-bar launcher, Siri, a link.
@MainActor
enum MainWindow {
    /// The main window group's id.
    static let id = "main"

    /// SwiftUI's "open a window" for the main group, picked up from a view's environment; used when every window
    /// has been closed (daemon mode keeps the app running without one).
    static var openNew: (() -> Void)?

    static func open(makingOneIfNeeded: Bool = true) {
        // A window that can be main: not the menu-bar launcher's panel, not a sheet.
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && !$0.isSheet && !($0 is NSPanel) }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if makingOneIfNeeded {
            openNew?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}
