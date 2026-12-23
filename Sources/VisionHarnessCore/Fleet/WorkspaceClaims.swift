import Foundation

// MARK: - Who is changing which file
//
// Several agents can work in one folder at the same time: a fan-out of subagents, a background agent next to the
// chat's own, two chats on one project. Telling them to keep out of each other's files isn't enough, so the harness
// sees to it: a file a subagent begins to change is its own until it ends, and anyone else who tries to write it is
// told who has it and what to do instead. A task may also reserve what it is going to change before it starts. The
// same object knows who is at work in which folder, for the git commands that would change the folder under them.
//
// Reading is always allowed. The chat's own agent holds nothing: it only has to ask. A claim belongs to the task, not
// to one attempt at it, and goes when the task ends, however it ends (see `AgentTool.runCore`).

/// Who is asking for a file, or has it.
public struct Claimant: Hashable, Sendable {
    /// One task's identity: the same through all its attempts, never used again.
    public let id: String
    /// What to call it in messages ("API layer").
    public let name: String
    /// The chat it works for (`ToolContext.processOwner`).
    public let chat: String?
    /// False for a chat's own agent, which claims nothing.
    public let isSubagent: Bool

    public init(id: String, name: String, chat: String? = nil, isSubagent: Bool = true) {
        self.id = id
        self.name = name
        self.chat = chat
        self.isSubagent = isSubagent
    }
}

/// A file a tool did not change because another agent had it.
public struct RefusedFile: Hashable, Sendable {
    /// As messages name it: relative to the project when it is inside it.
    public let path: String
    /// Who had it.
    public let holder: String
    /// Tells the same file apart from others whatever it is called.
    let key: String

    init(path: String, holder: String, key: String) {
        self.path = path
        self.holder = holder
        self.key = key
    }
}

// MARK: - What is claimed

/// A file, a folder with what is in it, or a glob, in a form two of which can be compared: absolute, with links
/// resolved, and in lower case (Mac volumes ignore case).
public struct ClaimPath: Hashable, Sendable {
    enum Part: Hashable, Sendable {
        case name(String)
        /// A name with `*` or `?` in it.
        case wild(String)
        /// `**`: any number of folders.
        case anyDepth
    }

    /// As messages name it: relative to the project when it is inside it, a glob as it was given.
    public let shown: String
    let key: String
    let parts: [Part]
    let isLiteral: Bool
    /// It stands for what is inside it as well: a folder, or a glob that ends in `*`.
    let coversContents: Bool

    /// One file or folder a tool is about to change.
    init(_ url: URL, workspace: URL) {
        self.init(literal: url.path, workspace: workspace, isFolder: nil)
    }

    private init(literal path: String, workspace: URL, isFolder: Bool?) {
        let key = Self.key(path)
        let isWorkspace = key == Self.key(workspace.path)
        self.init(shown: isWorkspace ? workspace.lastPathComponent + "/" : Self.shown(path, workspace: workspace),
                  key: key, parts: Self.names(key).map { Part.name($0) }, isLiteral: true,
                  coversContents: isFolder ?? isDirectory(path))
    }

    private init(shown: String, key: String, parts: [Part], isLiteral: Bool, coversContents: Bool) {
        self.shown = shown
        self.key = key
        self.parts = parts
        self.isLiteral = isLiteral
        self.coversContents = coversContents
    }

