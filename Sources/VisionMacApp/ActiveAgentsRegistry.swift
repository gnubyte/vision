import SwiftUI
import Observation
import VisionHarnessCore

/// Everything working right now, across every chat and mode, for the sidebar's Active Agents list.
///
/// It keeps no bookkeeping of its own: each refresh reads what the transport and the chats already track (whether
/// a turn runs, the subagent roster, the background pool, the queue's running task) and hands it to
/// `ActiveAgents.collect`. The reads are made under observation tracking, so the next change to any of them
/// schedules the next refresh — no timer of its own. While a chat runs, the app's progress clock is one of those
/// reads (a chat going quiet changes nothing else), so the list is looked at once a second then. Refreshes are at
/// most about one a second, whatever streams in between, and `agents` is only assigned when the list actually
/// changed, so a chat streaming its answer doesn't redraw the sidebar on every token.
@MainActor
@Observable
final class ActiveAgentsRegistry {
    /// The agents working now, grouped and ordered (see `ActiveAgents.collect`).
    private(set) var agents: [ActiveAgent] = []

    var count: Int { agents.count }

    /// The shortest gap between two refreshes, seconds.
    @ObservationIgnored var minimumInterval: TimeInterval = 1
    @ObservationIgnored private weak var transport: AppTransport?
    /// When each running chat was first seen running: the elapsed clock for a turn that doesn't say when it began.
    @ObservationIgnored private var runningSince: [String: Date] = [:]
    @ObservationIgnored private var pending: Task<Void, Never>?
    /// System uptime at the last refresh: a monotonic clock, so a wall clock set back can't stall the refreshes.
    @ObservationIgnored private var lastRefresh: TimeInterval = -.infinity
    /// When this registry began watching: a chat already running then may have started any time before.
    @ObservationIgnored private var watchingSince = Date.distantPast
    /// Bumped by `stop()`, so a change notice from before it can't restart the refreshes.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isRunning = false

    /// Follow `transport`'s chats until `stop()`.
    func start(_ transport: AppTransport) {
        self.transport = transport
        guard !isRunning else { return }
        isRunning = true
        generation += 1
        watchingSince = Date()
        // A chat seen running before the last stop may have finished and started again unseen since.
        runningSince = [:]
        refresh()
    }

    func stop() {
        isRunning = false
        generation += 1
        pending?.cancel()
        pending = nil
    }

    /// Read the chats now (and track them for the next change).
    func refresh() {
        guard isRunning, let transport else { return }
        lastRefresh = ProcessInfo.processInfo.systemUptime
        let generation = generation
        let clock = transport.progressClock
        let sources = withObservationTracking {
            Self.sources(sessions: transport.sessions,
                         queueTask: { transport.queue.runningTask },
                         // A running chat's own model, not the app-wide main one: a model picked for another chat
                         // (which switches the main route) must not relabel an ongoing agent (see `runningModel`).
                         model: { transport.routeLabelInUse(for: $0) },
                         runningSince: trackRunning,
                         watchingSince: watchingSince,
                         slack: minimumInterval + 2,
                         // Read only while a chat runs: then the progress clock's tick refreshes the list too, so a
                         // chat that goes quiet (which changes nothing observed) is noticed within a second.
                         now: { max(clock.now, Date()) })
        } onChange: { [weak self] in
            Task { @MainActor in self?.changed(generation: generation) }
        }
        let next = ActiveAgents.collect(sources)
        if next != agents { agents = next }
    }

