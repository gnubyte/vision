import Foundation

// MARK: - Harness memory (lives with the app, never in the code being edited)
//
// The harness remembers things across chats and projects: facts about the
// user, the people they work with, how they like things done, and the key
// details a long conversation produced. This memory belongs to the *installed
// harness* — `~/Library/Application Support/Vision/memory/` — deliberately NOT
// inside any project folder, so nothing about the user leaks into a repo and
// so it follows the app across every project it opens.
//
// Two layers:
//   MEMORY.md        durable facts, edited rarely, injected into every turn
//   memory/YYYY-MM-DD.md   a daily log the harness writes as it works
//
// The model contributes with the `save_memory` tool; compaction contributes
// by folding each summary's "Key facts" section in (see `Compaction`).

public struct HarnessMemory: Sendable {
    /// The app-support directory memory lives under (`…/Vision`).
    public let appSupport: URL

    public init(appSupport: URL) {
        self.appSupport = appSupport
    }

    public static var standard: HarnessMemory {
        HarnessMemory(appSupport: AppPaths.support)
    }

    public var memoryFile: URL { appSupport.appendingPathComponent("MEMORY.md") }
    public var memoryDirectory: URL { appSupport.appendingPathComponent("memory", isDirectory: true) }

    public static func dayStamp(_ date: Date = .now) -> String {
        dayFormatter.string(from: date)
    }

    /// One formatter for every stamp (making one per call showed in the memory timeline, which stamps every
    /// entry). Formatting with a configured DateFormatter is thread-safe.
    nonisolated(unsafe) private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Today's daily log, created if missing.
    public func dailyFile(_ date: Date = .now) -> URL {
        let dir = memoryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(Self.dayStamp(date)).md")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "# \(Self.dayStamp(date))\n\n- \n".write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    /// Where today's log would live — reading this does not create it.
    public func dailyPath(_ date: Date = .now) -> URL {
        memoryDirectory.appendingPathComponent("\(Self.dayStamp(date)).md")
    }

    /// Ensure both files exist (scaffolded like a project's `Set Up Memory`).
    @discardableResult
    public func setUp() throws -> [URL] {
        try FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: true)
        var created: [URL] = []
        if !FileManager.default.fileExists(atPath: memoryFile.path) {
            try """
            # Harness memory

            What the harness knows that outlives any one chat: the user, their projects and
            people, how they like things done. Injected into every session, so keep it short —
            one line per fact, newest insight at the bottom.

            -
            """.write(to: memoryFile, atomically: true, encoding: .utf8)
            created.append(memoryFile)
        }
        created.append(dailyFile())
        return created
    }

    // MARK: Reading

    /// The durable memory file's text (empty when it doesn't exist yet).
    public func durable() -> String {
        (try? String(contentsOf: memoryFile, encoding: .utf8)) ?? ""
    }

    /// Today's log (empty when missing — reading never creates the file).
    public func daily(_ date: Date = .now) -> String {
        (try? String(contentsOf: dailyPath(date), encoding: .utf8)) ?? ""
    }

    /// The prompt block: durable memory + today's log. Kept short — this rides
    /// on every request, so it is clipped well before it could crowd a window.
    public func promptBlock(date: Date = .now, cap: Int = 6_000) -> String {
        var parts: [String] = []
        let durable = self.durable().trimmingCharacters(in: .whitespacesAndNewlines)
        if !durable.isEmpty {
            parts.append("--- Harness memory (yours — persistent across chats and projects) ---\n\(durable)")
        }
        let daily = self.daily(date).trimmingCharacters(in: .whitespacesAndNewlines)
        if !daily.isEmpty {
            parts.append("--- Today's harness memory log ---\n\(daily)")
        }
        guard !parts.isEmpty else { return "" }
        var text = parts.joined(separator: "\n\n")
        if text.count > cap { text = String(text.suffix(cap)) }
        return text
    }

