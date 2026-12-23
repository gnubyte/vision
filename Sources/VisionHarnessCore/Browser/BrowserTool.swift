import Foundation

// MARK: - Where browser calls go
//
// The browser_* tools are the same whichever browser carries them out: the pane beside the chat (the Mac app's
// WKWebView tabs) or the user's own Ludworks Browser (over its local agent API). Results have the MCP shape both speak:
// text and image parts, and whether the call failed.

/// A part of a result: text, or an image (its bytes and MIME type).
public struct BrowserPart: Sendable, Equatable {
    public var text: String
    public var image: Data?
    public var mimeType: String
    /// The address of the page the picture is of.
    public var page: String?

    public init(_ text: String) {
        self.text = text
        self.image = nil
        self.mimeType = ""
    }

    public init(image: Data, mimeType: String) {
        self.text = ""
        self.image = image
        self.mimeType = mimeType
    }

    public var isImage: Bool { image != nil }
}

public struct BrowserResult: Sendable, Equatable {
    public var content: [BrowserPart]
    public var isError: Bool

    public init(content: [BrowserPart], isError: Bool) {
        self.content = content
        self.isError = isError
    }

    /// A result of lines: the text is one part; nil lines and leading empty ones are dropped.
    public static func ok(_ lines: [String?]) -> BrowserResult {
        var kept = lines.compactMap { $0 }
        while kept.first?.isEmpty == true { kept.removeFirst() }
        return BrowserResult(content: kept.isEmpty ? [] : [BrowserPart(kept.joined(separator: "\n"))], isError: false)
    }

    public static func ok(_ text: String) -> BrowserResult { ok([text]) }

    public static func fail(_ message: String) -> BrowserResult {
        BrowserResult(content: [BrowserPart(message)], isError: true)
    }

    /// All the text, in order.
    public var text: String {
        content.filter { !$0.isImage }.map(\.text).joined(separator: "\n")
    }
}

/// A browser that can't do what was asked, or can't be reached; the message says what to do.
public struct BrowserFailure: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// One call: the tool, its arguments (already coerced to the schema), and the chat making it.
public struct BrowserCall: Sendable {
    public var tool: String
    public var args: BrowserArgs
    public var chat: BrowserChat

    public init(tool: String, args: BrowserArgs, chat: BrowserChat) {
        self.tool = tool
        self.args = args
        self.chat = chat
    }
}

public protocol BrowserBackend: Sendable {
    /// "the browser pane", "Ludworks Browser": for messages.
    var name: String { get }
    /// The tools it carries out (browser_fill_login needs Ludworks Browser's password vault).
    var tools: Set<String> { get }
    func call(_ call: BrowserCall) async -> BrowserResult
    /// The address of the page a call would act on (the tab given, or the chat's current one); nil when unknown.
    /// Throws `BrowserFailure` when the browser can't be asked.
    func pageURL(chat: BrowserChat, tab: Int?) async throws -> String?
}

/// One chat's use of the browser: its current tab, the tabs it opened, what it has read of each tab's console, and the
/// sites the user let it act on. Made once per chat, so it outlives the engine being rebuilt between turns.
public final class BrowserChat: @unchecked Sendable {
    public let id: String
    public let grants = BrowserGrants()
    private let lock = NSLock()
    private var storedTitle: String
    private var storedCurrent: Int?
    private var storedOpened: Set<Int> = []
    private var seenConsoleByTab: [Int: Int] = [:]

    public init(id: String, title: String = "") {
        self.id = id
        self.storedTitle = title
    }

    /// The chat's title (Ludworks Browser labels the chat's window with it).
    public var title: String {
        get { lock.withLock { storedTitle } }
        set { lock.withLock { storedTitle = newValue } }
    }

    /// The tab calls without a tab argument go to.
    public var current: Int? {
        get { lock.withLock { storedCurrent } }
        set { lock.withLock { storedCurrent = newValue } }
    }

    /// Tabs this chat opened (browser_tabs action=close_all closes them).
    public var opened: [Int] { lock.withLock { storedOpened.sorted() } }

    public func addOpened(_ tab: Int) {
        lock.withLock { _ = storedOpened.insert(tab) }
    }

    public func removeOpened(_ tab: Int) {
        lock.withLock { _ = storedOpened.remove(tab) }
    }

