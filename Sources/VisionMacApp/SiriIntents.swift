import AppIntents
import Foundation
import VisionHarnessCore

// Siri and Shortcuts: "Start an agent in Vision", "Run a goal in Vision", "What's Vision working on", "Stop all
// agents in Vision", "Open Vision". Each intent runs in the app (launching it if it isn't open) and reaches the
// model through `AgentLauncher`; starting an agent never brings the window forward.
//
// Siri and Shortcuts only know these intents from the Metadata.appintents folder in the bundle's Resources, which
// bundle.sh generates (SwiftPM doesn't): see "Siri and Shortcuts" in the README.

// MARK: - Parameters

/// One of the recent projects, for the Project parameter and the "Start an agent on <project>" phrase.
struct ProjectEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Project"
    static let defaultQuery = ProjectQuery()

    /// The folder's path.
    let id: String

    var name: String { URL(fileURLWithPath: id).lastPathComponent }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(id)")
    }
}

/// The recent projects that still exist, newest first; Siri matches what was said against their folder names.
struct ProjectQuery: EntityStringQuery {
    func entities(for identifiers: [ProjectEntity.ID]) async throws -> [ProjectEntity] {
        let recent = await Self.recent()
        return identifiers.filter { recent.contains($0) }.map(ProjectEntity.init(id:))
    }

    func entities(matching string: String) async throws -> [ProjectEntity] {
        let recent = await Self.recent()
        let wanted = string.trimmingCharacters(in: .whitespaces)
        return recent.filter { URL(fileURLWithPath: $0).lastPathComponent.localizedCaseInsensitiveContains(wanted) }
            .map(ProjectEntity.init(id:))
    }

    func suggestedEntities() async throws -> [ProjectEntity] {
        await Self.recent().map(ProjectEntity.init(id:))
    }

    @MainActor
    private static func recent() -> [String] {
        AppConfig.shared.liveRecentProjects.map(\.path)
    }
}

/// Chat, Code or Agent — where the agent's conversation lives.
enum LaunchModeOption: String, AppEnum {
    case chat, code, agent

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Mode"
    static let caseDisplayRepresentations: [LaunchModeOption: DisplayRepresentation] = [
        .chat: "Chat",
        .code: "Code",
        .agent: "Agent",
    ]

    var launchMode: AgentLaunchMode {
        switch self {
        case .chat: .chat
        case .code: .code
        case .agent: .agent
        }
    }
}

/// A refusal Siri reads out ("“foo” isn't one of your recent projects in Vision.").
struct VisionIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

// MARK: - Intents

struct StartAgentIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Agent"
    static let description = IntentDescription(
        "Starts an agent in Vision with a task. It works in the background, in its own chat, with the permissions new chats start with.")
    static let openAppWhenRun = false

    @Parameter(title: "Task", requestValueDialog: "What should the agent do?")
    var task: String

    @Parameter(title: "Project")
    var project: ProjectEntity?

    @Parameter(title: "Mode")
    var mode: LaunchModeOption?

    static var parameterSummary: some ParameterSummary {
        Summary("Start an agent to \(\.$task) in \(\.$project)") {
            \.$mode
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let reply = try await SiriLaunch.start(task: task, project: project?.id, mode: mode?.launchMode, goal: false)
        return .result(value: reply, dialog: "\(reply)")
    }
}

struct RunGoalIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Goal"
    static let description = IntentDescription(
        "Starts a /goal in Vision: the agent keeps working, round after round, until it declares the goal done or needs you.")
    static let openAppWhenRun = false

    @Parameter(title: "Goal", requestValueDialog: "What's the goal?")
    var goal: String

    @Parameter(title: "Project")
    var project: ProjectEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Run the goal \(\.$goal) in \(\.$project)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let reply = try await SiriLaunch.start(task: goal, project: project?.id, mode: nil, goal: true)
        return .result(value: reply, dialog: "\(reply)")
    }
}

struct ShowActiveAgentsIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Active Agents"
    static let description = IntentDescription("Says what Vision's agents are working on right now.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<[String]> {
        guard let model = await AgentLauncher.waitForModel() else { throw SiriLaunch.notRunning }
        let agents = model.activeAgentsNow()
        return .result(value: agents.map(\.title), dialog: "\(LaunchReplies.active(agents))")
    }
}

