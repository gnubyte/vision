import AppKit
import Foundation
import VisionHarnessCore

// MARK: - What a launch asks for

/// What kind of conversation an agent started from outside the window runs in.
enum AgentLaunchMode: String, CaseIterable, Identifiable, Sendable {
    case chat, code, agent
    var id: String { rawValue }

    var label: String {
        switch self {
        case .chat: "Chat"
        case .code: "Code"
        case .agent: "Agent"
        }
    }

    /// "code", "Code", "coding" all mean code mode; anything else is nil.
    init?(loose raw: String) {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "chat", "conversation": self = .chat
        case "code", "coding", "project": self = .code
        case "agent", "thread": self = .agent
        default: return nil
        }
    }
}

/// A request from outside the window — Siri, Shortcuts, a `vision://` link, the menu-bar launcher — to start an agent
/// with a prompt. It only ever creates a chat and sends it one prompt: everything the agent then does is governed by
/// the permission preset new chats start with, exactly as if the prompt had been typed.
struct AgentLaunchRequest: Equatable, Sendable {
    /// The prompt, cleaned: trimmed, no control characters but newlines and tabs.
    var prompt: String
    /// A recent project's path, or nil (the current project in code mode, no project in chat mode).
    var projectPath: String?
    /// nil: code mode when there is a project to work in, chat otherwise.
    var mode: AgentLaunchMode?
    /// Run it as `/goal`: the agent keeps working, round after round, until it declares the goal done.
    var asGoal: Bool

    /// The longest prompt accepted from outside (a little over a long page of text).
    static let maxPromptLength = 20_000

