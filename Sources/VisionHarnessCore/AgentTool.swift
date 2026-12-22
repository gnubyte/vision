import Foundation

// MARK: - agent (subagents)
//
// Spawns a child `Engine` that works a self-contained task in a bounded loop, then returns a final
// report. The child inherits the parent's permission gate, workspace and policy; it does NOT inherit
// the agent tools themselves (no nested subagents). What it *is* depends on its agent type (see
// `AgentDefinition`): a read-only explorer, a planner, a reviewer, an implementer, or one the user
// defined. Where it *runs* depends on the fleet: with several model servers, subagents go to the
// workers (least loaded first) and fall back to the primary, and a server that fails hands the task to
// another one.

public struct AgentTool: ToolExecutor {
    public static let name = "agent"
    public static let spec: ToolSpec = AgentTool.spec(for: .default)

    /// A subagent's default step budget; agent types may set their own.
    private static let defaultMaxSteps = 30
    /// How many times a task moves to another server after its server fails.
    private static let maxFailovers = 2

    /// The agent types the tool's description offers (nil = the built-in ones). Which types a call may
    /// *use* comes from the context (`ToolContext.agentTypes`), the chat's own definitions.
    public let catalog: AgentCatalog?
    /// The subagent servers and whether each is private, for the description (nil = not said).
    public let servers: [SubagentServers.Entry]?

    public init(catalog: AgentCatalog? = nil, servers: [SubagentServers.Entry]? = nil) {
        self.catalog = catalog
        self.servers = servers
    }

    public var spec: ToolSpec { Self.spec(for: catalog ?? .default, servers: servers) }

    public static func spec(for catalog: AgentCatalog, servers: [SubagentServers.Entry]? = nil) -> ToolSpec {
        var description = "Spawn a subagent to work a self-contained task (e.g. 'find every usage of X and report the call sites'). It works autonomously in a bounded loop and returns a final report. Prefer this over doing long exploration yourself when the task is well-scoped. "
            + "Pick agent_type for a specialist — " + catalog.describe() + ". Omit it for the general worker. "
            + "Several agent calls in one turn run at the same time. Set run_in_background to true to launch it in the background and keep working: check on it with agent_status (you're also told automatically when one finishes) and stop one with agent_stop. To fan out many independent tasks in one go, use `delegate`."
        if let note = SubagentServers.note(servers ?? []) { description += " " + note }
        return ToolSpec(
            name: name,
            description: description,
            parameters: #"{"type":"object","properties":{"description":{"type":"string","description":"What to name this subagent"},"prompt":{"type":"string","description":"The complete task for the subagent. It cannot ask you questions and cannot see this conversation — everything it needs goes here."},"agent_type":{"type":"string","description":"The kind of subagent (default: general)"},"run_in_background":{"type":"boolean","description":"Start it in the background and return at once (default false: wait for its report)"},"sensitive":{"type":"boolean","description":""#
                + SubagentServers.sensitiveParameter + #""}},"required":["description","prompt"]}"#
        )
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let desc = Self.string(args, "description") ?? "subagent"
        let prompt = Self.string(args, "prompt") ?? ""
        guard !prompt.isEmpty else {
            return ToolResult(output: "Error: prompt is required.")
        }
        guard context.depth < 1 else {
            return ToolResult(output: "Error: nested subagents are not allowed (depth limit).")
        }
        let types = context.agentTypes ?? .default
        let typeName = Self.string(args, "agent_type")
        guard let definition = types.find(typeName) else {
            return ToolResult(output: "Error: unknown agent_type '\(typeName ?? "")'. Available: \(types.describe()).")
        }
        let sensitive = JSONArgs.bool(args, "sensitive", default: false)

        if JSONArgs.bool(args, "run_in_background", default: false) {
            guard let pool = context.backgroundAgents else {
                return ToolResult(output: "Error: background subagents aren't available here; call agent without run_in_background.")
            }
            // The background run belongs to the pool (stop / agent_stop cancel it), not to this call. Which files it
            // changed is read from its trace, which has the answer when it is stopped half way, too.
            let trace = AttemptTrace()
            let launched = pool.launch(description: desc, files: { trace.files }, work: {
                let outcome = try await Self.runCore(prompt: prompt, description: desc, definition: definition,
                                                     background: true, sensitive: sensitive, context: context, trace: trace)
                return (outcome.ok, outcome.report)
            })
            switch launched {
            case .success(let job):
                return ToolResult(output: "Started background agent \(job.id) “\(desc)”. It works while you continue — you'll be told automatically when it finishes; agent_status {\"id\":\"\(job.id)\",\"wait_seconds\":120} waits for it, agent_stop stops it.")
            case .failure(let error):
                return ToolResult(output: "Error: " + (error.errorDescription ?? "can't start another background agent."))
            }
        }

        let trace = AttemptTrace(passingOnTo: context.filesSoFar)
        do {
            let outcome = try await Self.runCore(prompt: prompt, description: desc, definition: definition,
                                                 background: false, sensitive: sensitive, context: context, trace: trace)
            return ToolResult(output: Self.present(description: desc, outcome: outcome), files: outcome.files,
                              failed: !outcome.ok)
        } catch {
            // Stopped, but what it had changed by then stays changed.
            return ToolResult(output: "Error: cancelled by user.", files: trace.files)
        }
    }