struct StopAllAgentsIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop All Agents"
    static let description = IntentDescription("Stops every agent working in Vision, the task queue included.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let model = await AgentLauncher.waitForModel() else { throw SiriLaunch.notRunning }
        let count = model.activeAgentsNow().count
        guard count > 0 || model.transport.anythingRunning else {
            return .result(dialog: "\(LaunchReplies.stopped(0))")
        }
        // Everything stops at once and work in progress is lost: a misheard "stop Vision agents" asks first.
        let what = count == 1 ? "the agent that is working" : count > 1 ? "all \(count) agents" : "everything that is working"
        try await requestConfirmation(
            result: .result(dialog: "Stop \(what) in \(AppIdentity.name), the task queue included?"),
            confirmationActionName: .custom(acceptLabel: "Stop All", acceptAlternatives: ["Stop"],
                                            denyLabel: "Cancel", denyAlternatives: [], destructive: true))
        model.stopAll()
        return .result(dialog: "\(LaunchReplies.stopped(count))")
    }
}

struct OpenVisionIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Vision"
    static let description = IntentDescription("Brings Vision's window forward.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await AgentLauncher.waitForModel()
        MainWindow.open()
        return .result()
    }
}

/// The intents' shared work: check the input as a link's would be, start the agent, word the reply.
@MainActor
enum SiriLaunch {
    static let notRunning = VisionIntentError(message: "\(AppIdentity.name) didn't finish opening. Try again in a moment.")

    static func start(task: String, project: String?, mode: AgentLaunchMode?, goal: Bool) async throws -> String {
        guard let model = await AgentLauncher.waitForModel() else { throw notRunning }
        let request: AgentLaunchRequest
        do {
            request = try AgentLaunchRequest.validated(prompt: task, project: project, mode: mode?.rawValue, goal: goal,
                                                       recentProjects: model.config.liveRecentProjects.map(\.path))
        } catch {
            throw VisionIntentError(message: error.message)
        }
        switch model.launchAgent(request) {
        case .started(let session):
            let projectName = session.isAgent ? nil : session.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
            return LaunchReplies.started(request, projectName: projectName)
        case .failed(let why):
            throw VisionIntentError(message: why)
        }
    }
}

// MARK: - Siri phrases

extension VisionShortcuts {
    /// The recent projects changed: Siri learns the new names for "Start an agent on <project>" (it only knows the
    /// ones it was last told). Only in the app itself: a test run has no App Shortcuts to update.
    @MainActor
    static func projectsChanged() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        updateAppShortcutParameters()
    }
}

/// The phrases Siri knows without any setup, and the actions Shortcuts and Spotlight list for Vision.
struct VisionShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartAgentIntent(), phrases: [
            "Start an agent in \(.applicationName)",
            "Start a \(.applicationName) agent",
            "Ask \(.applicationName) to do something",
            "New agent in \(.applicationName)",
            "Start an agent on \(\.$project) in \(.applicationName)",
        ], shortTitle: "Start Agent", systemImageName: "brain")
        AppShortcut(intent: RunGoalIntent(), phrases: [
            "Run a goal in \(.applicationName)",
            "Give \(.applicationName) a goal",
        ], shortTitle: "Run Goal", systemImageName: "target")
        AppShortcut(intent: ShowActiveAgentsIntent(), phrases: [
            "What is \(.applicationName) working on",
            "Show active agents in \(.applicationName)",
        ], shortTitle: "Active Agents", systemImageName: "cpu")
        AppShortcut(intent: StopAllAgentsIntent(), phrases: [
            "Stop all agents in \(.applicationName)",
            "Stop \(.applicationName) agents",
        ], shortTitle: "Stop All Agents", systemImageName: "stop.circle")
        AppShortcut(intent: OpenVisionIntent(), phrases: [
            "Show \(.applicationName)",
            "Bring up \(.applicationName)",
        ], shortTitle: "Open Vision", systemImageName: "macwindow")
    }
}