    /// Something read in the last refresh changed: refresh again — soon, but not sooner than `minimumInterval`
    /// after the last one, and only once however many changes arrive meanwhile.
    private func changed(generation: Int) {
        guard isRunning, generation == self.generation, pending == nil else { return }
        let sinceLast = ProcessInfo.processInfo.systemUptime - lastRefresh
        let wait = min(minimumInterval, max(0.05, minimumInterval - sinceLast))
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.refresh()
        }
    }

    /// When `id` started running as far as this registry has seen; nil forgets it (it stopped).
    private func trackRunning(_ id: String, _ running: Bool) -> Date? {
        guard running else {
            runningSince[id] = nil
            return nil
        }
        if let since = runningSince[id] { return since }
        let now = Date()
        runningSince[id] = now
        return now
    }

    // MARK: - Reading the chats

    /// Each chat as `ActiveAgents` sees it. Reads as little as it can: an idle chat costs three properties, and the
    /// queue is only looked at once a chat is running.
    static func sources(sessions: [SessionVM], queueTask: () -> QueueTask?, model: (String) -> String?,
                        runningSince: (String, Bool) -> Date?, watchingSince: Date = .distantPast,
                        slack: TimeInterval = 3, now: () -> Date = { Date() }) -> [ActiveAgentSource] {
        var queue: QueueTask??
        var sources: [ActiveAgentSource] = []
        for vm in sessions {
            let running = vm.running
            let since = runningSince(vm.id, running)
            let runs = vm.agentRuns.filter(\.isRunning)
            let jobs = vm.runningBackgroundJobs
            guard running || !runs.isEmpty || !jobs.isEmpty else { continue }
            var source = ActiveAgentSource(id: vm.id, title: vm.title, place: place(of: vm), running: running,
                                           runs: runs, backgroundJobs: jobs)
            if running {
                if queue == nil { queue = .some(queueTask()) }
                let waiting = !vm.pendingGates.isEmpty
                // A turn that was stopped keeps its phases (they close out only when a turn completes), and some
                // runs — `/compact`, `/skill new` — begin no phases of their own: a phase that started well before
                // this run was seen starting is the last turn's, not this one's.
                let phase = vm.turnPhase.flatMap { state -> TurnPhaseState? in
                    guard state.phase != .results else { return nil }
                    if let since, since > watchingSince.addingTimeInterval(slack),
                       let start = state.startedAt, start < since.addingTimeInterval(-slack) { return nil }
                    return state
                }
                source.startedAt = vm.goal?.started ?? phase?.startedAt ?? since
                source.phase = ActiveAgents.phase(waitingForPermission: waiting, stopping: vm.stopping,
                                                  retryAttempt: vm.retry?.attempt, activity: vm.activity,
                                                  goalRound: vm.goal?.deadline == nil ? vm.goal?.round : nil,
                                                  loopRound: vm.goal?.deadline == nil ? nil : vm.goal?.round,
                                                  turnPhase: vm.turnPlanned ? phase?.phase : nil,
                                                  runningTool: vm.runningToolName,
                                                  thinking: vm.reasoningStarted != nil)
                source.model = model(vm.id)
                source.waitingForPermission = waiting
                // Only set once the quiet is long enough to mention, so the list changes when a chat crosses that
                // line, not every time a token arrives.
                if vm.quietFor(now: now(), threshold: SessionVM.inactiveAfter) != nil { source.quietSince = vm.lastProgressAt }
                if let task = queue ?? nil, task.sessionID == vm.id { source.queueTaskTitle = task.title }
                // An automation's run is named "⏰ <automation>" when it starts (see `AppTransport.runAutomation`).
                source.isAutomation = vm.title.hasPrefix("⏰")
            }
            sources.append(source)
        }
        return sources
    }

    /// Which history a chat is listed in, and so which mode shows it.
    static func place(of vm: SessionVM) -> ActiveAgentSource.Place {
        vm.isAgent ? .agentThread : vm.historyBucket == .code ? .code : .chat
    }
}

// MARK: - Acting on an agent

extension AppModel {
    /// Open the chat an active agent works in (a subagent's: the chat that started it), switching to the mode
    /// whose sidebar lists it first.
    func reveal(_ agent: ActiveAgent) {
        reveal(sessionID: agent.sessionID)
    }

    /// Open a chat, switching to the mode whose sidebar lists it first.
    func reveal(sessionID: String) {
        guard let session = transport.sessions.first(where: { $0.id == sessionID }) else { return }
        let target: WorkspaceMode = switch ActiveAgentsRegistry.place(of: session) {
        case .agentThread: .agent
        case .code: .code
        case .chat: .chat
        }
        // One step: the mode doesn't stop at a chat of its own on the way.
        open(session.id, in: target)
    }

    /// Stop an active agent, the way its own controls would.
    func stop(_ agent: ActiveAgent) {
        switch agent.stop {
        case .session(let id): transport.stopSession(id)
        case .queue(let sessionID):
            // Stopping the queue stops its task's chat; a task still winding down after Stop needs its chat stopped.
            transport.stopQueue()
            transport.stopSession(sessionID)
        case .backgroundJob(let sessionID, let jobID): transport.stopBackgroundAgent(sessionID: sessionID, id: jobID)
        case nil: break
        }
    }
}