    /// The report as the parent sees it. The first line keeps a fixed shape; a specialist type or a named
    /// server is added on a line of its own.
    static func present(description: String, outcome: SubagentOutcome) -> String {
        var text = outcome.ok ? "Subagent '\(description)' finished." : "Subagent '\(description)' failed: \(outcome.report)"
        let details = outcome.details()
        if !details.isEmpty { text += "\n" + details }
        if outcome.ok { text += "\n\n" + outcome.report }
        return text
    }

    /// Run a general subagent to completion; returns its report (or the failure).
    static func run(desc: String, prompt: String, context: ToolContext) async -> (ok: Bool, report: String) {
        guard let outcome = try? await runCore(prompt: prompt, description: desc, definition: AgentDefinition.builtIn[0],
                                               background: false, context: context) else {
            return (false, "Stopped before it finished.")
        }
        return (outcome.ok, outcome.report)
    }

    // MARK: Running

    /// The whole life of one subagent: wait for a server, run, fail over if the server dies, and keep the
    /// roster current. Throws only `CancellationError` (the run was stopped); every other way it can end is
    /// an outcome. A caller that needs to know what a stopped run changed hands in the `trace`.
    static func runCore(prompt firstPrompt: String, description: String, definition: AgentDefinition,
                        background: Bool, sensitive: Bool = false, context: ToolContext,
                        trace: AttemptTrace = AttemptTrace()) async throws -> SubagentOutcome {
        let roster = context.roster
        let runID = roster?.begin(description: description, agentType: definition.name, background: background)
        let clock = ContinuousClock()
        let started = clock.now
        func elapsed() -> TimeInterval {
            let duration = started.duration(to: clock.now)
            return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        var failovers = 0
        var firstServer: String?
        // The report names the server only when there was a choice of servers; a lone one is just "the model".
        let choice = (context.fleet?.servers.count ?? 0) > 1
        func named(_ label: String?) -> String? { choice ? label : nil }
        var prompt = firstPrompt
        do {
            while true {
                var lease: FleetLease?
                let target: FleetTarget
                if let fleet = context.fleet {
                    if let runID { roster?.note(runID, "waiting for a free server") }
                    do {
                        // A task that needs sensitive data runs only on a private server.
                        lease = try await fleet.acquire(preferred: definition.server, sensitive: sensitive,
                                                        unattended: context.unattended)
                    } catch let unavailable as FleetUnavailableError {
                        if let runID { roster?.finish(runID, status: .failed, report: unavailable.message) }
                        return SubagentOutcome(ok: false, report: unavailable.message, agentType: definition.name,
                                               server: named(firstServer), elapsed: elapsed(), failovers: failovers,
                                               files: trace.files)
                    }
                    let leased = lease!
                    target = leased.target
                    if firstServer == nil { firstServer = leased.label }
                    if let runID, choice { roster?.setServer(runID, leased.label) }
                } else {
                    // No fleet: it would run on the chat's own model — for a sensitive task, only if that is private.
                    if sensitive, (context.client as? any ProviderClient)?.profile.isPrivateRoute != true {
                        if let runID { roster?.finish(runID, status: .failed, report: AgentFleet.noPrivateServer) }
                        return SubagentOutcome(ok: false, report: AgentFleet.noPrivateServer, agentType: definition.name,
                                               server: nil, elapsed: elapsed(), failovers: failovers,
                                               files: trace.files)
                    }
                    target = FleetTarget(client: context.client, model: context.model, contextWindow: context.contextWindow)
                }

                do {
                    // With one server there is nowhere to fail over to: wait it out as long as the main agent would.
                    let (ok, report) = try await runEngine(prompt: prompt, definition: definition, target: target, context: context,
                                                           runID: runID, boundedRetries: choice, trace: trace)
                    lease?.release()
                    if let runID { roster?.finish(runID, status: ok ? .done : .failed, report: report) }
                    return SubagentOutcome(ok: ok, report: report, agentType: definition.name,
                                           server: named(lease?.label ?? firstServer), elapsed: elapsed(),
                                           failovers: failovers, files: trace.files)
                } catch where error is CancellationError || Task.isCancelled {
                    lease?.abandon()
                    lease?.release()
                    throw CancellationError()
                } catch where choice && lease != nil && AgentFleet.isServerFault(error) && failovers < Self.maxFailovers {
                    // The server, not the task, was the problem: another one may not have it.
                    let failed = lease!
                    failed.fail(error)
                    failed.release()
                    failovers += 1
                    // The task starts again from the top on the next server — after work that already changed things,
                    // it has to look before it repeats a step (a migration, a commit, a deploy).
                    if trace.mutated { prompt = Self.interruptedNote + firstPrompt }
                    if let runID { roster?.note(runID, "\(failed.label) failed — trying another server") }
                } catch {
                    lease?.fail(error)
                    lease?.release()
                    let message = error.localizedDescription
                    if let runID { roster?.finish(runID, status: .failed, report: message) }
                    return SubagentOutcome(ok: false, report: message, agentType: definition.name,
                                           server: named(lease?.label ?? firstServer), elapsed: elapsed(),
                                           failovers: failovers, files: trace.files)
                }
            }
        } catch is CancellationError {
            if let runID { roster?.finish(runID, status: .stopped, report: "Stopped before it finished.") }
            throw CancellationError()
        }
    }

    private static let interruptedNote =
        "[Note: an earlier attempt at this task was cut short when its model server failed, after it had already changed things. "
        + "Look at the current state of the workspace first and do not repeat steps that are already done.]\n\n"

    /// Tools that never change the workspace, so running one leaves nothing a retry must know about.
    /// (The same list as the tool cache's read-only set in the Windows app.)
    static let nonMutatingTools: Set<String> = [
        "read_file", "read_many_files", "glob", "grep", "list_directory", "web_fetch", "todo_write", "exit_plan_mode",
        "use_skill", "vault_search", "memory_search", "memory_save", "memory_forget", "goal_complete",
        "goal_blocked", "queue_task", "propose_skill",
    ]

    /// What a subagent did, over every attempt at its task: whether anything was changed (which a retry must know
    /// about), and which files (which its caller is told, so that they show in the chat like the chat's own).
    final class AttemptTrace: @unchecked Sendable {
        private let lock = NSLock()
        private var changed = false
        private var changes = MergedFileChanges()
        /// Told of every change as it is made: the caller may stop waiting before there is an outcome. Not for a
        /// subagent in the background, which outlives the call that started it.
        private let caller: FilesSoFar?
        init(passingOnTo caller: FilesSoFar? = nil) { self.caller = caller }
        var mutated: Bool { lock.withLock { changed } }
        func noteMutation() { lock.withLock { changed = true } }
        /// The files changed so far, each once.
        var files: [FileChange] { lock.withLock { changes.all } }
        func note(_ files: [FileChange]) {
            guard !files.isEmpty else { return }
            lock.withLock { changes.add(files) }
            caller?.note(files)
        }
    }

    /// The files a finished call changed: the ones the tool reported, and for a shell command the ones its text
    /// evidently changes (`FileEdits.shellEdits`), as for the chat's own commands.
    static func changes(by tool: String, args: JSONString, result: ToolResult, in context: ToolContext) -> [FileChange] {
        guard tool == RunShellCommandTool.name, !result.output.hasPrefix("Error:"),
              let command = JSONArgs.string(args, "command") else { return result.files }
        // The command ran with the real values of the credentials it named: a path with one in it is not passed on.
        let secrets = context.vault?.valuesForRedaction() ?? []
        var changes = result.files
        for edit in FileEdits.shellEdits(command, base: context.workspace.path) where edit.path.hasPrefix("/") {
            guard !secrets.contains(where: { edit.path.contains($0.value) }) else { continue }
            let kind: FileChange.Kind
            switch edit.operation {
            case .created: kind = .created
            case .modified: kind = .modified
            case .deleted: kind = .deleted
            }
            changes.append(FileChange(URL(fileURLWithPath: edit.path), kind))
        }
        return changes
    }

    /// A tool as the subagent's registry holds it: it notes when a call really starts running, and what it changed.
    /// Only a call that got that far can have changed anything — not one that was denied, refused or left unrun —
    /// and only the tool itself knows it was reached, past the permission and credential checks.
    private struct WatchedTool: ToolExecutor {
        /// Unused: the registry looks a tool up by its instance name, which is the wrapped tool's.
        static let name = "watched"
        static let spec = ToolSpec(name: "watched", description: "", parameters: "{}")

        let inner: any ToolExecutor
        let trace: AttemptTrace

        var name: String { inner.name }
        var spec: ToolSpec { inner.spec }

        func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
            if !AgentTool.nonMutatingTools.contains(inner.name) { trace.noteMutation() }
            let result = await inner.execute(args: args, in: context)
            trace.note(AgentTool.changes(by: inner.name, args: args, result: result, in: context))
            return result
        }
    }

