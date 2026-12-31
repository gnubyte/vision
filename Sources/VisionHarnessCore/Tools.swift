import Foundation

// MARK: - Tool context / results

/// What a tool may touch while executing. Value-type, Sendable, no closures:
/// tools report side effects via `ToolResult` instead of callbacks.
public struct ToolContext: Sendable {
    public let workspace: URL
    public let policy: PermissionPolicy
    /// The live model client, so the `agent` tool can spawn a subagent.
    public let client: any LLMClient
    /// The registry, so the subagent gets the same capabilities.
    public let registry: ToolRegistry
    /// 0 = top-level session. Bounded to keep recursion sane.
    public let depth: Int
    /// Model id subagents should use (same as the parent session).
    public let model: String
    /// The parent's resolved context window (server probe, override, or
    /// fallback), so a subagent budgets auto-compaction against the real
    /// window instead of running uncompacted until it hits a hard wall.
    public let contextWindow: Int?
    /// The parent's thinking level, so subagents think as hard as it does.
    public let thinking: ThinkingLevel?
    /// Asks the user for permission; subagents inherit the parent's hook.
    public let requestPermission: @Sendable (_ id: String, _ name: String, _ detail: String) async -> Bool
    /// The credential vault and this chat's "ask first" approvals, so a
    /// subagent can use `{{vault:NAME}}` exactly like its parent.
    public let vault: CredentialVault?
    public let vaultGrants: VaultGrants
    /// Background subagents this chat has launched (`agent` with
    /// run_in_background, `agent_status`, `agent_stop`). Nil for subagents.
    public let backgroundAgents: BackgroundAgents?
    /// The model servers subagents run on (workers first, the primary as
    /// overflow). Nil = a subagent uses this run's own client.
    public let fleet: AgentFleet?
    /// Every subagent this chat has started, for the UI. Nil = not tracked.
    public let roster: AgentRoster?
    /// The kinds of subagent available (nil = the built-in ones).
    public let agentTypes: AgentCatalog?
    /// How the parent retries a model that doesn't answer; subagents follow it
    /// (nil = the standard policy).
    public let retry: RetryPolicy?
    /// The parent's model settings, which a subagent on the same server shares
    /// (a subagent on another server uses that server's — see `FleetTarget`).
    public let visionEnabled: Bool
    public let temperature: Double?
    public let maxOutputTokens: Int?
    /// The run is unattended work (a queue task, `/goal`): subagents keep off servers whose plans allow
    /// interactive use only.
    public let unattended: Bool
    /// What this chat's agent has read and written, so a write over a file that changed in the meantime is
    /// caught. Nil = not tracked.
    public let fileLedger: FileLedger?
    /// The chat whose background processes (`process_start` and friends) this run sees and owns: the root chat's
    /// id, which subagents inherit. Nil = processes that belong to no chat.
    public let processOwner: String?
    /// Which files other agents are changing right now, in this chat and in the others: a tool that is about to
    /// change one asks first (see `refusal(changing:)`). Nil = nobody keeps track.
    public let claims: WorkspaceClaims?
    /// Who this run is to the claims: one subagent's task, or the chat's own agent.
    public let claimant: Claimant?
    /// Where a tool that works for a long time (a subagent) notes the files it changes as it goes, for the engine to
    /// read when it stops waiting for the call. Set for each call; nil = nobody asks.
    var filesSoFar: FilesSoFar?
    /// Where a clip is kept, for the chat to play. Nil = this run's clips reach nobody (a subagent's).
    public var attachments: AttachmentStore?
    /// The run's plan as it is now, for `todo_write` to change. (What comes of it goes back in `ToolResult.todos`.)
    public var todos: [TodoItem] = []
    /// The run works on that plan, rather than finding one left over from an earlier request.
    public var todosAreCurrent = false
    /// …or so it seems: nobody has said so yet (see `PlanKeeper`).
    var todosAreAGuess = false