    // MARK: Writing

    /// Append a fact. `durable: true` writes into `MEMORY.md` (facts that
    /// should outlive the day); otherwise the daily log. Returns the file written.
    /// The moment it was saved, and the chat it came from (`source`), go to
    /// the memory timeline (see `MemoryTimeline`); the line itself is unchanged.
    @discardableResult
    public func append(_ text: String, durable: Bool, at date: Date = .now, source: MemorySource? = nil) -> URL {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return memoryFile }
        let target = durable ? memoryFile : dailyFile(date)
        // The same lock as the timeline's edits and deletes, so an edit can't write over a line saved meanwhile.
        Self.timelineLock.lock()
        defer { Self.timelineLock.unlock() }
        guard var body = Self.readOrSetAside(target) else {
            // Unreadable and couldn't be moved aside: writing would replace what it holds with this one line.
            Log.persistence.error("memory not saved to \(target.lastPathComponent, privacy: .public): the file can't be read or set aside")
            return target
        }
        let entry = "- [\(Self.dayStamp(date))] \(clean.replacingOccurrences(of: "\n", with: " "))"
        if body.isEmpty {
            body = durable ? "# Harness memory\n\n\(entry)\n" : "# \(Self.dayStamp(date))\n\n\(entry)\n"
        } else {
            // Keep the scaffold's leading block intact; append at the end.
            if !body.hasSuffix("\n") { body += "\n" }
            body += entry + "\n"
        }
        do {
            try body.write(to: target, atomically: true, encoding: .utf8)
        } catch {
            Log.persistence.error("memory not saved to \(target.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
        appendTimelineRecord(file: target, line: entry, at: date, source: source)
        return target
    }

    /// A memory file's text before something is added to it: "" when there is none yet. One that is there but can't
    /// be read as text (a damaged file, another encoding) is moved aside first, under a name that says so, rather than
    /// being written over with the one new line — the user can still recover what it held. Nil when it could be
    /// neither read nor moved: then nothing may be written to it.
    static func readOrSetAside(_ url: URL) -> String? {
        if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        return setAside(url) == nil ? nil : ""
    }

    /// Move an unreadable file out of the way: `<name>.unreadable-<seconds>.<ext>` beside it (with a suffix when one
    /// from the same second is already there). Returns where it went; nil when it couldn't be moved.
    @discardableResult
    static func setAside(_ url: URL) -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        var aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(stamp).\(url.pathExtension)")
        if FileManager.default.fileExists(atPath: aside.path) {
            let unique = UUID().uuidString.prefix(8)
            aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(stamp)-\(unique).\(url.pathExtension)")
        }
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            Log.persistence.error("unreadable \(url.lastPathComponent, privacy: .public) set aside as \(aside.lastPathComponent, privacy: .public)")
            return aside
        } catch {
            return nil
        }
    }

    /// Fold a compaction summary's extracted key facts in. Written to the
    /// daily log (not durable MEMORY.md) — the summarizer decides what is
    /// merely today's state vs. what earns a permanent line.
    @discardableResult
    public func recordKeyFacts(_ facts: [String], at date: Date = .now, source: MemorySource? = nil) -> URL {
        guard !facts.isEmpty else { return dailyFile(date) }
        let body = "Key facts from compaction: " + facts.joined(separator: " · ")
        return append(body, durable: false, at: date, source: source)
    }

    // MARK: Importing (OpenClaw, Vision, backups)

    /// What an import found.
    public struct ImportReport: Sendable, Equatable {
        public var filesRead: Int
        public var linesAdded: Int
        public var linesSkipped: Int
        public var target: URL
    }

    /// Import memories from another install — OpenClaw's `~/.openclaw/memory/`,
    /// a Vision backup's `MEMORY.md` + `memory/`, or any folder or `.md` file —
    /// into *this* harness's general memory (app support), where every mode
    /// and every chat reads it. Never into a project folder.
    ///
    /// A file named `MEMORY.md` (or any `.md` that isn't a date) goes to the
    /// durable file when `durable` is true, else to today's log; date-named
    /// files (`YYYY-MM-DD.md`) go to their own daily log so the timeline stays
    /// honest either way. Lines are deduplicated against what's already there.
    @discardableResult
    public func importMemories(from url: URL, durable: Bool = true) -> ImportReport {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return ImportReport(filesRead: 0, linesAdded: 0, linesSkipped: 0, target: memoryFile)
        }

        // Collect (sourceURL, destinationKind) pairs.
        var files: [(url: URL, dated: Bool)] = []
        if isDirectory.boolValue {
            let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil)
            for case let file as URL in enumerator ?? NSEnumerator() {
                guard file.pathExtension == "md" else { continue }
                files.append((file, Self.isDated(file)))
            }
        } else if url.pathExtension == "md" {
            files = [(url, Self.isDated(url))]
        }
        guard !files.isEmpty else {
            return ImportReport(filesRead: 0, linesAdded: 0, linesSkipped: 0, target: durable ? memoryFile : dailyFile())
        }

        // Existing lines (durable file and every dated log), so an import is
        // idempotent. Keys are normalized; the original text is kept verbatim.
        var known = Set(self.durable().split(separator: "\n").map { Self.normalizeImportLine(String($0)) })
        for existing in (try? FileManager.default.contentsOfDirectory(at: memoryDirectory, includingPropertiesForKeys: nil)) ?? []
        where existing.pathExtension == "md" {
            if let text = try? String(contentsOf: existing, encoding: .utf8) {
                text.split(separator: "\n").forEach { known.insert(Self.normalizeImportLine(String($0))) }
            }
        }
        var durableBody = self.durable()
        var report = ImportReport(filesRead: 0, linesAdded: 0, linesSkipped: 0, target: memoryFile)
        let dateStamp = Self.dayStamp()

        for file in files {
            guard let text = try? String(contentsOf: file.url, encoding: .utf8) else { continue }
            report.filesRead += 1
            let lines = text.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { line in
                    // Skip scaffold noise, headers and empties.
                    !line.isEmpty && line != "-" && !line.hasPrefix("#") && !line.hasPrefix("===")
                }
            for raw in lines {
                guard known.insert(Self.normalizeImportLine(raw)).inserted else {
                    report.linesSkipped += 1
                    continue
                }
                var fact = raw
                while fact.hasPrefix("- ") || fact.hasPrefix("* ") { fact = String(fact.dropFirst(2)) }
                let entry = "- [imported \(dateStamp)] \(fact)"
                if file.dated {
                    // Keep the original day: append to that date's log.
                    let day = file.url.deletingPathExtension().lastPathComponent
                    let target = memoryDirectory.appendingPathComponent("\(day).md")
                    try? FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: true)
                    // An unreadable day's log is set aside first; one that can't be moved isn't written over.
                    guard let existing = Self.readOrSetAside(target) else {
                        report.linesSkipped += 1
                        continue
                    }
                    var log = existing.isEmpty ? "# \(day)\n\n" : existing
                    if !log.hasSuffix("\n") { log += "\n" }
                    log += entry + "\n"
                    try? log.write(to: target, atomically: true, encoding: .utf8)
                    report.target = target
                } else if durable {
                    if durableBody.isEmpty { durableBody = "# Harness memory\n" }
                    if !durableBody.hasSuffix("\n") { durableBody += "\n" }
                    durableBody += entry + "\n"
                    report.target = memoryFile
                } else {
                    let target = dailyFile()
                    guard var log = Self.readOrSetAside(target) else {
                        report.linesSkipped += 1
                        continue
                    }
                    if !log.hasSuffix("\n") { log += "\n" }
                    log += entry + "\n"
                    try? log.write(to: target, atomically: true, encoding: .utf8)
                    report.target = target
                }
                report.linesAdded += 1
            }
        }
        if durable, !durableBody.isEmpty {
            try? durableBody.write(to: memoryFile, atomically: true, encoding: .utf8)
        }
        return report
    }

    /// True when the file's name is a date (`2026-01-31.md`) — a daily log.
    static func isDated(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.count == 10 && stem.prefix(4).allSatisfy(\.isNumber) && stem.contains("-")
    }

    /// One imported fact, normalized for comparison: trimmed, lowercased, list
    /// markers and any earlier "[imported …]" stamp stripped.
    static func normalizeImportLine(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        while s.hasPrefix("- ") || s.hasPrefix("* ") { s = String(s.dropFirst(2)) }
        if s.hasPrefix("[imported "), let marker = s.range(of: "] ") {
            s = String(s[marker.upperBound...])
        }
        return s
    }
}

