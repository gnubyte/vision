import Foundation
import Observation
import VisionHarnessCore

/// One stored transcript row.
public struct LogItemRow: Identifiable, Hashable, Sendable {
    public let sessionID: String
    public var seq: Int
    public var id: String { "\(sessionID):\(seq)" }
    /// user | assistant | tool | toolResult | notice | error
    public var kind: String
    public var text: String?
    public var toolName: String?
    public var argSummary: String?
    public var output: String?
    public var isError: Bool
    /// When the row happened; `TranscriptStamp.unknown` for a row stored without one (an older log).
    public var at: Date
    /// On an assistant row: the turn's tokens, speed and timing (its footer).
    public var stats: GenerationStats?
    /// On a tool row: the files the call created, changed or deleted.
    public var edits: [FileEdit]?
    /// On a user row: the message was sent into a running turn (part of that turn, not a prompt of its own).
    public var steered: Bool

    public init(sessionID: String, seq: Int, kind: String, text: String?,
                toolName: String?, argSummary: String?, output: String?,
                isError: Bool, at: Date, stats: GenerationStats? = nil, edits: [FileEdit]? = nil,
                steered: Bool = false) {
        self.sessionID = sessionID
        self.seq = seq
        self.kind = kind
        self.text = text
        self.toolName = toolName
        self.argSummary = argSummary
        self.output = output
        self.isError = isError
        self.at = at
        self.stats = stats
        self.edits = edits
        self.steered = steered
    }
}

/// Stored session metadata.
public struct LogSession: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var title: String
    public var cwd: String?
    public var preset: String?
    public var updatedAt: Date
    /// A chat without a project working in a folder other than its own scratch folder (a queue task from a chat
    /// without a project works in that chat's folder). Nil = its own.
    public var scratch: String?
    /// Folders added to just this chat, beyond its project.
    public var additionalFolders: [String]?
    /// Set when the chat works in its own git worktree.
    public var worktree: WorktreeRef?
    /// "agent" for an Agent mode thread; nil for an ordinary chat.
    public var kind: String?
    /// Which history the chat belongs to: "chat" or "code" (chat mode and
    /// code mode keep separate histories). Nil = older file; derived from cwd.
    public var bucket: String?
    /// The Guardian person this chat talks to.
    public var person: GuardianPerson?
    /// The chat on Guardian's side, for routes Guardian holds the history of.
    public var guardianChatID: String?
    public var archivedAt: Date?
    public var archiveReason: String?
    /// When the chat began. Nil in files from before it was kept: then it is the first row's time, when that has one.
    public var startedAt: Date?
    /// Where the title came from: a `TitleSource` raw value ("user", "auto", "fixed"). Nil in files from before it
    /// was kept: then it is worked out, in the safe direction, the first time it matters (`ChatNaming.inferredSource`).
    public var titleSource: String?
    /// When the model last named the chat, or looked at its name and kept it. Nil: never.
    public var titleCheckedAt: Date?
    /// Set while a turn works in the chat, cleared when it ends. Still set at launch means the app quit or crashed
    /// mid-turn: the chat then says so (`AppTransport.markInterruptedTurns`) instead of looking finished.
    public var turnStartedAt: Date?
}

/// One row as it is stored. Fields added later are optional, so older files still read.
private struct StoredItem: Codable {
    var seq: Int
    var kind: String
    var text: String?
    var toolName: String?
    var argSummary: String?
    var output: String?
    var isError: Bool
    /// Optional so a row stored without a time reads (and shows none) instead of failing the whole file.
    var at: Date?
    var stats: GenerationStats?
    var edits: [FileEdit]?
    /// True on a message sent into a running turn; absent otherwise (and in older files).
    var steered: Bool?

    init(_ row: LogItemRow) {
        seq = row.seq
        kind = row.kind
        text = row.text
        toolName = row.toolName
        argSummary = row.argSummary
        output = row.output
        isError = row.isError
        at = TranscriptStamp.known(row.at)
        stats = row.stats
        edits = row.edits?.isEmpty == false ? row.edits : nil
        steered = row.steered ? true : nil
    }

    private enum CodingKeys: String, CodingKey {
        case seq, kind, text, toolName, argSummary, output, isError, at, stats, edits, steered
    }

