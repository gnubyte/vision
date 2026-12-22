import Foundation

// MARK: - delegate (parallel fan-out)

/// Runs several subtasks at once, each in its own subagent, and returns every report together. With more than one
/// model server the tasks spread across them. Tasks that change the same files, or need each other's results, run one
/// after the other (see `DelegatePlan`).
public struct DelegateTool: ToolExecutor {
    public static let name = "delegate"
    public static let spec: ToolSpec = DelegateTool.spec(for: .default)

    private static let maxTasks = 12
    private static let defaultParallel = 6
    private static let reportChars = 8_000
    /// How much of the reports a task waited for goes with its prompt: at most this much of one, and of all together.
    private static let passedOnChars = (one: 4_000, all: 12_000)

    /// The agent types the tool's description offers (nil = the built-in ones).
    public let catalog: AgentCatalog?
    /// The subagent servers and whether each is private, for the description (nil = not said).
    public let servers: [SubagentServers.Entry]?

    public init(catalog: AgentCatalog? = nil, servers: [SubagentServers.Entry]? = nil) {
        self.catalog = catalog
        self.servers = servers
    }

    public var spec: ToolSpec { Self.spec(for: catalog ?? .default, servers: servers) }

    public static func spec(for catalog: AgentCatalog, servers: [SubagentServers.Entry]? = nil) -> ToolSpec {
        var description = "Run several subtasks at the same time, each by its own subagent, and get all their reports back together. Use it when a job has parts that stand on their own — investigate three modules, review four files, implement three separate changes. Do small jobs yourself. Subtasks can't see this conversation or talk to each other, so write each prompt complete: the goal, what you already know, where to look, what to report. "
        description += "Name the `files` each one will change and give each its own: tasks that share a file run one after the other. When a task needs another's result, name that one in `after`: it starts when that is done and is given its report. Look at what was changed and run the checks before you build on the reports. "
        description += "Give each an agent_type: " + catalog.describe() + ". With several model servers the tasks are spread across them."
        if let note = SubagentServers.note(servers ?? []) { description += " " + note }
        let sensitive = SubagentServers.sensitiveParameter
        return ToolSpec(
            name: name,
            description: description,
            parameters: #"{"type":"object","properties":{"tasks":{"type":"array","minItems":1,"maxItems":12,"items":{"type":"object","properties":{"description":{"type":"string","description":"A short name for the subtask"},"prompt":{"type":"string","description":"The complete task"},"agent_type":{"type":"string","description":"The kind of subagent (default: general)"},"files":{"type":"array","items":{"type":"string"},"description":"The files, folders or globs it will change (src/api.ts, docs/, src/ui/**)"},"after":{"type":"array","items":{"type":"integer"},"description":"The numbers of the tasks that must finish first (the first task in the list is 1)"},"sensitive":{"type":"boolean","description":""#
                + sensitive + #" (This task only.)"}},"required":["description","prompt"]},"description":"The subtasks to run in parallel"},"max_parallel":{"type":"integer","description":"At most this many at once (default 6)"},"sensitive":{"type":"boolean","description":""#
                + sensitive + #" (Every task.)"}},"required":["tasks"]}"#
        )
    }

    private struct Subtask: Sendable {
        let description: String
        let prompt: String
        let definition: AgentDefinition
        var sensitive: Bool
        let files: [ClaimPath]
    }

    /// How one subtask ended.
    private struct Ending: Sendable {
        let outcome: SubagentOutcome
        /// It never started: nothing came of any of the tasks it needed.
        var skipped = false
        var word: String { skipped ? "skipped" : outcome.ok ? "finished" : "failed" }
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard context.depth < 1 else {
            return ToolResult(output: "Error: nested subagents are not allowed (depth limit).")
        }
        let arguments = JSONArgs.dictionary(args)
        var array = arguments["tasks"] as? [Any]
        // Some models send the list as a JSON string.
        if array == nil, let encoded = arguments["tasks"] as? String, let data = encoded.data(using: .utf8) {
            array = (try? JSONSerialization.jsonObject(with: data)) as? [Any]
        }
        guard let array, !array.isEmpty else {
            return ToolResult(output: "Error: tasks must be a non-empty array of {description, prompt} objects.")
        }
        guard array.count <= Self.maxTasks else {
            return ToolResult(output: "Error: at most \(Self.maxTasks) tasks at once; split the rest into a second delegate call.")
        }