// MARK: - The model's memory tools

/// `save_memory`: the model writes a fact it thinks it will need later — about
/// the user, a person, a project, a decision. Goes to the *harness* memory
/// (app support), never into the code folder.
public struct SaveMemoryTool: ToolExecutor {
    public static let name = "save_memory"
    public static let spec = ToolSpec(
        name: name,
        description: """
        Save a fact you will need later to the harness's persistent memory — about the user, \
        a person they work with, a project, a preference, or a decision. Saved across all \
        chats and projects (never inside the code folder). Use for things worth remembering \
        beyond this conversation: not transient state. durable: true for lasting facts \
        (preferences, who people are), false for today's working state.
        """,
        parameters: """
        {"type":"object","properties":{
            "content":{"type":"string","description":"The fact, one line, specific."},
            "durable":{"type":"boolean","description":"true = lasting fact (default); false = today's log.","default":true}
        },"required":["content"]}
        """)

    public let memory: HarnessMemory
    /// The chat the tool works for, so the memory timeline can say where a memory came from.
    public let source: MemorySource?

    public init(memory: HarnessMemory, source: MemorySource? = nil) {
        self.memory = memory
        self.source = source
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let content = Self.string(args, "content") ?? ""
        let durable = Self.bool(args, "durable", default: true)
        guard !content.isEmpty else { return ToolResult(output: "Error: content is required.") }
        memory.append(content, durable: durable, source: source)
        return ToolResult(output: durable ? "Saved to harness memory (durable)." : "Saved to today's harness memory log.")
    }
}

