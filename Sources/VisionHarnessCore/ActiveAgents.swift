import Foundation

// MARK: - Active agents
//
// Everything that is working right now, across every chat and every mode: chats and code-mode chats running a
// turn, Agent mode threads, task-queue runs and automations, and the subagents and background agents those
// started. The sidebar's "Active Agents" list shows it, grouped, with a stop for each that can be stopped.
//
// Nothing here keeps its own bookkeeping: the app describes each chat as an `ActiveAgentSource` (what it already
// knows about the chat, its roster and its background pool) and `ActiveAgents.collect` turns that into the rows.
// It is pure, so the same chats always give the same list, in the same order.

/// One thing that is working right now, as the "Active Agents" list shows it.
public struct ActiveAgent: Identifiable, Hashable, Sendable {
    /// Where an agent is listed. The order of the cases is the order of the groups.
    public enum Group: Int, CaseIterable, Comparable, Sendable {
        case chats, code, agentThreads, unattended, subagents

        public var label: String {
            switch self {
            case .chats: "Chats"
            case .code: "Code Agents"
            case .agentThreads: "Agent Threads"
            case .unattended: "Queue & Automations"
            case .subagents: "Subagents & Background"
            }
        }

        public static func < (a: Group, b: Group) -> Bool { a.rawValue < b.rawValue }
    }

    /// How an agent is stopped, when it can be on its own.
    public enum Stop: Hashable, Sendable {
        /// Stop the chat's turn (and everything it started).
        case session(String)
        /// Stop the task queue (its running task, in this chat, goes back in line).
        case queue(sessionID: String)
        /// Stop one background agent of a chat.
        case backgroundJob(sessionID: String, jobID: String)
    }

    /// Unique across the list: the chat's id, or the chat's id and the run's.
    public let id: String
    public var group: Group
    public var title: String
    /// A second line of context: the subagent's type and its chat, "Queue task", "Automation".
    public var detail: String?
    /// The model (or, for a subagent, the model server) it runs on, when known.
    public var model: String?
    /// When it started working, for the elapsed time; nil when unknown.
    public var startedAt: Date?
    /// What it is doing right now ("Execution", "Running bash", "Waiting for your permission").
    public var phase: String?
    /// The chat that opens when the row is clicked: the agent's own, or the chat that started the subagent.
    public var sessionID: String
    /// Nil when it can't be stopped on its own (a foreground subagent stops with its chat's turn).
    public var stop: Stop?
    /// It is waiting for a yes or no.
    public var needsAttention: Bool
    /// Set when its turn has shown no sign of life for a while (nothing streamed, no tool, no retry): when the last
    /// one came. The row says "no activity for N min" from it.
    public var quietSince: Date?

    public init(id: String, group: Group, title: String, detail: String? = nil, model: String? = nil,
                startedAt: Date? = nil, phase: String? = nil, sessionID: String, stop: Stop? = nil,
                needsAttention: Bool = false, quietSince: Date? = nil) {
        self.id = id
        self.group = group
        self.title = title
        self.detail = detail
        self.model = model
        self.startedAt = startedAt
        self.phase = phase
        self.sessionID = sessionID
        self.stop = stop
        self.needsAttention = needsAttention
        self.quietSince = quietSince
    }

    /// "no activity for 3 min", once the turn has been quiet for at least a minute at `now`; nil otherwise.
    public func inactivity(now: Date) -> String? {
        guard let quietSince else { return nil }
        let minutes = Int(now.timeIntervalSince(quietSince) / 60)
        return minutes >= 1 ? "no activity for \(minutes) min" : nil
    }
}

/// One chat, as the active-agents list needs to see it. The app fills it in from what it already tracks.
public struct ActiveAgentSource: Sendable {
    /// Which of the app's histories the chat belongs to.
    public enum Place: Sendable { case chat, code, agentThread }

    public var id: String
    public var title: String
    public var place: Place
    /// A turn is running in the chat.
    public var running: Bool
    public var startedAt: Date?
    /// What the turn is doing (see `ActiveAgents.phase`).
    public var phase: String?
    public var model: String?
    /// The queue task the chat is working, while it is one.
    public var queueTaskTitle: String?
    /// The chat is an automation's run.
    public var isAutomation: Bool
    public var waitingForPermission: Bool
    /// When the turn last showed a sign of life, once it has been quiet for a while (see `ActiveAgent.quietSince`).
    public var quietSince: Date?
    /// The chat's subagent roster (running and finished; only the running ones are listed).
    public var runs: [AgentRun]
    /// The chat's background pool (running and finished).
    public var backgroundJobs: [BackgroundAgents.Job]

    public init(id: String, title: String, place: Place = .chat, running: Bool = false, startedAt: Date? = nil,
                phase: String? = nil, model: String? = nil, queueTaskTitle: String? = nil,
                isAutomation: Bool = false, waitingForPermission: Bool = false,
                runs: [AgentRun] = [], backgroundJobs: [BackgroundAgents.Job] = []) {
        self.id = id
        self.title = title
        self.place = place
        self.running = running
        self.startedAt = startedAt
        self.phase = phase
        self.model = model
        self.queueTaskTitle = queueTaskTitle
        self.isAutomation = isAutomation
        self.waitingForPermission = waitingForPermission
        self.runs = runs
        self.backgroundJobs = backgroundJobs
    }