    /// A request from loosely typed input, checked: a non-empty prompt that isn't a slash command (other than
    /// `/goal`), a project that is one of `recentProjects` (by path or folder name), and a mode Vision knows.
    static func validated(prompt rawPrompt: String, project rawProject: String? = nil, mode rawMode: String? = nil,
                          goal: Bool = false, recentProjects: [String]) throws(LaunchInputError) -> AgentLaunchRequest {
        var prompt = clean(rawPrompt)
        var asGoal = goal
        // "/goal fix the tests" typed into the prompt means the same as asking for a goal.
        for prefix in ["/goal ", "/goal\n"] where prompt.lowercased().hasPrefix(prefix) {
            prompt = String(prompt.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            asGoal = true
        }
        guard !prompt.isEmpty, prompt.lowercased() != "/goal" else { throw .emptyPrompt }
        guard prompt.count <= maxPromptLength else { throw .promptTooLong }
        // Slash commands (`/clear`, a skill's `/deploy`) are for the chat's own composer, not a link.
        guard !prompt.hasPrefix("/") else { throw .slashCommand }

        var projectPath: String?
        if let rawProject, !rawProject.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let match = matchProject(rawProject, in: recentProjects) else { throw .unknownProject(rawProject) }
            projectPath = match
        }
        var mode: AgentLaunchMode?
        if let rawMode, !rawMode.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let parsed = AgentLaunchMode(loose: rawMode) else { throw .unknownMode(rawMode) }
            mode = parsed
        }
        return AgentLaunchRequest(prompt: prompt, projectPath: projectPath, mode: mode, asGoal: asGoal)
    }

    /// Trimmed, with control characters other than newline and tab removed.
    static func clean(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The recent project `raw` names: its path (`~` allowed, trailing slash or not), or its folder name, any case.
    /// Nothing outside the recent projects — a link can't point the agent at an arbitrary folder.
    static func matchProject(_ raw: String, in recentProjects: [String]) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let wanted = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
            return recentProjects.first { URL(fileURLWithPath: $0).standardizedFileURL.path == wanted }
        }
        return recentProjects.first {
            URL(fileURLWithPath: $0).lastPathComponent.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    /// The prompt shortened for a one-line confirmation ("fix the failing tests in…").
    var shortPrompt: String { Self.shorten(prompt) }

    static func shorten(_ text: String, limit: Int = 48) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        guard line.count > limit else { return line }
        return String(line.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Why a launch from outside was refused, in words fit for a Siri reply or a banner.
enum LaunchInputError: Error, Equatable {
    case emptyPrompt
    case promptTooLong
    case slashCommand
    case unknownProject(String)
    case unknownMode(String)
    case unknownCommand(String)
    case notVisionLink

    var message: String {
        switch self {
        case .emptyPrompt: "There was no task to give the agent."
        case .promptTooLong: "The task is too long (over \(AgentLaunchRequest.maxPromptLength) characters)."
        case .slashCommand: "Only a plain task or /goal can be started from outside \(AppIdentity.name)."
        case .unknownProject(let name): "“\(name)” isn't one of your recent projects in \(AppIdentity.name)."
        case .unknownMode(let mode): "“\(mode)” isn't a mode — use chat, code or agent."
        case .unknownCommand(let command): "\(AppIdentity.name) doesn't know the link command “\(command)”."
        case .notVisionLink: "That isn't a vision:// link."
        }
    }
}

// MARK: - vision:// links

/// What a `vision://` link asks for:
///
/// - `vision://agent?prompt=…&project=…&mode=chat|code|agent&goal=1` starts an agent (`new` and `start` work too;
///   `text` or `q` instead of `prompt`)
/// - `vision://goal?text=…&project=…` starts one as `/goal`
/// - `vision://agents` opens the window with the Active Agents list unfolded
/// - `vision://` or `vision://open` opens the window
enum VisionURLCommand: Equatable {
    case startAgent(AgentLaunchRequest)
    case showAgents
    case open

    static let scheme = "vision"

    static func parse(_ url: URL, recentProjects: [String]) throws(LaunchInputError) -> VisionURLCommand {
        guard url.scheme?.lowercased() == scheme,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw .notVisionLink }
        // vision://agent?… has the command as its host; vision:agent?… as its path.
        let command = (parts.host?.isEmpty == false ? parts.host! : parts.path)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        // The first value of each name wins.
        var query: [String: String] = [:]
        for item in parts.queryItems ?? [] where query[item.name.lowercased()] == nil {
            query[item.name.lowercased()] = item.value ?? ""
        }
        let prompt = query["prompt"] ?? query["text"] ?? query["q"] ?? ""
        switch command {
        case "", "open":
            return .open
        case "agents", "active":
            return .showAgents
        case "agent", "new", "start":
            let goal = ["1", "true", "yes"].contains((query["goal"] ?? "").lowercased())
            return .startAgent(try AgentLaunchRequest.validated(prompt: prompt, project: query["project"],
                                                                mode: query["mode"], goal: goal,
                                                                recentProjects: recentProjects))
        case "goal":
            return .startAgent(try AgentLaunchRequest.validated(prompt: prompt, project: query["project"],
                                                                mode: query["mode"], goal: true,
                                                                recentProjects: recentProjects))
        default:
            throw .unknownCommand(command)
        }
    }

    /// Whether the app that opened a link may start an agent without asking first. Shortcuts and Siri (what
    /// "Hey Siri, <shortcut>" and a Shortcuts "Open URL" action run as) may; a browser or any other app — a web page
    /// can open a `vision://` link — gets a confirmation showing the prompt. So does Vision itself: a link it opens is
    /// one clicked in a reply (or a file the agent wrote), which a model steered by a page or a tool's output can
    /// write. Vision's own ways to start an agent call `AppModel.launchAgent` and never go through a link.
    static func senderMayStartWithoutAsking(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        let trusted = ["com.apple.shortcuts", "com.apple.WorkflowKit", "com.apple.siri", "com.apple.Siri",
                       "com.apple.assistant"]
        return trusted.contains { bundleID.hasPrefix($0) }
    }
}

// MARK: - Receiving links

/// Takes `vision://` links from macOS. The handler is an Apple event handler installed before launch finishes, so
/// SwiftUI never sees the URL — it would otherwise open a new window for it.
@MainActor
final class URLCommandHandler: NSObject {
    static let shared = URLCommandHandler()
    /// A link arrived before launch finished: the app was opened to take it (see `applicationDidFinishLaunching`).
    private var receivedDuringLaunch = false
    private var launched = false

    /// Launch finished. Returns whether the app was opened to take a link.
    func finishLaunching() -> Bool {
        launched = true
        return receivedDuringLaunch
    }

    func install() {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:withReply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string) else { return }
        if !launched { receivedDuringLaunch = true }
        // Who sent it: Shortcuts may start an agent straight away, a browser asks first.
        let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value
        let sender = pid.flatMap { NSRunningApplication(processIdentifier: pid_t($0)) }
        let bundleID = sender?.bundleIdentifier
        let senderName = sender?.localizedName
        Task { @MainActor in await self.handle(url, senderBundleID: bundleID, senderName: senderName) }
    }

    func handle(_ url: URL, senderBundleID: String?, senderName: String?) async {
        guard let model = await AgentLauncher.waitForModel() else { return }
        let command: VisionURLCommand
        do {
            command = try VisionURLCommand.parse(url, recentProjects: model.config.liveRecentProjects.map(\.path))
        } catch {
            model.transport.banner = "A vision:// link couldn't run: \(error.message)"
            return
        }
        switch command {
        case .open:
            MainWindow.open()
        case .showAgents:
            model.showActiveAgentsInSidebar()
            MainWindow.open()
        case .startAgent(var request):
            let trusted = VisionURLCommand.senderMayStartWithoutAsking(senderBundleID)
            if !trusted {
                // Where it will really run: with no project named, code mode works in the open project.
                let plan = AgentLaunchPlan.make(request, currentProject: model.project?.path)
                // And that is where it runs: the open project can change while the alert waits (the app following a
                // chat into its new worktree), so the folder shown is pinned into the request.
                if request.projectPath == nil, !plan.isAgentThread, plan.bucket == .code, let cwd = plan.cwd {
                    request.projectPath = cwd
                }
                let place = plan.isAgentThread
                    ? plan.cwd.map { "in an Agent thread with \(URL(fileURLWithPath: $0).lastPathComponent) (\($0))" }
                        ?? "in an Agent thread (no folder required)"
                    : plan.cwd.map { "in \(URL(fileURLWithPath: $0).lastPathComponent) (\($0))" } ?? "without a project"
                guard await confirm(request, place: place, senderName: senderName) else { return }
            }
            switch model.launchAgent(request) {
            case .started:
                break
            case .failed(let why):
                model.transport.banner = why
                // Someone clicked through the confirmation: show them why nothing started.
                if !trusted { MainWindow.open() }
            }
        }
    }

    /// "Start an agent from a link?" with the whole prompt and where it would run. Only for links from apps other
    /// than Shortcuts and Siri. The alert runs from a run-loop block rather than inside this main-actor job, so the
    /// rest of the app (streaming chats, the queue) keeps going while it waits for an answer.
    private func confirm(_ request: AgentLaunchRequest, place: String, senderName: String?) async -> Bool {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    continuation.resume(returning: Self.runConfirmation(request, place: place, senderName: senderName))
                }
            }
        }
    }

    private static func runConfirmation(_ request: AgentLaunchRequest, place: String, senderName: String?) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Start an agent from a link?"
        let from = senderName.map { $0 == AppIdentity.name ? "A link clicked in \($0)" : "“\($0)”" } ?? "Another app"
        alert.informativeText = "\(from) opened a vision:// link asking \(AppIdentity.name) to start "
            + (request.asGoal ? "a /goal " : "an agent ") + "\(place) with the task below. "
            + "It runs with the permissions new chats start with."
        // The whole task, scrollable: what isn't shown here must not be sent.
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 160))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.string = request.prompt
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        text.textContainerInset = NSSize(width: 4, height: 4)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Start Agent")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