    /// What a task says it will change: a path, a folder, or a glob. Something that contains the whole project
    /// ("/", "..") is taken to mean the project. Nil when it says nothing.
    static func reserving(_ raw: String, policy: PermissionPolicy) -> ClaimPath? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let workspace = policy.workspaceRoot
        guard text.contains(where: { isWildcard($0) }) else {
            let path = ClaimPath(literal: policy.expand(text), workspace: workspace,
                                 isFolder: text.hasSuffix("/") ? true : nil)
            return path.contains(folder: workspace.path)
                ? ClaimPath(literal: workspace.path, workspace: workspace, isFolder: true) : path
        }
        // "*.css", with no folder in it, means files of that name anywhere, as it does for the glob tool.
        let full = policy.expand(text.contains("/") ? text : "**/" + text)
        let pieces = names(full).filter { $0 != "." }
        let first = pieces.firstIndex(where: { piece in piece.contains(where: { isWildcard($0) }) }) ?? pieces.count
        let base = "/" + pieces[..<first].joined(separator: "/")
        var parts = names(Self.key(base)).map { Part.name($0) }
        for piece in pieces[first...] {
            let name = folded(piece)
            if !name.contains(where: { isWildcard($0) }) {
                parts.append(.name(name))
            } else if name.hasPrefix("**") {
                parts.append(.anyDepth)
                // `**.ts` crosses folders and then matches a name.
                let rest = String(name.drop { $0 == "*" })
                if !rest.isEmpty { parts.append(.wild("*" + rest)) }
            } else {
                parts.append(.wild(name))
            }
        }
        let spelled = parts.map { part -> String in
            switch part {
            case .name(let name), .wild(let name): return name
            case .anyDepth: return "**"
            }
        }
        let last = pieces.last ?? ""
        return ClaimPath(shown: text, key: "/" + spelled.joined(separator: "/"), parts: parts, isLiteral: false,
                         coversContents: last.allSatisfy { $0 == "*" })
    }

    private static func isWildcard(_ character: Character) -> Bool { character == "*" || character == "?" }

    /// The files a model named, in whatever shape it sent them: a list, one string, a list inside a string, names
    /// separated by commas or lines, `{a,b}` choices.
    static func names(from value: Any?) -> [String] {
        let list: [String]
        switch value {
        case let items as [Any]:
            list = items.flatMap { item -> [String] in
                if let text = item as? String { return separated(text) }
                guard let entry = item as? [String: Any],
                      let path = entry["path"] ?? entry["file_path"] ?? entry["file"] else { return [] }
                return (path as? String).map { [$0] } ?? []
            }
        case let text as String:
            if let data = text.data(using: .utf8), let items = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
                return names(from: items)
            }
            list = separated(text)
        default:
            list = []
        }
        return list.flatMap { expandingBraces($0) }
            .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`"))) }
            .filter { !$0.isEmpty }
    }

    /// `text` cut at line breaks and at commas that aren't inside braces.
    private static func separated(_ text: String) -> [String] {
        var out: [String] = [], current = "", depth = 0
        for character in text {
            if character.isNewline || (character == "," && depth == 0) {
                out.append(current)
                current = ""
                continue
            }
            if character == "{" { depth += 1 }
            if character == "}" { depth = max(0, depth - 1) }
            current.append(character)
        }
        out.append(current)
        return out
    }

    /// `src/{a,b}.ts` as the two names it stands for.
    private static func expandingBraces(_ text: String, depth: Int = 0) -> [String] {
        guard depth < 3, let open = text.firstIndex(of: "{"), let close = text[open...].firstIndex(of: "}"),
              text[open..<close].contains(",") else { return [text] }
        let head = String(text[..<open]), tail = String(text[text.index(after: close)...])
        let choices = text[text.index(after: open)..<close].split(separator: ",").prefix(16)
        return choices.flatMap { expandingBraces(head + String($0) + tail, depth: depth + 1) }
    }

    // MARK: Comparing

    /// Whether the two can name one file.
    func overlaps(_ other: ClaimPath) -> Bool {
        if isLiteral, other.isLiteral {
            return key == other.key || Self.isInside(other.key, key) || Self.isInside(key, other.key)
        }
        return Self.meet(coversContents ? parts + [.anyDepth] : parts,
                         other.coversContents ? other.parts + [.anyDepth] : other.parts)
    }

    /// Whether `folder` is this folder or somewhere inside it.
    func contains(folder: String) -> Bool {
        let folder = Self.key(folder)
        return isLiteral && (key == folder || Self.isInside(folder, key))
    }

    /// Whether it stands for everything in `folder`: the folder itself, one around it, or a glob that any name fits.
    func coversAll(of folder: URL) -> Bool {
        if isLiteral { return contains(folder: folder.path) }
        // A file right in the folder whose name nobody had in mind.
        let unlikely = Self.names(Self.key(folder.path)).map { Part.name($0) } + [Part.name("\u{1}.\u{1}")]
        return Self.meet(coversContents ? parts + [.anyDepth] : parts, unlikely)
    }

    /// Whether anything it stands for can be inside `folder` (a key).
    func isWithin(_ folder: String) -> Bool {
        if isLiteral { return key == folder || Self.isInside(key, folder) }
        return Self.meet(parts, Self.names(folder).map { Part.name($0) } + [.anyDepth])
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        path != folder && path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    /// Whether some path fits both. Worked out from the ends, so a glob with several `**` costs no more than others.
    private static func meet(_ a: [Part], _ b: [Part]) -> Bool {
        var can = [[Bool]](repeating: [Bool](repeating: false, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count, through: 0, by: -1) {
            for j in stride(from: b.count, through: 0, by: -1) {
                if i == a.count, j == b.count {
                    can[i][j] = true
                } else if i < a.count, a[i] == .anyDepth {
                    can[i][j] = can[i + 1][j] || (j < b.count && can[i][j + 1])
                } else if j < b.count, b[j] == .anyDepth {
                    can[i][j] = can[i][j + 1] || (i < a.count && can[i + 1][j])
                } else if i < a.count, j < b.count {
                    can[i][j] = can[i + 1][j + 1] && sameName(a[i], b[j])
                }
            }
        }
        return can[0][0]
    }

    private static func sameName(_ a: Part, _ b: Part) -> Bool {
        switch (a, b) {
        case (.name(let x), .name(let y)): return x == y
        case (.wild(let x), .name(let y)): return fits(Array(x), true, Array(y), false)
        case (.name(let x), .wild(let y)): return fits(Array(x), false, Array(y), true)
        case (.wild(let x), .wild(let y)): return fits(Array(x), true, Array(y), true)
        case (.anyDepth, _), (_, .anyDepth): return true
        }
    }

    /// Whether some name fits both; `*` and `?` are wildcards only where the flag says so.
    private static func fits(_ a: [Character], _ wildA: Bool, _ b: [Character], _ wildB: Bool) -> Bool {
        var can = [[Bool]](repeating: [Bool](repeating: false, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count, through: 0, by: -1) {
            for j in stride(from: b.count, through: 0, by: -1) {
                if i == a.count, j == b.count {
                    can[i][j] = true
                } else if i < a.count, wildA, a[i] == "*" {
                    can[i][j] = can[i + 1][j] || (j < b.count && can[i][j + 1])
                } else if j < b.count, wildB, b[j] == "*" {
                    can[i][j] = can[i][j + 1] || (i < a.count && can[i + 1][j])
                } else if i < a.count, j < b.count {
                    let same = a[i] == b[j] || (wildA && a[i] == "?") || (wildB && b[j] == "?")
                    can[i][j] = same && can[i + 1][j + 1]
                }
            }
        }
        return can[0][0]
    }

    // MARK: Paths

    /// An absolute path in the form claims are compared in.
    static func key(_ path: String) -> String { folded(resolved(path)) }

    private static func folded(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased() }

    private static func names(_ path: String) -> [String] { path.split(separator: "/").map(String.init) }

    /// `path` with links resolved, also when the file (or the folder it is to go into) isn't there yet.
    static func resolved(_ path: String) -> String {
        var existing = URL(fileURLWithPath: path).standardizedFileURL.path
        var missing: [String] = []
        while existing != "/", !existing.isEmpty, !FileManager.default.fileExists(atPath: existing) {
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        var real = URL(fileURLWithPath: existing).resolvingSymlinksInPath().path
        for name in missing { real = (real as NSString).appendingPathComponent(name) }
        return PermissionPolicy.withoutPrivate(real)
    }

    /// `path` as messages name it.
    static func shown(_ path: String, workspace: URL?) -> String {
        FileEdits.displayPath(PermissionPolicy.withoutPrivate(URL(fileURLWithPath: path).standardizedFileURL.path),
                              root: workspace.map { PermissionPolicy.withoutPrivate($0.standardizedFileURL.path) })
    }

    /// The working tree a folder belongs to: the nearest folder upwards with a `.git`, else the folder itself.
    static func treeKey(of folder: String) -> String {
        let start = resolved(folder)
        var current = start
        while true {
            if FileManager.default.fileExists(atPath: (current as NSString).appendingPathComponent(".git")) { return folded(current) }
            if current == "/" || current.isEmpty { return folded(start) }
            current = (current as NSString).deletingLastPathComponent
        }
    }
}

/// Something asked for that another agent has.
struct ClaimConflict: Hashable, Sendable {
    let asked: ClaimPath
    let held: ClaimPath
    let holder: Claimant
    /// The holder isn't at work: it waits for a model server.
    var holderWaits = false

    /// The more exact of the two, for messages: the file, when the other one is a glob or a folder.
    var file: ClaimPath {
        guard asked.isLiteral else { return held.isLiteral ? held : asked }
        return held.isLiteral && ClaimPath.isInside(held.key, asked.key) ? held : asked
    }

    var refused: RefusedFile { RefusedFile(path: file.shown, holder: holder.name, key: file.key) }
}

// MARK: - The claims

/// Which agents are at work, where, and what each may change alone. Thread-safe; one per app, shared by every chat.
public final class WorkspaceClaims: @unchecked Sendable {
    /// An agent at work, as other agents are told about it.
    public struct AtWork: Hashable, Sendable {
        public let claimant: Claimant
        /// What it is doing, in a few words.
        public let task: String
        public let isBackground: Bool
        /// What it has begun to change, or reserved.
        public let files: [String]
    }

    /// Whether to wait for something another agent has.
    enum Waiting {
        case never
        /// Only when this claimant was refused it before, by the same holder: the first answer says no at once, so
        /// the agent can do something else meanwhile.
        case whenAskedAgain
        /// For a task that hasn't begun: it has no slot on a server that anybody could be waiting for.
        case always
    }

    private struct Entry {
        let claimant: Claimant
        let tree: String
        let isBackground: Bool
        let task: String
        var held: [ClaimPath] = []
        /// It waits for a model server (`waitsForServer`).
        var waits = false
    }

    private struct Refusal: Hashable {
        let asker: String
        let holder: String
        let key: String
    }

    /// One claimant parked in `take`, woken by a release, its deadline, or its own cancellation. `wake()` may come
    /// before `wait()` (it is remembered) and may come twice (the second does nothing).
    private final class Waiter: @unchecked Sendable {
        let asker: String
        let holders: Set<String>
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var woken = false

        init(asker: String, holders: Set<String>) {
            self.asker = asker
            self.holders = holders
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyWoken: Bool = lock.withLock {
                    if woken { return true }
                    self.continuation = continuation
                    return false
                }
                if alreadyWoken { continuation.resume() }
            }
        }

        func wake() {
            let parked: CheckedContinuation<Void, Never>? = lock.withLock {
                woken = true
                defer { continuation = nil }
                return continuation
            }
            parked?.resume()
        }
    }

    private enum Step {
        case granted
        case refused([ClaimConflict])
        case wait(Waiter, seconds: TimeInterval)
    }

    private let lock = NSLock()
    /// In the order they started.
    private var entries: [Entry] = []
    private var refusals: Set<Refusal> = []
    private var waiters: [Waiter] = []
    /// The files agents had when they ended, and the last one that had each, by the file's key (see `lastHolder`).
    private var past: [String: Claimant] = [:]
    /// How many of those are remembered; past this it starts again.
    private static let pastLimit = 5_000
    /// The longest one call waits for a file.
    static let longestWait: TimeInterval = 45
    private let patience: TimeInterval

    public init() {
        patience = Self.longestWait
    }

    /// (A test waits less.)
    init(patience: TimeInterval) {
        self.patience = patience
    }

    // MARK: Agents

    /// `claimant` starts to work in `workspace`. Whoever calls this calls `end` when it is over, however it ends.
    public func begin(_ claimant: Claimant, in workspace: URL, background: Bool = false, task: String = "") {
        let tree = ClaimPath.treeKey(of: workspace.path)
        lock.withLock {
            guard !entries.contains(where: { $0.claimant.id == claimant.id }) else { return }
            entries.append(Entry(claimant: claimant, tree: tree, isBackground: background, task: task))
        }
    }

    /// `claimant` is done: everything it had is free again. Doing it twice is harmless.
    public func end(_ claimant: Claimant) {
        let wake: [Waiter] = lock.withLock {
            guard let index = entries.firstIndex(where: { $0.claimant.id == claimant.id }) else { return [] }
            let entry = entries.remove(at: index)
            refusals = refusals.filter { $0.asker != claimant.id && $0.holder != claimant.id }
            if past.count > Self.pastLimit { past.removeAll() }
            for path in entry.held where path.isLiteral && !path.coversContents { past[path.key] = entry.claimant }
            return waiters
        }
        wake.forEach { $0.wake() }
    }

    /// Say that `claimant` waits for a model server, or that it has one now. While it waits, no agent at work waits for
    /// a file it has: that can take an hour, and the one that asks may sit on the very slot it is waiting for.
    func waitsForServer(_ claimant: Claimant, _ waits: Bool) {
        let wake: [Waiter] = lock.withLock {
            guard let index = entries.firstIndex(where: { $0.claimant.id == claimant.id }) else { return [] }
            entries[index].waits = waits
            // Those who were waiting already look again.
            return waits ? waiters.filter { $0.holders.contains(claimant.id) } : []
        }
        wake.forEach { $0.wake() }
    }

    /// The last subagent that had this file and is done since; nil when none had it.
    func lastHolder(of url: URL) -> Claimant? {
        let key = ClaimPath.key(url.path)
        return lock.withLock { past[key] }
    }

    /// Every agent at work, in the order they started.
    public var atWork: [AtWork] { lock.withLock { entries.map(Self.described) } }

    /// The other subagents of the same chat.
    public func others(besides claimant: Claimant) -> [AtWork] {
        lock.withLock {
            entries.filter { $0.claimant.id != claimant.id && $0.claimant.isSubagent && $0.claimant.chat == claimant.chat }
                .map(Self.described)
        }
    }

    private static func described(_ entry: Entry) -> AtWork {
        AtWork(claimant: entry.claimant, task: entry.task, isBackground: entry.isBackground, files: entry.held.map(\.shown))
    }

    /// Who else is at work in the working tree that `folder` belongs to: subagents, and for a subagent also the chats'
    /// own agents — except the one that is waiting for it. Nobody when there is no such folder (yet).
    func others(besides claimant: Claimant, workingIn folder: String) -> [Claimant] {
        guard isDirectory(folder) else { return [] }
        let tree = ClaimPath.treeKey(of: folder)
        return lock.withLock {
            let runsBeside = entries.first { $0.claimant.id == claimant.id }?.isBackground ?? false
            return entries.filter { entry in
                guard entry.claimant.id != claimant.id else { return false }
                if !entry.claimant.isSubagent {
                    guard claimant.isSubagent, entry.claimant.chat != claimant.chat || runsBeside else { return false }
                }
                return entry.tree == tree || entry.held.contains { $0.isWithin(tree) }
            }.map(\.claimant)
        }
    }

    // MARK: Files

    /// What of `paths` others have now.
    func conflicts(_ paths: [ClaimPath], for claimant: Claimant) -> [ClaimConflict] {
        guard !paths.isEmpty else { return [] }
        return lock.withLock { conflictsLocked(paths, claimant) }
    }

    /// Take `paths`, all or none; what stands in the way (nothing = they are its own now). A chat's own agent, and a
    /// subagent that has ended, only find out whether they are free.
    @discardableResult
    func takeNow(_ paths: [ClaimPath], for claimant: Claimant) -> [ClaimConflict] {
        guard !paths.isEmpty else { return [] }
        return lock.withLock {
            let conflicts = conflictsLocked(paths, claimant)
            if conflicts.isEmpty { holdLocked(paths, claimant) }
            return conflicts
        }
    }

    /// Like `takeNow`, waiting a bounded while for what another agent has: until it is free, the time is up, or the
    /// caller's task is cancelled. Two agents that would wait for each other don't.
    func take(_ paths: [ClaimPath], for claimant: Claimant, waiting: Waiting = .whenAskedAgain) async -> [ClaimConflict] {
        guard !paths.isEmpty else { return [] }
        let deadline = Date().addingTimeInterval(patience)
        while true {
            let step: Step = lock.withLock {
                let conflicts = conflictsLocked(paths, claimant)
                if conflicts.isEmpty {
                    holdLocked(paths, claimant)
                    return .granted
                }
                let asked = conflicts.map { Refusal(asker: claimant.id, holder: $0.holder.id, key: $0.asked.key) }
                let mayWait: Bool
                switch waiting {
                case .never: mayWait = false
                case .whenAskedAgain:
                    mayWait = asked.contains { refusals.contains($0) } && !conflicts.contains(where: \.holderWaits)
                case .always: mayWait = true
                }
                let holders = Set(conflicts.map(\.holder.id))
                let left = deadline.timeIntervalSinceNow
                guard mayWait, left > 0, !Task.isCancelled, !isWaitedForLocked(claimant.id, by: holders) else {
                    refusals.formUnion(asked)
                    return .refused(conflicts)
                }
                let waiter = Waiter(asker: claimant.id, holders: holders)
                waiters.append(waiter)
                return .wait(waiter, seconds: left)
            }
            switch step {
            case .granted: return []
            case .refused(let conflicts): return conflicts
            case .wait(let waiter, seconds: let seconds):
                let timer = Task {
                    if (try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))) != nil { waiter.wake() }
                }
                await withTaskCancellationHandler {
                    await waiter.wait()
                } onCancel: {
                    waiter.wake()
                }
                timer.cancel()
                lock.withLock { waiters.removeAll { $0 === waiter } }
            }
        }
    }

    /// How many calls are waiting for a file (for tests).
    var waitingCount: Int { lock.withLock { waiters.count } }

    private func conflictsLocked(_ paths: [ClaimPath], _ claimant: Claimant) -> [ClaimConflict] {
        var found: [ClaimConflict] = []
        for path in paths {
            for entry in entries where entry.claimant.id != claimant.id {
                if let held = entry.held.first(where: { $0.overlaps(path) }) {
                    found.append(ClaimConflict(asked: path, held: held, holder: entry.claimant, holderWaits: entry.waits))
                    break
                }
            }
        }
        return found
    }

    private func holdLocked(_ paths: [ClaimPath], _ claimant: Claimant) {
        guard claimant.isSubagent, let index = entries.firstIndex(where: { $0.claimant.id == claimant.id }) else { return }
        for path in paths where !entries[index].held.contains(where: { $0.key == path.key && $0.coversContents == path.coversContents }) {
            entries[index].held.append(path)
        }
    }

    /// Whether one of `holders` is itself waiting for `asker`, directly or through others.
    private func isWaitedForLocked(_ asker: String, by holders: Set<String>) -> Bool {
        var seen = holders
        var queue = Array(holders)
        while let next = queue.popLast() {
            for waiter in waiters where waiter.asker == next {
                if waiter.holders.contains(asker) { return true }
                for holder in waiter.holders where seen.insert(holder).inserted { queue.append(holder) }
            }
        }
        return false
    }
}

// MARK: - What the tools ask

extension ToolContext {
    /// Before a tool changes `urls`: nil when it may, else what to answer instead. A subagent has them for itself from
    /// then on.
    func refusal(changing urls: [URL], undone: String = "Nothing was written.") async -> ToolResult? {
        guard claims != nil else { return nil }
        // A file's name can hold a credential's value (the call named it), which other agents must not be told.
        let secrets = vault?.valuesForRedaction() ?? []
        // (A folder isn't written: the tool says so itself, and nobody is to be locked out of what is in it.)
        let files = urls.filter { url in
            !isDirectory(url.path) && !secrets.contains(where: { url.path.contains($0.value) })
        }
        return await refusal(taking: files.map { ClaimPath($0, workspace: workspace) }, undone: undone)
    }

    /// The same for files, folders and globs already in the form claims have.
    func refusal(taking paths: [ClaimPath], undone: String) async -> ToolResult? {
        guard let claims, let claimant, !paths.isEmpty else { return nil }
        // (A command that removes the project's own folder, or one around it, must not lock everyone out of it.)
        let around = paths.filter { $0.contains(folder: workspace.path) }
        var conflicts = claims.conflicts(around, for: claimant)
        if conflicts.isEmpty {
            conflicts = await claims.take(paths.filter { !around.contains($0) }, for: claimant)
        }
        // Stopped while it waited: the agent may be gone already, so nothing more is changed in its name.
        if Task.isCancelled { return ToolResult(output: ToolWatchdog.cancelledMessage) }
        guard !conflicts.isEmpty else { return nil }
        return ToolResult(output: Self.refusalText(conflicts, asker: claimant, undone: undone),
                          refused: conflicts.map(\.refused))
    }

    /// Before a whole file is written over: what to answer instead when a subagent that is done had it and this agent
    /// never looked at it, which would throw that work away without anybody noticing. (A file it has read and that
    /// changed since is the ledger's business; one that isn't text can't be read, so that isn't asked for.)
    func unseenWork(in url: URL) -> ToolResult? {
        guard let claims, let claimant, let fileLedger, !fileLedger.hasSeen(url),
              let other = claims.lastHolder(of: url), other.id != claimant.id, FileText.read(url) != nil else { return nil }
        return ToolResult(output: "Error: another agent, “\(other.name)”, worked on \(url.lastPathComponent), and you haven't opened it with read_file. Nothing was written. Read it first, then make your change to what is there now.")
    }

    /// Before a shell command runs in `folder`: what to answer instead when it would change a file another agent has,
    /// or the whole folder under agents at work in it. Otherwise nil, perhaps with a note to add to its result.
    func refusal(running command: String, in folder: URL) async -> (refusal: ToolResult?, note: String?) {
        guard let claims, let claimant else { return (nil, nil) }
        let secrets = vault?.valuesForRedaction() ?? []
        var note: String?
        var paths: [ClaimPath] = []
        func add(_ path: String) {
            guard !secrets.contains(where: { path.contains($0.value) }) else { return }
            paths.append(ClaimPath(URL(fileURLWithPath: path), workspace: workspace))
        }
        for tree in TreeCommand.read(command, in: folder.path) {
            guard tree.paths.isEmpty else {
                tree.paths.forEach(add)
                continue
            }
            let others = claims.others(besides: claimant, workingIn: tree.folder)
            guard !others.isEmpty else { continue }
            if claimant.isSubagent || tree.isDestructive {
                return (ToolResult(output: Self.treeRefusalText(tree, others: others, asker: claimant)), nil)
            }
            note = "[Agents were at work in this folder when `\(tree.name)` ran: \(Self.listed(others, asker: claimant)). It may have taken in, or changed, files they aren't done with.]"
        }
        for edit in FileEdits.shellEdits(command, base: folder.path) where edit.path.hasPrefix("/") {
            // (`cp x folder` changes a file in the folder, which one isn't said: that is let through.)
            if edit.operation != .deleted, isDirectory(edit.path) { continue }
            add(edit.path)
        }
        return (await refusal(taking: paths, undone: "The command was not run."), note)
    }

    /// "“UI”, “API layer” (in another chat)"
    private static func listed(_ others: [Claimant], asker: Claimant) -> String {
        let names = others.map { other -> String in
            let elsewhere = other.chat != asker.chat
            if !other.isSubagent { return elsewhere ? "the agent of another chat" : "the main agent" }
            return "“\(other.name)”" + (elsewhere ? " (in another chat)" : "")
        }
        return names.prefix(6).joined(separator: ", ") + (names.count > 6 ? " and \(names.count - 6) more" : "")
    }

    private static func refusalText(_ conflicts: [ClaimConflict], asker: Claimant, undone: String) -> String {
        // One sentence for each agent that has something.
        var holders: [Claimant] = []
        var files: [String: [String]] = [:]
        for conflict in conflicts {
            if files[conflict.holder.id] == nil { holders.append(conflict.holder) }
            files[conflict.holder.id, default: []].append(conflict.file.shown)
        }
        let waiting = Set(conflicts.filter(\.holderWaits).map(\.holder.id))
        let who = holders.map { holder -> String in
            let names = files[holder.id] ?? []
            let shown = names.prefix(6).joined(separator: ", ") + (names.count > 6 ? " and \(names.count - 6) more" : "")
            let whose = holder.chat != asker.chat ? "an agent in another chat" : asker.isSubagent ? "another agent" : "your agent"
            return "\(shown) \(names.count == 1 ? "is" : "are") being changed by \(whose), “\(holder.name)”"
                + (waiting.contains(holder.id) ? " (it is waiting for a model server)" : "")
        }.joined(separator: "; ")
        let advice: String
        if asker.isSubagent {
            advice = "Leave it for now and do the rest of your task, then try again. If it is still taken, don't work around it: say in your report what should change there."
        } else if holders.contains(where: { $0.chat == asker.chat }) {
            advice = "Wait for that agent (agent_status with wait_seconds) or stop it (agent_stop), or do something else first."
        } else {
            advice = "Do something else first and try again, or tell the user."
        }
        return "Error: \(who). \(undone) \(advice)"
    }

    private static func treeRefusalText(_ tree: TreeCommand, others: [Claimant], asker: Claimant) -> String {
        let who = listed(others, asker: asker)
        if asker.isSubagent {
            return "Error: `\(tree.name)` changes the whole folder, and others are at work in it: \(who). The command was not run. Leave it to the main agent and say in your report that it is needed. For your own files name them, as in `git add <file>` and `git commit -m … -- <file>`."
        }
        // (It can only wait for, or stop, agents of its own chat.)
        let isOwn = others.contains { $0.chat == asker.chat }
        let advice = isOwn ? "Wait for them (agent_status with wait_seconds) or stop them (agent_stop) first."
            : "Do something else first and try again, or tell the user."
        return "Error: `\(tree.name)` can throw away the work of agents still busy in this folder: \(who). The command was not run. \(advice)"
    }
}