    public init(workspace: URL, policy: PermissionPolicy,
                client: any LLMClient, registry: ToolRegistry, depth: Int = 0,
                model: String = "", contextWindow: Int? = nil, thinking: ThinkingLevel? = nil,
                requestPermission: @escaping @Sendable (_ id: String, _ name: String, _ detail: String) async -> Bool = { _, _, _ in true },
                vault: CredentialVault? = nil, vaultGrants: VaultGrants = VaultGrants(),
                backgroundAgents: BackgroundAgents? = nil,
                fleet: AgentFleet? = nil, roster: AgentRoster? = nil, agentTypes: AgentCatalog? = nil,
                retry: RetryPolicy? = nil, visionEnabled: Bool = true,
                temperature: Double? = nil, maxOutputTokens: Int? = nil, unattended: Bool = false,
                fileLedger: FileLedger? = nil, processOwner: String? = nil,
                claims: WorkspaceClaims? = nil, claimant: Claimant? = nil) {
        self.workspace = workspace
        self.policy = policy
        self.client = client
        self.registry = registry
        self.depth = depth
        self.model = model
        self.contextWindow = contextWindow
        self.thinking = thinking
        self.requestPermission = requestPermission
        self.vault = vault
        self.vaultGrants = vaultGrants
        self.backgroundAgents = backgroundAgents
        self.fleet = fleet
        self.roster = roster
        self.agentTypes = agentTypes
        self.retry = retry
        self.visionEnabled = visionEnabled
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
        self.unattended = unattended
        self.fileLedger = fileLedger
        self.processOwner = processOwner
        self.claims = claims
        self.claimant = claimant
    }
}

/// The files one chat's agent has read or written, each as it was on disk at that moment. Before the agent
/// writes a file it has seen, the ledger says whether the file has changed since — you saved it in the editor,
/// another chat's agent edited it, a formatter ran — so the write doesn't silently undo that work. A class so it
/// outlives the engine, which is rebuilt between turns.
public final class FileLedger: @unchecked Sendable {
    /// A file's state on disk: when it was last modified, and its size.
    public struct Stamp: Equatable, Sendable {
        public var modified: Date
        public var size: Int

        public init(modified: Date, size: Int) {
            self.modified = modified
            self.size = size
        }
    }

    private let lock = NSLock()
    private var seen: [String: Stamp] = [:]

    public init() {}

    /// The file's state on disk now; nil when there is no such file.
    public static func stamp(of url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Stamp(modified: modified, size: (attributes[.size] as? NSNumber)?.intValue ?? 0)
    }

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    /// The agent has just read or written `url`: remember it as it is now.
    public func note(_ url: URL) {
        let stamp = Self.stamp(of: url)
        lock.withLock { seen[Self.key(url)] = stamp }
    }

    /// Whether the agent has read or written `url`.
    public func hasSeen(_ url: URL) -> Bool { lock.withLock { seen[Self.key(url)] != nil } }

    /// Whether `url` is no longer as the agent last saw it. False for a file it has never read or written (there
    /// is nothing to compare with), and for one that is unchanged.
    public func changedSinceSeen(_ url: URL) -> Bool {
        guard let known = lock.withLock({ seen[Self.key(url)] }) else { return false }
        return Self.stamp(of: url) != known
    }

    /// What a tool answers instead of writing over a file that changed since the agent last saw it.
    public static func staleMessage(_ url: URL) -> String {
        "Error: \(url.lastPathComponent) has changed on disk since you last read it — the user, another agent or a command edited it. Nothing was written. Read the file again, then make the change against what is there now."
    }
}

/// A side effect the UI can observe (editor auto-reload, "produced files" chips).
public struct FileChange: Hashable, Sendable {
    public enum Kind: String, Sendable { case created, modified, deleted }
    public let url: URL
    public let kind: Kind

    public init(_ url: URL, _ kind: Kind) {
        self.url = url
        self.kind = kind
    }
}

/// One structured todo, as the `todo_write` tool manages them.
public struct TodoItem: Identifiable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        case pending, inProgress = "in_progress", completed
    }
    public let id: String
    public var content: String
    public var status: Status

    public init(id: String, content: String, status: Status = .pending) {
        self.id = id
        self.content = content
        self.status = status
    }
}

/// The outcome of executing one tool call.
public struct ToolResult: Sendable {
    public let output: String
    public var files: [FileChange]
    public var todos: [TodoItem]?   // nil = this call did not manage todos
    /// Images the tool produced (screenshots, frames, viewed files). The engine
    /// hands them to the model in a follow-up message: chat-completion tool
    /// messages are text-only, so images ride on an attached user message.
    public var images: [MessageAttachment]
    /// The same pictures at the size they were captured, when `images` holds smaller copies made for the model
    /// (one for one). Only the user is shown these.
    public var originals: [MessageAttachment]
    /// The call ran but what it ran didn't work (a command that exited with an error, or ran out of time), though its
    /// output doesn't start with "Error:". The engine counts it as a failure when it looks for a run going in circles
    /// (see `CircleWatch`); the tool card shows the call as it always did.
    public var failed: Bool
    /// Clips the tool made (`record_video`). Only the user is shown them: a model gets pictures from one, in `images`,
    /// which the user is then not shown as well.
    public var clips: [RecordedClip] = []
    /// The files the call did not change because another agent has them (the output says so): whoever started the
    /// agent that asked is told which, and can finish them.
    public var refused: [RefusedFile]