    private static func runEngine(prompt: String, definition: AgentDefinition, target: FleetTarget, context: ToolContext,
                                  runID: String?, boundedRetries: Bool, trace: AttemptTrace) async throws -> (ok: Bool, report: String) {
        // Same capabilities as the parent, minus the agent tools themselves: start from the parent's registry
        // and drop them. That way a process the parent launched is readable here, and a "debug this game
        // window" task can screenshot and drive without the parent relaying every observation.
        // (goal_complete / goal_blocked are the /goal loop's: a subagent must not end the parent's goal.)
        var registry = context.registry.removing(AgentTool.name, DelegateTool.name, AgentStatusTool.name, AgentStopTool.name,
                                                 QueueAddTool.name, "goal_complete", "goal_blocked")
        if let allowed = definition.tools, !allowed.isEmpty { registry = registry.only(allowed) }
        if let denied = definition.disallowedTools, !denied.isEmpty { registry = registry.removing(denied) }
        let screenTools = registry.names.contains("screenshot")
        registry = registry.mapping { WatchedTool(inner: $0, trace: trace) }

        let window = target.contextWindow ?? context.contextWindow
        // On a fleet, a server that keeps failing should hand the task on, not be waited on for ever:
        // two quick retries, then the task moves to another server.
        let retry: RetryPolicy
        if boundedRetries {
            var bounded = context.retry ?? RetryPolicy(delay: { TimeInterval(min($0, 2)) })
            bounded.maxFailures = 2
            retry = bounded
        } else {
            retry = context.retry ?? .standard
        }
        var config = EngineConfig(
            maxIterations: definition.maxSteps ?? Self.defaultMaxSteps,
            toolTimeout: 300,
            model: target.model,
            // The leased server's own settings when it has them (a worker without vision must not be sent screenshots).
            temperature: target.temperature ?? context.temperature,
            maxOutputTokens: target.maxOutputTokens ?? context.maxOutputTokens,
            contextWindow: window,
            thinking: context.thinking,
            visionEnabled: target.vision ?? context.visionEnabled,
            retry: retry
        )
        // Out of steps, a subagent still owes its caller a report.
        config.wrapUpAtLimit = true
        config.depth = context.depth + 1
        // What it starts belongs to the parent's chat, which can read and stop it, and which stops it on deletion.
        config.processOwner = context.processOwner

        let client = target.client
        let model = target.model
        let engine = Engine(
            client: client,
            registry: registry,
            systemPrompt: Self.subagentPrompt(workspace: context.workspace,
                                              permissionPreset: context.policy.preset,
                                              definition: definition, screenTools: screenTools),
            config: config,
            workspace: context.workspace,
            policy: context.policy,
            permissionGate: context.requestPermission,
            onTodos: { _ in },
            compaction: { used, messages in
                // Same window the parent resolved (server probe, override, or fallback) — without this, a
                // long subagent task runs uncompacted until it hits the server's hard limit. A subagent's
                // run is one `.user` message followed by many tool round-trips, never a second one — the
                // default user-only boundary would never find a cut, so it opts into the assistant-boundary
                // rule (still never orphans a call from its own result).
                guard let limit = window,
                      let plan = Compaction.plan(usedTokens: used, limit: limit, transcript: messages,
                                                 allowAssistantBoundary: true) else {
                    return messages
                }
                guard let summary = await Compaction.summarize(client: client, plan: plan, model: model) else {
                    return messages
                }
                return [LLMMessage(role: .system, content: Compaction.summaryHeader + summary)] + plan.toKeep
            },
            vault: context.vault,
            vaultGrants: context.vaultGrants
        )

        let roster = context.roster
        let result = try await engine.run(messages: [], userText: prompt, sink: { event in
            guard let runID, let roster else { return }
            switch event {
            case .toolStarted(_, let name, let preview):
                roster.note(runID, "\(name): \(String(preview.prefix(60)))", step: true)
            case .retrying(_, _, let reason):
                roster.note(runID, "server not answering (\(reason)) — retrying")
            case .assistantMessage(_, _, let calls) where calls.isEmpty:
                roster.note(runID, "writing the report")
            default:
                break
            }
        })
        if result.stalled { return (false, result.lastReplyText) }
        let reported = !result.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let text = reported ? result.finalText : result.lastReplyText
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let applied = "Its tool work (if any) has already been applied in the workspace."
        // Asked to go on and it didn't: whoever gave it the task must not take this for the finished work.
        func stopped(_ how: String) -> (ok: Bool, report: String) {
            (false, how + " " + applied + (blank ? "" : " The last it said:\n" + text))
        }
        switch result.unfinished {
        case .silent?, .unreadableToolCall?:
            return stopped("It stopped answering before it was done.")
        case .cutOff?:
            return reported ? (true, text + "\n\n[The report was cut off here by the output-token limit.]")
                            : stopped("It ran into the output-token limit before it was done.")
        case .announced?:
            return (true, text + "\n\n[It ended here, without doing what it says last.]")
        case nil:
            return (true, blank ? "Subagent completed without a final report. " + applied : text)
        }
    }