    /// The extras (footer, file edits) read leniently: one row a newer build wrote differently loses its extra,
    /// never the whole chat.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int.self, forKey: .seq)
        kind = try c.decode(String.self, forKey: .kind)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName)
        argSummary = try c.decodeIfPresent(String.self, forKey: .argSummary)
        output = try c.decodeIfPresent(String.self, forKey: .output)
        isError = try c.decode(Bool.self, forKey: .isError)
        at = (try? c.decodeIfPresent(Date.self, forKey: .at)) ?? nil
        stats = (try? c.decodeIfPresent(GenerationStats.self, forKey: .stats)) ?? nil
        // Each edit on its own, so one this build doesn't understand drops alone.
        if let list = try? c.decodeIfPresent([LenientEdit].self, forKey: .edits) {
            let kept = list.compactMap(\.edit)
            edits = kept.isEmpty ? nil : kept
        } else {
            edits = nil
        }
        steered = (try? c.decodeIfPresent(Bool.self, forKey: .steered)) ?? nil
    }

    private struct LenientEdit: Decodable {
        let edit: FileEdit?
        init(from decoder: Decoder) throws { edit = try? FileEdit(from: decoder) }
    }

    func row(sessionID: String) -> LogItemRow {
        LogItemRow(sessionID: sessionID, seq: seq, kind: kind, text: text, toolName: toolName,
                   argSummary: argSummary, output: output, isError: isError, at: at ?? TranscriptStamp.unknown,
                   stats: stats, edits: edits, steered: steered == true)
    }
}

/// Per-session conversation store. One JSON file per session under
/// ~/Library/Application Support/Vision/conversations/ (`AppPaths.conversations`).
@MainActor
public final class ConversationLog {
    public static let shared = ConversationLog()

    private let dir: URL
    private var rows: [String: LogSession] = [:]
    /// Loaded timelines. A released session (an archived queue chat) is
    /// dropped from memory and read back from disk when next needed.
    private var items: [String: [LogItemRow]] = [:]
    /// Sessions with changes not yet written. Writes are coalesced: a long
    /// unattended run logs thousands of rows, and rewriting the whole file
    /// for every one of them grows quadratically.
    private var dirty: Set<String> = []
    private var flushScheduled = false
    /// How long a burst of changes is coalesced before it is written.
    public var writeDelay: TimeInterval = 0.75
    /// File writes happen here, in order, off the main thread.
    private let io = DispatchQueue(label: "vision.ConversationLog.io", qos: .utility)
    /// Timelines handed to the I/O queue and not on disk yet, by chat: reading a chat back takes these instead of
    /// waiting for the queue, so opening one chat never waits on other chats' writes (several agents streaming keep
    /// it busy with megabytes of JSON).
    private var unwritten: [String: (items: [LogItemRow], generation: UInt64)] = [:]
    private var writeGeneration: UInt64 = 0
    /// Chat files found at launch that couldn't be read (damaged, or from a build this one doesn't understand).
    public private(set) var unreadableFiles: [URL] = []
    /// Called when a chat couldn't be written to disk (a full disk, a folder that lost its permissions), with
    /// the reason — at most once every couple of minutes, since every later write fails the same way.
    public var onWriteError: ((String) -> Void)?
    private var lastWriteErrorAt: Date?

    private func noteWriteFailure(_ reason: String) {
        if let last = lastWriteErrorAt, Date().timeIntervalSince(last) < 120 { return }
        lastWriteErrorAt = Date()
        onWriteError?(reason)
    }

    public init(dir: URL? = nil) {
        let base = dir ?? Self.defaultDir
        self.dir = base
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let fileManager = FileManager.default
            for url in (try? fileManager.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
                where url.pathExtension == "json" {
                if let data = try? Data(contentsOf: url),
                   let file = try? JSONDecoder().decode(SessionFile.self, from: data) {
                    // Timelines load on demand (loadItems): holding every
                    // chat's full history in memory doesn't scale to a long queue.
                    var session = file.session
                    if session.startedAt == nil { session.startedAt = file.items.first?.at }
                    rows[session.id] = session
                } else {
                    // Left where it is (nothing here overwrites a chat it never loaded), and reported: a chat
                    // that silently isn't in the sidebar any more looks exactly like a chat that was deleted.
                    unreadableFiles.append(url)
                }
            }
        } catch {}
    }

    static var defaultDir: URL { AppPaths.conversations }

    private func fileURL(_ id: String) -> URL { dir.appendingPathComponent("\(id).json") }