    /// The number of the last console message of a tab this chat has been shown; sets the new one.
    public func seenConsole(tab: Int, now: Int) -> Int {
        lock.withLock {
            let seen = seenConsoleByTab[tab] ?? 0
            seenConsoleByTab[tab] = now
            return seen
        }
    }
}

/// Sites the user let one chat act on in the browser (click, type, send forms).
public final class BrowserGrants: @unchecked Sendable {
    private let lock = NSLock()
    private var sites: Set<String> = []

    public init() {}

    public func has(_ site: String) -> Bool {
        lock.withLock { sites.contains(site.lowercased()) }
    }

    public func grant(_ site: String) {
        lock.withLock { _ = sites.insert(site.lowercased()) }
    }
}

// MARK: - The browser_* tools as the engine runs them
//
// One executor per tool name, all sending their calls to the browser chosen in Settings. Each call is checked here: a
// vault value is never typed into a web page, and acting on a page asks first where the permission preset says so
// (`BrowserAccess`). browser_batch is split into its steps here, so every step is checked the same way.

public struct BrowserTool: ToolExecutor {
    /// Unused: the browser tools are registered under their instance names (like plugin tools).
    public static let name = "browser"
    public static let spec = ToolSpec(name: "browser", description: "", parameters: #"{"type":"object","properties":{}}"#)

    public let def: BrowserToolDef
    public let backend: any BrowserBackend
    public let chat: BrowserChat

    public init(def: BrowserToolDef, backend: any BrowserBackend, chat: BrowserChat) {
        self.def = def
        self.backend = backend
        self.chat = chat
    }

    public var name: String { def.name }
    public var spec: ToolSpec { def.spec }

    /// The tools a backend carries out, plus browser_batch, for one chat.
    public static func all(backend: any BrowserBackend, chat: BrowserChat) -> [any ToolExecutor] {
        let offered = backend.tools
        return BrowserCatalog.all
            .filter { offered.contains($0.name) || $0.name == BrowserCatalog.batch }
            .map { BrowserTool(def: $0, backend: backend, chat: chat) }
    }

    public static let vaultRefusal =
        "Error: vault values are never typed into web pages. Signing in is the user's: ask them to sign in in the browser, then carry on."

    enum Outcome {
        case done(BrowserResult)
        case denied(String)
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        // The engine leaves {{vault:NAME}} as written for the browser tools.
        if !VaultPlaceholders.names(in: args.raw).isEmpty { return ToolResult(output: Self.vaultRefusal) }
        guard let raw = Self.object(args.raw) else {
            return ToolResult(output: "Error: \(name): the arguments are not a JSON object.")
        }
        if name == BrowserCatalog.batch { return await batch(raw, context: context) }
        switch await runOne(name, raw, context: context) {
        case .done(let result): return Self.toolResult(result)
        case .denied(let message): return ToolResult(output: message)
        }
    }

    /// The arguments as an object ({} for nothing); nil when they are something else.
    static func object(_ text: String) -> [String: JSONValue]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let parsed = JSONValue(parsing: trimmed), case .object(let fields) = parsed else { return nil }
        return fields
    }

    /// One call: its result, or (when the user said no) the denial to return instead.
    func runOne(_ tool: String, _ raw: [String: JSONValue], context: ToolContext) async -> Outcome {
        let args: BrowserArgs
        do {
            args = try BrowserCatalog.coerce(tool, raw)
        } catch let error as BrowserArgError {
            return .done(.fail("\(tool): \(error.message)"))
        } catch {
            return .done(.fail("\(tool): \(error.localizedDescription)"))
        }
        do {
            if let denied = try await gate(tool, args, context: context) { return .denied(denied) }
        } catch let failure as BrowserFailure {
            return .done(.fail(failure.message))
        } catch {
            return .done(.fail(error.localizedDescription))
        }
        var result = await backend.call(BrowserCall(tool: tool, args: args, chat: chat))
        if tool == BrowserCatalog.screenshot, !result.isError, result.content.contains(where: \.isImage) {
            // A click or a redirect may have led away from the page the agent opened.
            let page = try? await backend.pageURL(chat: chat, tab: args.int("tab"))
            for index in result.content.indices where result.content[index].isImage { result.content[index].page = page }
        }
        return .done(result)
    }