        let types = context.agentTypes ?? .default
        let allSensitive = JSONArgs.bool(args, "sensitive", default: false)
        var tasks: [Subtask] = []
        for (offset, node) in array.enumerated() {
            let index = offset + 1
            guard let item = node as? [String: Any] else {
                return ToolResult(output: "Error: task \(index) is not an object.")
            }
            let prompt = ((item["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                return ToolResult(output: "Error: task \(index) has no prompt.")
            }
            let typeName = item["agent_type"] as? String
            guard let definition = types.find(typeName) else {
                return ToolResult(output: "Error: task \(index) has an unknown agent_type '\(typeName ?? "")'. Available: \(types.describe()).")
            }
            let description = ((item["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            tasks.append(Subtask(description: description.isEmpty ? "task \(index)" : description,
                                 prompt: prompt, definition: definition,
                                 sensitive: (item["sensitive"] as? Bool) ?? allSensitive,
                                 files: AgentTool.filesToChange(item["files"], by: definition, in: context)))
        }

        // The order: what each task waits for.
        let names = tasks.map(\.description)
        var after: [[Int]] = []
        for (index, node) in array.enumerated() {
            switch DelegatePlan.after(from: (node as? [String: Any])?["after"], task: index, names: names) {
            case .success(let first): after.append(first)
            case .failure(let problem): return ToolResult(output: "Error: " + problem.message)
            }
        }
        let plan: DelegatePlan
        switch DelegatePlan.make(after: after, files: tasks.map(\.files)) {
        case .success(let made): plan = made
        case .failure(let problem): return ToolResult(output: "Error: " + problem.message)
        }
        // A task is given the reports of those it waits for: after a sensitive one, it has to stay private too.
        for _ in tasks.indices {
            for index in tasks.indices where plan.after[index].contains(where: { tasks[$0].sensitive }) {
                tasks[index].sensitive = true
            }
        }

        let parallel = min(max(JSONArgs.int(args, "max_parallel", default: Self.defaultParallel), 1), Self.maxTasks)
        let traces = tasks.map { _ in AgentTool.AttemptTrace(passingOnTo: context.filesSoFar) }
        let claimants = tasks.map { AgentTool.claimant(for: $0.description, sensitive: $0.sensitive, in: context) }
        // A task gives back what it had when it ends. One that had its files kept and was stopped before it got to
        // work has nobody else to do that.
        defer { for claimant in claimants { context.claims?.end(claimant) } }
        let endings: [Ending]
        do {
            endings = try await Self.runAll(tasks, plan: plan, claimants: claimants, traces: traces, parallel: parallel,
                                            context: context)
        } catch {
            // Stopped, but what the subtasks had changed by then stays changed.
            return ToolResult(output: "Error: cancelled by user.", files: Self.merged(traces.map(\.files)))
        }
        return ToolResult(output: Self.report(tasks, endings, workspace: context.workspace),
                          files: Self.merged(endings.map(\.outcome.files)))
    }

    /// Every report in the order the tasks were given, each with the files it changed; then what is left to do because
    /// agents had to keep off each other's files.
    private static func report(_ tasks: [Subtask], _ endings: [Ending], workspace: URL) -> String {
        let done = endings.filter(\.outcome.ok).count
        let skipped = endings.filter(\.skipped).count
        var text = "Delegated \(tasks.count) task\(tasks.count == 1 ? "" : "s"): \(done) finished, \(tasks.count - done - skipped) failed"
            + (skipped > 0 ? ", \(skipped) skipped" : "") + ".\n"
        for (offset, ending) in endings.enumerated() {
            let details = ending.outcome.details()
            text += "\n## \(offset + 1). \(tasks[offset].description) — \(ending.word)\(details.isEmpty || ending.skipped ? "" : " " + details)\n"
            text += clipped(ending.outcome.report, to: reportChars) + "\n"
            if let changed = SubagentFiles.changed(ending.outcome.files, workspace: workspace) { text += "\n" + changed + "\n" }
        }
        let left = endings.enumerated().flatMap { offset, ending -> [String] in
            ending.outcome.refused.map { "- \($0.path): task \(offset + 1) was to change it, but “\($0.holder)” had it" }
        }
        if !left.isEmpty {
            text += "\n## Left for you\nThese files were not changed, because another agent had them at the time. See to them yourself:\n"
                + left.joined(separator: "\n") + "\n"
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clipped(_ report: String, to limit: Int) -> String {
        report.count > limit ? String(report.prefix(limit)) + "\n[… report truncated]" : report
    }

    /// What all the subtasks changed, each file once.
    private static func merged(_ lists: [[FileChange]]) -> [FileChange] {
        var changes = MergedFileChanges()
        for list in lists { changes.add(list) }
        return changes.all
    }

    /// Every subtask, at most `parallel` at a time, in the order they were given as far as `plan` allows. The others
    /// wait for their turn before they so much as register with the roster. (`traces` has one for each, which outlives
    /// a stop.)
    private static func runAll(_ tasks: [Subtask], plan: DelegatePlan, claimants: [Claimant],
                               traces: [AgentTool.AttemptTrace], parallel: Int,
                               context: ToolContext) async throws -> [Ending] {
        try await withThrowingTaskGroup(of: (Int, SubagentOutcome).self) { group in
            var endings = [Ending?](repeating: nil, count: tasks.count)
            var waiting = Array(tasks.indices)
            var running = 0
            while true {
                // Whose turn it is. (Again after a task is skipped: another may have waited for just that one.)
                var starting: [Int] = []
                var skipped = true
                while skipped {
                    skipped = false
                    let ended: [Bool?] = endings.map { $0?.outcome.ok }
                    for index in waiting where !starting.contains(index) {
                        switch plan.turn(of: index, ended: ended) {
                        case .wait:
                            break
                        case .start:
                            if running + starting.count < parallel { starting.append(index) }
                        case .skip:
                            endings[index] = Ending(outcome: skipping(index, plan: plan, tasks: tasks), skipped: true)
                            skipped = true
                        }
                    }
                    waiting.removeAll { endings[$0] != nil }
                }
                waiting.removeAll { starting.contains($0) }
                // All of them entered first, so that each is told of the others and whose files are whose.
                for index in starting {
                    AgentTool.enter(claimants[index], prompt: tasks[index].prompt, files: tasks[index].files,
                                    background: false, sensitive: tasks[index].sensitive, in: context)
                }
                for index in starting {
                    let task = tasks[index], trace = traces[index], claimant = claimants[index]
                    let prompt = task.prompt + reports(for: index, plan: plan, tasks: tasks, endings: endings,
                                                       workspace: context.workspace)
                    running += 1
                    group.addTask {
                        (index, try await AgentTool.runCore(prompt: prompt, description: task.description, definition: task.definition,
                                                            background: false, sensitive: task.sensitive, files: task.files,
                                                            claimant: claimant, context: context, trace: trace))
                    }
                }
                guard running > 0, let (finished, outcome) = try await group.next() else { break }
                running -= 1
                endings[finished] = Ending(outcome: outcome)
            }
            return endings.map { $0! }
        }
    }

    /// The outcome of a task that isn't worth starting: it was to build on others, and none of those got done.
    private static func skipping(_ index: Int, plan: DelegatePlan, tasks: [Subtask]) -> SubagentOutcome {
        let needed = plan.after[index].map { "\($0 + 1). \(tasks[$0].description)" }.joined(separator: ", ")
        let why = plan.after[index].count == 1 ? "the task it had to wait for didn't get done" : "none of the tasks it had to wait for got done"
        return SubagentOutcome(ok: false, report: "Not started: \(why) (\(needed)).", agentType: tasks[index].definition.name)
    }

    /// What goes with the prompt of a task that waited for others: how each of those ended, and what it reported.
    private static func reports(for index: Int, plan: DelegatePlan, tasks: [Subtask], endings: [Ending?], workspace: URL) -> String {
        let needed = plan.after[index]
        guard !needed.isEmpty else { return "" }
        let limit = min(passedOnChars.one, passedOnChars.all / needed.count)
        var text = "\n\n[This task had to wait for \(needed.count == 1 ? "another one, which has" : "others, which have") ended. What they changed is in the workspace already. Their reports:]"
        for other in needed {
            guard let ending = endings[other] else { continue }
            text += "\n\n## \(tasks[other].description) — \(ending.word)\n" + clipped(ending.outcome.report, to: limit)
            if let changed = SubagentFiles.changed(ending.outcome.files, workspace: workspace) { text += "\n" + changed }
        }
        return text
    }
}