    public func upsert(id: String, cwd: String?, title: String, preset: String?, scratch: String? = nil) {
        var row = rows[id] ?? LogSession(id: id, title: title, cwd: cwd, preset: preset, updatedAt: .now, startedAt: .now)
        row.title = title
        row.updatedAt = .now
        if let cwd, !cwd.isEmpty { row.cwd = cwd }
        if let preset { row.preset = preset }
        if let scratch, !scratch.isEmpty { row.scratch = scratch }
        rows[id] = row
        persist(id)
    }

    /// Change a chat's stored details (folders, worktree, kind, person…).
    public func updateMeta(_ id: String, _ change: (inout LogSession) -> Void) {
        guard var row = rows[id] else { return }
        change(&row)
        rows[id] = row
        persist(id)
    }

    public func session(_ id: String) -> LogSession? { rows[id] }

    public func list() -> [LogSession] {
        rows.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func loadItems(_ id: String) -> [LogItemRow] {
        if let loaded = items[id] { return loaded }
        let loaded = readItems(id) ?? []
        if rows[id] != nil { items[id] = loaded }
        return loaded
    }

    /// The chat's timeline if it can be had without reading its file (loaded, or still on its way to the disk).
    public func itemsInMemory(_ id: String) -> [LogItemRow]? {
        items[id] ?? unwritten[id]?.items
    }

    /// Where the chat's file is, and roughly how big it is (0 when there is none).
    public func storedFile(_ id: String) -> (url: URL, size: Int) {
        let url = fileURL(id)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        return (url, size ?? 0)
    }

    /// A chat's rows, read and decoded from its file — off the main thread (see `AppTransport.hydrateAsync`).
    public nonisolated static func readRows(at url: URL, sessionID id: String) -> [LogItemRow]? {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SessionFile.self, from: data) else { return nil }
        return file.items.map { $0.row(sessionID: id) }
    }

    /// Take a timeline read off the main thread as the chat's loaded one — unless the chat got one of its own in the
    /// meantime (a row recorded while the file was being read), which wins. Returns the timeline now held.
    @discardableResult
    public func adoptRead(_ id: String, _ read: [LogItemRow]) -> [LogItemRow] {
        if let current = itemsInMemory(id) {
            if rows[id] != nil, items[id] == nil { items[id] = current }
            return current
        }
        if rows[id] != nil { items[id] = read }
        return read
    }

    /// Write this session's pending changes now and drop its timeline from
    /// memory; `loadItems` reads it back from disk on demand.
    public func release(_ id: String) {
        if dirty.remove(id) != nil { write(id) }
        items[id] = nil
    }

    /// Write every pending change. `wait` blocks until the bytes are on disk
    /// (app termination, tests).
    public func flush(wait: Bool = false) {
        flushScheduled = false
        let ids = dirty
        dirty = []
        for id in ids { write(id) }
        if wait { io.sync {} }
    }

    private func readItems(_ id: String) -> [LogItemRow]? {
        // A write of this chat's rows still in flight: those rows are what the file is about to hold. (A write
        // without new rows — details only — leaves the rows in the file as they are, so the file can be read now.)
        if let pending = unwritten[id] { return pending.items }
        return Self.readRows(at: fileURL(id), sessionID: id)
    }

    public func recordItem(_ id: String, kind: String, text: String?,
                           toolName: String?, argSummary: String?, output: String?,
                           isError: Bool, edits: [FileEdit]? = nil, steered: Bool = false) {
        // Changed where it is held: copying the list out and back copied every row of a long chat on each call.
        if items[id] == nil { items[id] = rows[id] != nil ? readItems(id) ?? [] : [] }
        let row = LogItemRow(sessionID: id, seq: items[id]!.count, kind: kind, text: text,
                             toolName: toolName, argSummary: argSummary, output: output,
                             isError: isError, at: .now, edits: edits?.isEmpty == false ? edits : nil,
                             steered: steered)
        items[id]!.append(row)
        persist(id)
    }

    /// Change the newest stored row of `kind` in the current turn (the turn's last answer getting its footer). A
    /// prompt after the newest such row means the turn has none, and nothing changes — an earlier turn's row is
    /// never touched.
    public func updateLast(_ id: String, kind: String, _ change: (inout LogItemRow) -> Void) {
        func target(_ list: [LogItemRow]) -> Int? {
            guard let index = list.lastIndex(where: { $0.kind == kind || ($0.kind == "user" && !$0.steered) }),
                  list[index].kind == kind else { return nil }
            return index
        }
        if items[id] != nil {
            // Changed where it is held, without copying every row of a long chat out and back.
            guard let index = target(items[id]!) else { return }
            change(&items[id]![index])
        } else {
            var list = rows[id] != nil ? readItems(id) ?? [] : []
            guard let index = target(list) else { return }
            change(&list[index])
            items[id] = list
        }
        persist(id)
    }