    /// Anything in this chat is working: its turn, a subagent, or a background agent.
    public var hasActivity: Bool {
        running || runs.contains(where: \.isRunning) || backgroundJobs.contains { $0.status == .running }
    }
}

public enum ActiveAgents {
    /// Every agent working in `sources`, grouped (in `Group` order) and, within a group, longest-running first,
    /// so a list that is open doesn't reshuffle as agents start.
    public static func collect(_ sources: [ActiveAgentSource]) -> [ActiveAgent] {
        var agents: [ActiveAgent] = []
        for source in sources where source.hasActivity {
            if source.running { agents.append(chatAgent(source)) }
            agents.append(contentsOf: subagents(of: source))
        }
        return agents.enumerated().sorted { a, b in
            if a.element.group != b.element.group { return a.element.group < b.element.group }
            switch (a.element.startedAt, b.element.startedAt) {
            case let (x?, y?) where x != y: return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// One group's agents, as the list shows them under a heading.
    public struct Section: Identifiable, Hashable, Sendable {
        public let group: ActiveAgent.Group
        public let agents: [ActiveAgent]
        public var id: ActiveAgent.Group { group }
    }

    /// The agents in `Group` order, one section per group that has any.
    public static func grouped(_ agents: [ActiveAgent]) -> [Section] {
        ActiveAgent.Group.allCases.compactMap { group in
            let members = agents.filter { $0.group == group }
            return members.isEmpty ? nil : Section(group: group, agents: members)
        }
    }

    /// What a chat's turn is doing, in a few words: the most telling thing it knows, first match wins.
    /// `turnPhase` is the plan card's phase (nil when the turn isn't planned); `goalRound` is the `/goal` round.
    public static func phase(waitingForPermission: Bool = false, stopping: Bool = false, retryAttempt: Int? = nil,
                             activity: String? = nil, goalRound: Int? = nil, loopRound: Int? = nil,
                             turnPhase: TurnPhaseState.Phase? = nil, runningTool: String? = nil,
                             thinking: Bool = false) -> String {
        if waitingForPermission { return "Waiting for your permission" }
        if stopping { return "Stopping…" }
        if let retryAttempt { return "Retrying (attempt \(retryAttempt))" }
        if let activity = activity?.trimmingCharacters(in: .whitespacesAndNewlines), !activity.isEmpty { return activity }
        var parts: [String] = []
        if let loopRound { parts.append("Loop round \(loopRound)") }
        else if let goalRound { parts.append("Goal round \(goalRound)") }
        if let turnPhase, turnPhase != .results { parts.append(turnPhase.label) }
        if let runningTool, !runningTool.isEmpty {
            parts.append("Running \(runningTool)")
        } else if thinking {
            parts.append("Thinking")
        }
        return parts.isEmpty ? "Working" : parts.joined(separator: " · ")
    }

    // MARK: - Pieces

    private static func chatAgent(_ source: ActiveAgentSource) -> ActiveAgent {
        let group: ActiveAgent.Group
        let detail: String?
        let stop: ActiveAgent.Stop
        if let task = source.queueTaskTitle {
            group = .unattended
            detail = task == source.title ? "Queue task" : "Queue task: \(task)"
            stop = .queue(sessionID: source.id)
        } else if source.isAutomation {
            group = .unattended
            detail = "Automation"
            stop = .session(source.id)
        } else {
            switch source.place {
            case .chat: group = .chats
            case .code: group = .code
            case .agentThread: group = .agentThreads
            }
            detail = nil
            stop = .session(source.id)
        }
        return ActiveAgent(id: source.id, group: group, title: source.title, detail: detail, model: source.model,
                           startedAt: source.startedAt, phase: source.phase, sessionID: source.id, stop: stop,
                           needsAttention: source.waitingForPermission, quietSince: source.quietSince)
    }

    /// The chat's running subagents, then any running background agent the roster doesn't know about.
    /// A background subagent is in both the roster (which knows its server and what it is doing) and the
    /// background pool (which can stop it); they share the description, so each pool job is matched once.
    private static func subagents(of source: ActiveAgentSource) -> [ActiveAgent] {
        var unmatched = source.backgroundJobs.filter { $0.status == .running }
        var agents: [ActiveAgent] = []
        for run in source.runs where run.isRunning {
            var stop: ActiveAgent.Stop?
            if run.isBackground, let index = unmatched.firstIndex(where: { $0.description == run.description }) {
                stop = .backgroundJob(sessionID: source.id, jobID: unmatched[index].id)
                unmatched.remove(at: index)
            }
            let kind = run.isBackground ? "\(run.agentType), in the background" : run.agentType
            agents.append(ActiveAgent(id: "\(source.id)/\(run.id)", group: .subagents, title: run.description,
                                      detail: "\(kind) · from “\(source.title)”",
                                      model: run.server, startedAt: run.startedAt, phase: run.activity,
                                      sessionID: source.id, stop: stop))
        }
        for job in unmatched {
            agents.append(ActiveAgent(id: "\(source.id)/\(job.id)", group: .subagents, title: job.description,
                                      detail: "Background agent · from “\(source.title)”",
                                      startedAt: job.startedAt, phase: "Working", sessionID: source.id,
                                      stop: .backgroundJob(sessionID: source.id, jobID: job.id)))
        }
        return agents
    }
}