/// `read_memory`: what the harness already knows, so the model doesn't ask or
/// re-derive it. The prompt block already carries it; this re-reads on demand.
public struct ReadMemoryTool: ToolExecutor {
    public static let name = "read_memory"
    public static let spec = ToolSpec(
        name: name,
        description: """
        Read the harness's persistent memory: durable facts (MEMORY.md) and today's log. \
        The prompt already includes this; use this tool to re-check without waiting \
        for a fresh prompt, or to see more history than the prompt carries.
        """,
        parameters: """
        {"type":"object","properties":{
            "all":{"type":"boolean","description":"true = every daily log too (bounded); false = durable + today.","default":false}
        },"required":[]}
        """)

    public let memory: HarnessMemory

    public init(memory: HarnessMemory) { self.memory = memory }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        var parts = ["=== Harness memory (durable) ===", memory.durable()]
        if Self.bool(args, "all", default: false) {
            let files = (try? FileManager.default.contentsOfDirectory(at: memory.memoryDirectory,
                                                                     includingPropertiesForKeys: nil))?
                .filter { $0.pathExtension == "md" }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
                .prefix(14) ?? []
            for file in files {
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                parts.append("=== \(file.lastPathComponent) ===\n\(String(text.suffix(2_000)))")
            }
        } else {
            parts.append("=== Today ===\n\(memory.daily())")
        }
        let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolResult(output: joined.isEmpty ? "Harness memory is empty." : String(joined.prefix(16_000)))
    }
}