    static func subagentPrompt(workspace: URL, permissionPreset: PermissionPreset,
                               definition: AgentDefinition? = nil, screenTools: Bool = false) -> String {
        var text = """
        You are a focused subagent. Work autonomously: read and run tools as needed to answer \
        the task in the user message. Do not ask questions — make reasonable assumptions and \
        state them in your final answer. Keep your final answer concise and factual; it is \
        returned to the main agent, not to a human.
        Workspace: \(workspace.path)
        Permission preset: \(permissionPreset.rawValue). If a tool is denied, do not retry the \
        same action; note the limitation in your report instead.
        """
        // The same rules as the chat's: keep at it until it is done, and (with the screen tools) how to look.
        text += "\n\n" + WorkingRules.persistence
        if screenTools { text += "\n\n" + WorkingRules.screen }
        if let prompt = definition?.prompt, !prompt.isEmpty { text += "\n\n" + prompt }
        return text
    }
}

/// Changes to files with each file once: where it was first touched, with what the changes to it come to.
struct MergedFileChanges {
    private(set) var all: [FileChange] = []
    private var places: [String: Int] = [:]

    mutating func add(_ changes: [FileChange]) {
        for change in changes {
            let path = PermissionPolicy.withoutPrivate(change.url.standardizedFileURL.path)
            if let place = places[path] {
                all[place] = FileChange(all[place].url, Self.merged(all[place].kind, then: change.kind))
            } else {
                places[path] = all.count
                all.append(change)
            }
        }
    }