    /// Nil when the call may go ahead; otherwise the denial to return.
    func gate(_ tool: String, _ args: BrowserArgs, context: ToolContext) async throws -> String? {
        let access = BrowserAccess.of(tool)
        guard access == .act else { return nil }
        let preset = context.policy.preset
        // Full access: no need to look at the page first.
        if case .proceed = BrowserAccess.decision(access, url: nil, preset: preset) { return nil }
        let url = try await backend.pageURL(chat: chat, tab: args.int("tab"))
        if case .proceed = BrowserAccess.decision(access, url: url, preset: preset) { return nil }
        let site = BrowserURLs.site(url)
        let remember = preset != .plan && !site.isEmpty
        if remember && chat.grants.has(site) { return nil }
        let approved = await context.requestPermission("browser-\(UUID().uuidString)", tool,
                                                       BrowserAccess.question(tool: tool, site: site, preset: preset))
        guard approved, !Task.isCancelled else {
            return "Permission denied: the user did not let you \(BrowserAccess.verb(tool)) on \(site.isEmpty ? "this page" : site). "
                + "Do not retry the same action; tell the user what you wanted to do and why, and stop."
        }
        if remember { chat.grants.grant(site) }
        return nil
    }

    func batch(_ raw: [String: JSONValue], context: ToolContext) async -> ToolResult {
        let args: BrowserArgs
        do {
            args = try BrowserCatalog.coerce(BrowserCatalog.batch, raw)
        } catch let error as BrowserArgError {
            return ToolResult(output: "Error: \(BrowserCatalog.batch): \(error.message)")
        } catch {
            return ToolResult(output: "Error: \(BrowserCatalog.batch): \(error.localizedDescription)")
        }
        let steps = (args["actions"]?.array ?? []).compactMap(\.object)
        let keepGoing = args.flag("continue_on_error")
        let offered = backend.tools
        var output: [BrowserPart] = []
        var failed = false
        for (index, step) in steps.enumerated() {
            let number = index + 1
            let rest = steps.count - number
            if Task.isCancelled {
                output.append(BrowserPart("[\(number)] cancelled"))
                failed = true
                break
            }
            let asked = step["tool"]?.string ?? ""
            guard let tool = BrowserCatalog.canonical(asked), tool != BrowserCatalog.batch, offered.contains(tool) else {
                output.append(BrowserPart("[\(number)] \(asked): not a tool that can run in a batch."))
                failed = true
                if !keepGoing { break }
                continue
            }
            var stepArgs: [String: JSONValue] = [:]
            switch step["args"] {
            case .object(let fields)?: stepArgs = fields
            case .string(let text)?: stepArgs = Self.object(text) ?? [:]
            default: break
            }
            switch await runOne(tool, stepArgs, context: context) {
            case .denied(let message):
                // The user said no: nothing after it runs either.
                output.append(BrowserPart("[\(number)] \(tool) — ERROR\n\(message)"))
                if rest > 0 { output.append(BrowserPart("Stopped: \(rest) later step(s) not run.")) }
                return Self.toolResult(BrowserResult(content: output, isError: true))
            case .done(let result):
                for part in result.content {
                    output.append(part.isImage ? part : BrowserPart("[\(number)] \(tool)\(result.isError ? " — ERROR" : "")\n\(part.text)"))
                }
                if result.isError {
                    failed = true
                    if !keepGoing {
                        if rest > 0 { output.append(BrowserPart("Stopped: \(rest) later step(s) not run.")) }
                        return Self.toolResult(BrowserResult(content: output, isError: true))
                    }
                }
            }
        }
        return Self.toolResult(BrowserResult(content: output, isError: failed))
    }

    /// A browser result as the engine takes it: the text (failures start with "Error") and the images.
    public static func toolResult(_ result: BrowserResult) -> ToolResult {
        let text = result.text
        var images: [MessageAttachment] = []
        for part in result.content {
            guard let data = part.image else { continue }
            let suffix = part.mimeType == "image/jpeg" ? ".jpg" : ".png"
            var picture = MessageAttachment(kind: .image, name: "browser-\(images.count + 1)\(suffix)", data: data)
            picture.page = part.page
            images.append(picture)
        }
        let output: String
        if result.isError {
            output = text.hasPrefix("Error") ? text : "Error: " + text
        } else {
            output = text.isEmpty ? "Done." : text
        }
        return ToolResult(output: output, images: images)
    }
}

extension ToolRegistry {
    /// The browser_* tools for one chat, sent to `backend`.
    public static func browserTools(backend: any BrowserBackend, chat: BrowserChat) -> [any ToolExecutor] {
        BrowserTool.all(backend: backend, chat: chat)
    }
}