    public init(output: String, files: [FileChange] = [], todos: [TodoItem]? = nil,
                images: [MessageAttachment] = [], originals: [MessageAttachment] = [], failed: Bool = false,
                refused: [RefusedFile] = []) {
        self.output = output
        self.files = files
        self.todos = todos
        self.images = images
        self.originals = originals
        self.failed = failed
        self.refused = refused
    }
}

/// A video the user is shown in the chat.
public struct RecordedClip: Hashable, Sendable {
    /// Where it is kept, under a name that says what it is of.
    public var file: AttachmentReference
    public var seconds: Double
    /// The work itself made it (a render, a trailer), rather than a recording of the work.
    public var isWorkFile: Bool

    public init(file: AttachmentReference, seconds: Double, isWorkFile: Bool = false) {
        self.file = file
        self.seconds = seconds
        self.isWorkFile = isWorkFile
    }
}

/// Fitting long tool output into what a model can take.
public enum OutputBudget {
    /// The start and the end of `text`, with a marker in the middle saying how much is missing. Keeping only the
    /// end (as the harness once did) silently dropped the top of a file or the first search hits while the footer
    /// still claimed the whole range; keeping only the start drops the error a build ends with.
    public static func middleOut(_ text: String, head: Int, tail: Int,
                                 hint: String = "ask for a narrower range to see it") -> String {
        let total = text.count
        guard total > head + tail, head >= 0, tail >= 0 else { return text }
        return String(text.prefix(head))
            + "\n… [\(total - head - tail) characters omitted here — \(hint)] …\n"
            + String(text.suffix(tail))
    }
}

// MARK: - Executor protocol

/// A concrete tool implementation. Stateless value types keep Swift 6 happy.
public protocol ToolExecutor: Sendable {
    /// Stable name — matches the Qwen Code tool names.
    static var name: String { get }
    /// The OpenAI-shape tool spec sent to the model.
    static var spec: ToolSpec { get }
    /// Instance-level identity. Built-ins inherit it from the statics; tools
    /// whose name is data rather than a type (plugins) override it.
    var name: String { get }
    var spec: ToolSpec { get }
    func execute(args: JSONString, in context: ToolContext) async -> ToolResult
}

extension ToolExecutor {
    public var name: String { Self.name }
    public var spec: ToolSpec { Self.spec }
}

extension ToolExecutor {
    /// Decode arguments into a `[String: String]`-ish bag.
    /// Concrete-type access only; use `JSONArgs` at dynamic call sites.
    internal static func string(_ json: JSONString, _ key: String) -> String? {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return nil }
        return dict[key] as? String
    }
    internal static func int(_ json: JSONString, _ key: String, default def: Int) -> Int {
        JSONArgs.int(json, key, default: def)
    }
    internal static func bool(_ json: JSONString, _ key: String, default def: Bool) -> Bool {
        JSONArgs.bool(json, key, default: def)
    }
    internal static func dict(_ json: JSONString) -> [String: Any] {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        return (obj as? [String: Any]) ?? [:]
    }
    internal static func array(_ json: JSONString, _ key: String) -> [Any] {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return [] }
        return dict[key] as? [Any] ?? []
    }
}

/// Argument-reader namespace. Callers holding an `any ToolExecutor` (or a
/// protocol metatype) can't reach the `ToolExecutor` extension's statics,
/// so these equivalents live on a concrete enum.
public enum JSONArgs {
    public static func string(_ json: JSONString, _ key: String) -> String? {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return nil }
        return dict[key] as? String
    }
    public static func int(_ json: JSONString, _ key: String, default def: Int) -> Int {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return def }
        if let n = dict[key] as? Int { return n }
        if let d = dict[key] as? Double, d.isFinite, abs(d) < 1e15 { return Int(d) }
        // Models that write tool calls as XML — and plenty that don't — send numbers as text ("120"). Ignoring
        // those silently read the wrong lines and dropped timeouts.
        if let text = dict[key] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let n = Int(trimmed) { return n }
            if let d = Double(trimmed), d.isFinite, abs(d) < 1e15 { return Int(d) }
        }
        return def
    }
    public static func bool(_ json: JSONString, _ key: String, default def: Bool) -> Bool {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return def }
        if let flag = dict[key] as? Bool { return flag }
        // "true" / "false" as text, for the same reason as numbers above.
        switch (dict[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true"?, "yes"?, "1"?: return true
        case "false"?, "no"?, "0"?: return false
        default: return def
        }
    }
    public static func dictionary(_ json: JSONString) -> [String: Any] {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        return (obj as? [String: Any]) ?? [:]
    }
}