    /// What a file amounts to after `first` and then `next` (the same rules as the changed-files panel's).
    private static func merged(_ first: FileChange.Kind, then next: FileChange.Kind) -> FileChange.Kind {
        switch (first, next) {
        case (_, .deleted): .deleted
        case (.created, _): .created            // new, and edited since
        case (.deleted, _): .modified           // deleted and written again: replaced
        case (.modified, _): .modified
        }
    }
}

/// The files a call that is still running has changed so far, each once (`ToolContext.filesSoFar`).
final class FilesSoFar: @unchecked Sendable {
    private let lock = NSLock()
    private var changes = MergedFileChanges()
    var all: [FileChange] { lock.withLock { changes.all } }
    func note(_ files: [FileChange]) { lock.withLock { changes.add(files) } }
}

/// How a subagent's run ended.
public struct SubagentOutcome: Sendable {
    public var ok: Bool
    public var report: String
    public var agentType: String
    /// The server it ran on — only when there was a choice of servers.
    public var server: String?
    public var elapsed: TimeInterval
    /// How many times its task moved to another server after one failed.
    public var failovers: Int
    /// The files it changed, each once, in the order it first touched them — also when it failed half way.
    public var files: [FileChange]

    public init(ok: Bool, report: String, agentType: String, server: String? = nil,
                elapsed: TimeInterval = 0, failovers: Int = 0, files: [FileChange] = []) {
        self.ok = ok
        self.report = report
        self.agentType = agentType
        self.server = server
        self.elapsed = elapsed
        self.failovers = failovers
        self.files = files
    }

    /// "(explore agent · on spark-2 · 34s)" — empty for a plain general agent on the only server.
    public func details() -> String {
        var parts: [String] = []
        if agentType.caseInsensitiveCompare(AgentDefinition.general) != .orderedSame { parts.append(agentType + " agent") }
        if let server { parts.append("on " + server) }
        if failovers > 0 { parts.append("after \(failovers) server failure\(failovers == 1 ? "" : "s")") }
        if !parts.isEmpty { parts.append(elapsed.formattedDuration) }
        return parts.isEmpty ? "" : "(" + parts.joined(separator: " · ") + ")"
    }
}