    public func delete(_ id: String) {
        rows[id] = nil
        items[id] = nil
        unwritten[id] = nil
        dirty.remove(id)
        let url = fileURL(id)
        io.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Replace a session's stored items wholesale. Used after a turn so the
    /// persisted log tracks the (possibly compacted) model transcript exactly
    /// — summarized messages are dropped, and a "compaction" row stands in.
    public func resync(_ id: String, rows newRows: [LogItemRow]) {
        items[id] = newRows
        persist(id)
    }

    /// Store a whole chat at once, with the dates it carries, and write it now (the screenshot mode's chats).
    func store(_ session: LogSession, items newItems: [LogItemRow]) {
        rows[session.id] = session
        items[session.id] = newItems
        dirty.insert(session.id)
        flush(wait: true)
    }

    public func touch(_ id: String) {
        guard var row = rows[id] else { return }
        row.updatedAt = .now
        rows[id] = row
        persist(id)
    }

    public func touch(_ id: String, title: String) {
        guard var row = rows[id] else { return }
        row.title = title
        row.updatedAt = .now
        rows[id] = row
        persist(id)
    }

    private func persist(_ id: String) {
        guard rows[id] != nil else { return }
        dirty.insert(id)
        guard !flushScheduled else { return }
        flushScheduled = true
        let delay = writeDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            self?.flush()
        }
    }

    /// Write one session's file. The rows are a snapshot (values, so taking them is cheap); turning them into JSON
    /// happens on the I/O queue with the write itself. A long chat is megabytes of tool output, and encoding it on
    /// the main thread every time a streaming turn's changes were flushed stalled the window.
    private func write(_ id: String) {
        guard let row = rows[id] else { return }
        let url = fileURL(id)
        guard let stored = items[id] ?? unwritten[id]?.items else {
            // Only the details changed, and the timeline isn't loaded: the rows already in the file stay. They are
            // read on the I/O queue, after any write before this one, rather than on the main thread.
            io.async { [weak self] in
                do {
                    let kept = try Self.storedItems(at: url)
                    try JSONEncoder().encode(SessionFile(session: row, items: kept)).write(to: url, options: .atomic)
                } catch {
                    let reason = error.localizedDescription
                    Task { @MainActor [weak self] in self?.noteWriteFailure(reason) }
                }
            }
            return
        }
        writeGeneration &+= 1
        let generation = writeGeneration
        unwritten[id] = (stored, generation)
        io.async { [weak self] in
            do {
                let file = SessionFile(session: row, items: stored.map(StoredItem.init))
                try JSONEncoder().encode(file).write(to: url, options: .atomic)
                Task { @MainActor [weak self] in self?.written(id, generation: generation) }
            } catch {
                // Not saved: say so now, rather than at the next launch when the chat is simply shorter.
                let reason = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.written(id, generation: generation)
                    self?.noteWriteFailure(reason)
                }
            }
        }
    }

    /// A write finished: its rows are on disk (or it failed, and the file holds what it held), unless a newer one
    /// is still on its way.
    private func written(_ id: String, generation: UInt64) {
        if unwritten[id]?.generation == generation { unwritten[id] = nil }
    }

    /// The rows in a chat's file as stored; none when there is no file yet. A file that is there but can't be read
    /// is an error: writing over it would lose the chat.
    private nonisolated static func storedItems(at url: URL) throws -> [StoredItem] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: url)).items
    }

    /// Hand a chat's file over to the archive: written out now, then forgotten
    /// here. Returns where the file is, so the archive can move it.
    public func releaseForArchive(_ id: String) -> URL? {
        guard rows[id] != nil else { return nil }
        dirty.remove(id)
        write(id)
        io.sync {}
        rows[id] = nil
        items[id] = nil
        return fileURL(id)
    }

    /// Take a restored chat's file back in. The file is already in `dir`.
    public func adopt(fileAt url: URL) -> LogSession? {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SessionFile.self, from: data) else { return nil }
        var session = file.session
        if session.startedAt == nil { session.startedAt = file.items.first?.at }
        rows[session.id] = session
        return session
    }

    public var directory: URL { dir }

    private struct SessionFile: Codable {
        var session: LogSession
        var items: [StoredItem]
    }
}