// MARK: - Registry

public struct ToolRegistry: Sendable {
    private let tools: [any ToolExecutor]

    public init(tools: [any ToolExecutor]) {
        self.tools = tools
    }

    public var specs: [ToolSpec] { tools.map(\.spec) }

    public var names: [String] { tools.map(\.name) }

    public func tool(named name: String) -> (any ToolExecutor)? {
        tools.first { $0.name == name }
    }

    /// A copy of this registry with extra tools appended (plugin contributions).
    public func adding(_ extra: [any ToolExecutor]) -> ToolRegistry {
        ToolRegistry(tools: tools + extra)
    }

    /// A copy without the named tools (subagents lose `agent`).
    public func removing(_ names: String...) -> ToolRegistry {
        removing(names)
    }

    /// A copy without the named tools.
    public func removing(_ names: [String]) -> ToolRegistry {
        ToolRegistry(tools: tools.filter { !names.contains($0.name) })
    }

    /// A copy with only the named tools (an agent type's allow list).
    public func only(_ names: [String]) -> ToolRegistry {
        ToolRegistry(tools: tools.filter { names.contains($0.name) })
    }

    /// A copy with every tool replaced by `transform` of it.
    func mapping(_ transform: (any ToolExecutor) -> any ToolExecutor) -> ToolRegistry {
        ToolRegistry(tools: tools.map(transform))
    }

    /// The built-in tool set. `agents` are the agent types the `agent` and `delegate` tools offer in their
    /// descriptions (nil = the built-in ones); `servers`, the subagent servers and their privacy, which they name.
    public static func standard(depth: Int = 0, agents: AgentCatalog? = nil,
                                servers: [SubagentServers.Entry]? = nil) -> ToolRegistry {
        // `agent` and `delegate` are only offered at the top level: subagents don't spawn
        // subagents (keeps the permission surface and cost predictable).
        var tools: [any ToolExecutor] = [
            ReadFileTool(), WriteFileTool(), EditTool(), ListDirectoryTool(),
            ReadManyFilesTool(), GlobTool(), GrepTool(),
            RunShellCommandTool(), WebFetchTool(), TodoWriteTool(), ExitPlanModeTool(),
        ]
        if depth == 0 {
            tools.append(AgentTool(catalog: agents, servers: servers))
            tools.append(DelegateTool(catalog: agents, servers: servers))
        }
        return ToolRegistry(tools: tools)
    }

    /// The file/web subset Wanda wraps in its independent safety guard. Kept here because the concrete tool
    /// initializers are core-internal; the app chooses the control modes and adds machine/process actions.
    public static func wandaFileTools() -> [any ToolExecutor] {
        [ReadFileTool(), WriteFileTool(), EditTool(), ListDirectoryTool(), ReadManyFilesTool(),
         GlobTool(), GrepTool(), RunShellCommandTool(), WebFetchTool()]
    }

    /// Tools for background subagents (the `agent` tool starts them with
    /// run_in_background). Added by the app next to a `BackgroundAgents` pool.
    public static func backgroundAgentTools() -> [any ToolExecutor] {
        [AgentStatusTool(), AgentStopTool()]
    }

    /// Background-process tools. Separate from `standard()` so existing test
    /// registries stay deterministic and the app decides policy; permissions
    /// ride through Engine.checkPermission (shell gate) and ComputerGrants.
    public static func processes() -> [any ToolExecutor] {
        [ProcessStartTool(), ProcessReadTool(), ProcessWriteTool(), ProcessStopTool(), ProcessListTool()]
    }

    /// See/steer-the-machine tools (screenshots, windows, events). Gated by
    /// the computerToolsEnabled setting in the app and by the per-chat
    /// observe/control grants inside the engine.
    public static func machineTools() -> [any ToolExecutor] {
        [ScreenshotTool(), ListWindowsTool(), ScreenWatchTool(), UITreeTool(),
         InspectProcessTool(), MouseTool(), KeyboardTool(), FocusAppTool(), ViewImageTool()]
    }
}