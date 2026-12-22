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

/// Whether a chat has anything in its stored timeline (`ConversationLog.storedRows`).
enum StoredRows: Sendable {
    case empty
    case present
    /// Its file can't be read, so nobody can tell.
    case unknown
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
    /// Output too long to keep in the row: the name of the blob beside the chat's file that holds it (`ChatBlobs`).
    /// Absent in older files, where the output is always inline.
    var outputBlob: String?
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
        case seq, kind, text, toolName, argSummary, output, outputBlob, isError, at, stats, edits, steered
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
        outputBlob = (try? c.decodeIfPresent(String.self, forKey: .outputBlob)) ?? nil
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

    /// The row, its output read back from its blob when it has one (`blobs` is the chat's blob folder). A blob that
    /// can't be read leaves a short note in its place, naming the blob so later writes keep pointing at it.
    func row(sessionID: String, blobs: URL) -> LogItemRow {
        var output = output
        if output == nil, let outputBlob {
            output = ChatBlobs.read(outputBlob, in: blobs) ?? ChatBlobs.unavailable(outputBlob)
        }
        return LogItemRow(sessionID: sessionID, seq: seq, kind: kind, text: text, toolName: toolName,
                          argSummary: argSummary, output: output, isError: isError, at: at ?? TranscriptStamp.unknown,
                          stats: stats, edits: edits, steered: steered == true)
    }
}

/// What the main actor and the I/O queue share: per chat, the newest snapshot waiting to be written.
///
/// Each chat has one slot. A save puts its snapshot in the slot, replacing any older one still waiting, and only
/// queues a write when the slot was empty; the write takes whatever the slot holds when it runs. So however fast a
/// chat changes and however far behind the disk is, a chat has at most one write waiting, and a snapshot that a newer
/// one replaced is never encoded. (Before, every save queued its own full encode: with many chats streaming, the
/// queue filled with out-of-date copies, and archiving or quitting waited behind all of them.)
private final class WriteSlots: @unchecked Sendable {
    struct Slot: Sendable {
        var session: LogSession
        /// Nil when only the details changed and the timeline isn't in memory: the rows in the file stay.
        var items: [LogItemRow]?
        /// The save `items` came from (see `ConversationLog.unwritten`).
        var itemsGeneration: UInt64?
        /// Remove blobs the rows no longer name, after writing.
        var sweep: Bool
        /// The file there couldn't be read: move it aside rather than write over it.
        var setAside: Bool
    }

    private let lock = NSLock()
    private var slots: [String: Slot] = [:]
    private var bytes = 0
    private var encodes = 0
    private var hashed = 0
    /// Blobs known to be on disk, by chat. Only the I/O queue touches it.
    private var known: [String: Set<String>] = [:]
    /// Per chat, the blob name of each long output in its last full write, by row. A later write of the same row
    /// with the same text (usually the very same string, so comparing them costs nothing) reuses the name instead of
    /// hashing the output again. Holds only strings the chat's rows already hold; let go of when they are.
    private var refs: [String: [Int: CachedRef]] = [:]

    struct CachedRef {
        var output: String
        var ref: String
    }

    /// Per chat, the sealed runs of its last full write (`ChatBlobs` "Sealed rows"): the rows each run held and the
    /// blob it went to. A later write whose run holds the same rows (the same values, mostly the very same strings)
    /// names that blob again without encoding or hashing the run.
    private var sealed: [String: [SealedRun]] = [:]

    struct SealedRun {
        var rows: [LogItemRow]
        var ref: String
    }

    /// Put a snapshot in the chat's slot. Returns whether a write needs queueing (the slot was empty).
    func put(_ id: String, _ slot: Slot) -> Bool {
        lock.withLock {
            var slot = slot
            let waiting = slots[id]
            if let waiting {
                // A details-only save keeps the rows of the save it replaces: they haven't reached the file yet.
                if slot.items == nil {
                    slot.items = waiting.items
                    slot.itemsGeneration = waiting.itemsGeneration
                }
                slot.sweep = slot.sweep || waiting.sweep
                slot.setAside = slot.setAside || waiting.setAside
            }
            slots[id] = slot
            return waiting == nil
        }
    }

    func take(_ id: String) -> Slot? {
        lock.withLock { slots.removeValue(forKey: id) }
    }

    /// The chat is gone: whatever was waiting for it is dropped.
    func cancel(_ id: String) {
        lock.withLock { _ = slots.removeValue(forKey: id) }
    }

    func count(bytes written: Int) {
        lock.withLock {
            bytes += written
            encodes += 1
        }
    }

    func count(hashed bytes: Int) {
        lock.withLock { hashed += bytes }
    }

    var bytesWritten: Int { lock.withLock { bytes } }
    var encodeCount: Int { lock.withLock { encodes } }
    var hashedBytes: Int { lock.withLock { hashed } }

    // The blob cache (I/O queue only, but kept under the lock so the type stays honest about it).
    func knownBlobs(_ id: String) -> Set<String> { lock.withLock { known[id] ?? [] } }
    func setKnownBlobs(_ id: String, _ refs: Set<String>) { lock.withLock { known[id] = refs } }
    func forgetBlobs(_ id: String) {
        lock.withLock {
            _ = known.removeValue(forKey: id)
            _ = refs.removeValue(forKey: id)
            _ = sealed.removeValue(forKey: id)
        }
    }

    func cachedRefs(_ id: String) -> [Int: CachedRef] { lock.withLock { refs[id] ?? [:] } }
    func setCachedRefs(_ id: String, _ cache: [Int: CachedRef]) { lock.withLock { refs[id] = cache.isEmpty ? nil : cache } }
    func forgetRefs(_ id: String) {
        lock.withLock {
            _ = refs.removeValue(forKey: id)
            _ = sealed.removeValue(forKey: id)
        }
    }

    func sealedRuns(_ id: String) -> [SealedRun] { lock.withLock { sealed[id] ?? [] } }
    func setSealedRuns(_ id: String, _ runs: [SealedRun]) { lock.withLock { sealed[id] = runs.isEmpty ? nil : runs } }
}

/// A chat on its way into the archive: its file (and the output kept beside it) is moved on the conversation log's
/// I/O queue, after its last write. `moved` says how that went.
public final class ArchiveMove: @unchecked Sendable {
    /// Where the chat's file was, and where it goes.
    public let source: URL
    public let target: URL
    private let condition = NSCondition()
    private var result: Bool?
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(source: URL, target: URL) {
        self.source = source
        self.target = target
    }

    func finish(_ moved: Bool) {
        condition.lock()
        result = moved
        let waiting = waiters
        waiters = []
        condition.broadcast()
        condition.unlock()
        for waiter in waiting { waiter.resume(returning: moved) }
    }

    /// Whether the file got there (false: it stayed with the live chats, and nothing is lost).
    public var moved: Bool {
        get async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                condition.lock()
                if let result {
                    condition.unlock()
                    continuation.resume(returning: result)
                } else {
                    waiters.append(continuation)
                    condition.unlock()
                }
            }
        }
    }

    /// Wait for the move here. Only for the rare action on the same chat right after archiving it (restoring or
    /// deleting it at once); the wait is the chat's own last write, since a chat never has more than one queued.
    @discardableResult
    public func waitUntilDone() -> Bool {
        condition.lock()
        while result == nil { condition.wait() }
        let moved = result ?? false
        condition.unlock()
        return moved
    }
}

/// Per-session conversation store. One JSON file per session under
/// ~/Library/Application Support/Vision/conversations/ (`AppPaths.conversations`), with long tool output in a
/// `<id>.blobs` folder beside it (`ChatBlobs`) and its session row in a small `<id>.meta` sidecar.
@MainActor
public final class ConversationLog {
    public static let shared = ConversationLog()

    private let dir: URL
    private var rows: [String: LogSession] = [:]
    /// Loaded timelines. A released session (an archived queue chat) is
    /// dropped from memory and read back from disk when next needed.
    private var items: [String: [LogItemRow]] = [:]
    /// Sessions with changes not yet written, and when each is due. Writes are coalesced: a long
    /// unattended run logs thousands of rows, and rewriting the whole file
    /// for every one of them grows quadratically.
    private var due: [String: Date] = [:]
    /// When the pending flush fires, and a token that lets a newer one replace it.
    private var timerAt: Date?
    private var timerToken = 0
    /// How long a burst of changes is coalesced before it is written.
    public var writeDelay: TimeInterval = 0.75
    /// While a chat's turn runs, its changes wait longer the bigger its file is (2 s per MB of rows), up to this.
    /// The turn's end writes them at once (`endTurn`), as do switching chats and quitting.
    public var runningDelayCap: TimeInterval = 8
    /// Chats with a turn running now (`beginTurn` / `endTurn`).
    private var running: Set<String> = []
    /// How big each chat's file was when last written.
    private var lastWrittenBytes: [String: Int] = [:]
    /// Chats whose next write also clears out blobs its rows no longer name (after a resync).
    private var sweepNext: Set<String> = []
    /// Chats whose file was there but unreadable: set aside before the next write, never written over.
    private var setAsideNext: Set<String> = []
    /// Chats whose file couldn't be read when it was asked for: what they hold isn't known (see `storedRows`).
    private var unread: Set<String> = []
    /// File writes happen here, in order, off the main thread.
    private let io = DispatchQueue(label: "vision.ConversationLog.io", qos: .utility)
    private let slots = WriteSlots()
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
        guard (try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)) != nil else { return }
        // Timelines load on demand (loadItems): holding every chat's full history in memory doesn't scale to a long
        // queue. Most chats are listed from their small sidecar; the rest are read in full once, and get one.
        let scan = Self.scan(base)
        for session in scan.sessions { rows[session.id] = session }
        // Left where they are (nothing here overwrites a chat it never loaded), and reported: a chat that silently
        // isn't in the sidebar any more looks exactly like a chat that was deleted.
        unreadableFiles = scan.unreadable
        for (url, session) in scan.withoutMeta {
            io.async { _ = Self.writeMeta(session, for: url) }
        }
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

    /// Where the chat's file is (or will be), without looking at the disk.
    public func storedURL(_ id: String) -> URL { fileURL(id) }

    /// Where the chat's file is, and roughly how much there is to read to load it (0 when there is none): the file
    /// and the output kept beside it.
    public func storedFile(_ id: String) -> (url: URL, size: Int) {
        let url = fileURL(id)
        let fm = FileManager.default
        var size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        let blobs = ChatBlobs.directory(forChatFile: url)
        if let names = try? fm.contentsOfDirectory(at: blobs, includingPropertiesForKeys: [.fileSizeKey]) {
            size += names.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        }
        return (url, size)
    }

    /// A chat's rows, read and decoded from its file — off the main thread (see `AppTransport.hydrateAsync`). Output
    /// kept in blobs is read back into the rows.
    public nonisolated static func readRows(at url: URL, sessionID id: String) -> [LogItemRow]? {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SessionFile.self, from: data) else { return nil }
        let blobs = ChatBlobs.directory(forChatFile: url)
        guard let earlier = ChatBlobs.readSealed(file.sealed ?? [], as: StoredItem.self, in: blobs) else { return nil }
        return (earlier + file.items).map { $0.row(sessionID: id, blobs: blobs) }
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
        if due.removeValue(forKey: id) != nil { write(id) }
        items[id] = nil
        // The writer's cache of blob names holds the same strings: let go of them too, after any write queued above.
        let slots = slots
        io.async { slots.forgetRefs(id) }
    }

    /// Write every pending change. `wait` blocks until the bytes are on disk
    /// (app termination, tests). Each chat has at most one write queued, so the wait is bounded by one write per
    /// chat with changes, never by a backlog.
    public func flush(wait: Bool = false) {
        let ids = Array(due.keys)
        due = [:]
        timerAt = nil
        timerToken &+= 1
        for id in ids { write(id) }
        if wait { io.sync {} }
    }

    /// Write one chat's pending changes now (the user moved to another chat).
    public func flush(_ id: String) {
        if due.removeValue(forKey: id) != nil { write(id) }
    }

    /// A turn started in this chat: while it runs, its changes are gathered for longer when its file is big.
    public func beginTurn(_ id: String) {
        guard rows[id] != nil else { return }
        running.insert(id)
    }

    /// The turn ended: what it did is written now, not after the delay.
    public func endTurn(_ id: String) {
        running.remove(id)
        flush(id)
    }

    private func readItems(_ id: String) -> [LogItemRow]? {
        // A write of this chat's rows still in flight: those rows are what the file is about to hold. (A write
        // without new rows — details only — leaves the rows in the file as they are, so the file can be read now.)
        if let pending = unwritten[id] { return pending.items }
        let url = fileURL(id)
        if let read = Self.readRows(at: url, sessionID: id) { return read }
        // There but not readable: it is moved aside before this chat is next written, never written over.
        // (Only for a chat still here: nothing is written for one that is gone.)
        if rows[id] != nil, FileManager.default.fileExists(atPath: url.path) {
            setAsideNext.insert(id)
            unread.insert(id)
        }
        return nil
    }

    /// Whether the chat has a stored timeline, without loading one: from memory when it is there, else from a look at
    /// its file. A chat that isn't here, or whose file couldn't be read, is `.unknown`, never `.empty`.
    func storedRows(_ id: String) -> StoredRows {
        guard rows[id] != nil, !unread.contains(id) else { return .unknown }
        if let held = itemsInMemory(id) { return held.isEmpty ? .empty : .present }
        return Self.storedRows(at: fileURL(id))
    }

    /// The same from the file alone, off the main thread too. A chat nobody used has at most a small file with its
    /// details and no rows, so a bigger one is taken to have some without reading it.
    nonisolated static func storedRows(at url: URL) -> StoredRows {
        let fm = FileManager.default
        if fm.fileExists(atPath: ChatBlobs.directory(forChatFile: url).path) { return .present }
        guard fm.fileExists(atPath: url.path) else { return .empty }
        guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int else { return .unknown }
        guard size < emptyFileLimit else { return .present }
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SessionFile.self, from: data) else { return .unknown }
        return file.items.isEmpty && (file.sealed ?? []).isEmpty ? .empty : .present
    }

    /// More than a chat's details ever take.
    private nonisolated static let emptyFileLimit = 64 * 1024

    public func recordItem(_ id: String, kind: String, text: String?,
                           toolName: String?, argSummary: String?, output: String?,
                           isError: Bool, edits: [FileEdit]? = nil, steered: Bool = false) {
        // A chat that's gone (deleted while its turn wound down) keeps nothing: a timeline held for it would never
        // be written, or freed.
        guard rows[id] != nil else { return }
        // Changed where it is held: copying the list out and back copied every row of a long chat on each call.
        if items[id] == nil { items[id] = readItems(id) ?? [] }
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
        guard rows[id] != nil else { return }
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
            var list = readItems(id) ?? []
            guard let index = target(list) else { return }
            change(&list[index])
            items[id] = list
        }
        persist(id)
    }

    public func delete(_ id: String) {
        forget(id)
        slots.cancel(id)
        let url = fileURL(id)
        let slots = slots
        // The output kept beside it goes too.
        io.async {
            let fm = FileManager.default
            try? fm.removeItem(at: url)
            try? fm.removeItem(at: Self.metaURL(for: url))
            try? fm.removeItem(at: ChatBlobs.directory(forChatFile: url))
            slots.forgetBlobs(id)
        }
    }

    /// Drop everything held for a chat.
    private func forget(_ id: String) {
        rows[id] = nil
        items[id] = nil
        unwritten[id] = nil
        due[id] = nil
        running.remove(id)
        lastWrittenBytes[id] = nil
        sweepNext.remove(id)
        setAsideNext.remove(id)
        unread.remove(id)
    }

    /// Replace a session's stored items wholesale. Used after a turn so the
    /// persisted log tracks the (possibly compacted) model transcript exactly
    /// — summarized messages are dropped, and a "compaction" row stands in.
    public func resync(_ id: String, rows newRows: [LogItemRow]) {
        guard rows[id] != nil else { return }
        items[id] = newRows
        // Rows may have gone: the next write also clears out output nothing names any more.
        sweepNext.insert(id)
        persist(id)
    }

    /// Store a whole chat at once, with the dates it carries, and write it now (the screenshot mode's chats).
    func store(_ session: LogSession, items newItems: [LogItemRow]) {
        rows[session.id] = session
        items[session.id] = newItems
        due[session.id] = .now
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
        // The first change starts the chat's window; later ones ride along with it.
        if due[id] == nil { due[id] = Date().addingTimeInterval(delay(for: id)) }
        scheduleFlush()
    }

    /// How long a chat's changes are gathered. While its turn runs, a chat with a big file waits longer, so a long
    /// chat isn't re-encoded every second for the whole of a multi-hour run; the turn's end writes it at once.
    private func delay(for id: String) -> TimeInterval {
        let base = max(0, writeDelay)
        guard base > 0, running.contains(id) else { return base }
        let megabytes = Double(lastWrittenBytes[id] ?? 0) / 1_000_000
        return max(base, min(runningDelayCap, megabytes * 2))
    }

    /// Have the earliest due chat written when it is due.
    private func scheduleFlush() {
        guard let next = due.values.min() else { return }
        if let timerAt, timerAt <= next { return }
        timerAt = next
        timerToken &+= 1
        let token = timerToken
        let wait = max(0, next.timeIntervalSinceNow)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, self.timerToken == token else { return }
            self.timerAt = nil
            self.flushDue()
        }
    }

    private func flushDue() {
        let now = Date().addingTimeInterval(0.01)
        for (id, at) in due where at <= now {
            due[id] = nil
            write(id)
        }
        scheduleFlush()
    }

    /// Write one session's file. The rows are a snapshot (values, so taking them is cheap); turning them into JSON
    /// happens on the I/O queue with the write itself. A long chat is megabytes of tool output, and encoding it on
    /// the main thread every time a streaming turn's changes were flushed stalled the window.
    private func write(_ id: String) {
        guard let row = rows[id] else { return }
        // Nil: only the details changed, and the timeline isn't loaded. The rows already in the file stay; they are
        // read on the I/O queue, after any write before this one, rather than on the main thread.
        let stored = items[id] ?? unwritten[id]?.items
        writeGeneration &+= 1
        let generation = writeGeneration
        if let stored { unwritten[id] = (stored, generation) }
        let slot = WriteSlots.Slot(session: row, items: stored, itemsGeneration: stored == nil ? nil : generation,
                                   sweep: sweepNext.remove(id) != nil, setAside: setAsideNext.remove(id) != nil)
        // A write for this chat already waiting takes this snapshot instead of its own.
        guard slots.put(id, slot) else { return }
        let url = fileURL(id)
        let slots = slots
        io.async { [weak self] in
            guard let result = Self.drain(id, url: url, slots: slots) else { return }
            Task { @MainActor [weak self] in self?.finished(id, result) }
        }
    }

    private struct WriteResult: Sendable {
        var itemsGeneration: UInt64?
        var bytes: Int?
        var error: String?
    }

    /// Write the newest snapshot waiting for a chat (I/O queue). Nil when there was none: it was deleted, or an
    /// earlier write already took it.
    private nonisolated static func drain(_ id: String, url: URL, slots: WriteSlots) -> WriteResult? {
        guard let slot = slots.take(id) else { return nil }
        do {
            let fm = FileManager.default
            if slot.setAside, fm.fileExists(atPath: url.path) {
                // A name not taken yet: a failed move would spend the flag, and the next write would go over the file.
                let stamp = Int(Date().timeIntervalSince1970)
                var aside = url.appendingPathExtension("unreadable-\(stamp)")
                var attempt = 1
                while fm.fileExists(atPath: aside.path) {
                    attempt += 1
                    aside = url.appendingPathExtension("unreadable-\(stamp)-\(attempt)")
                }
                try fm.moveItem(at: url, to: aside)
            }
            let blobs = ChatBlobs.directory(forChatFile: url)
            var known = slots.knownBlobs(id)
            guard let items = slot.items else {
                // Details only: the rows stay exactly as the file has them (runs and all); just the session changes.
                let file = try storedFile(at: url)
                let data = try JSONEncoder().encode(SessionFile(session: slot.session, sealed: file.sealed,
                                                                items: file.items))
                try data.write(to: url, options: .atomic)
                if slot.sweep, let earlier = ChatBlobs.readSealed(file.sealed ?? [], as: StoredItem.self, in: blobs) {
                    known = sweep(blobs, keeping: Set((earlier + file.items).compactMap(\.outputBlob))
                                    .union(file.sealed ?? []))
                    slots.setKnownBlobs(id, known)
                }
                let metaBytes = writeMeta(slot.session, for: url)
                slots.count(bytes: data.count + metaBytes)
                return WriteResult(itemsGeneration: nil, bytes: data.count)
            }
            var stored = items.map(StoredItem.init)
            // Long output goes to blobs, written once each: the file itself stays small however long the chat gets.
            var blobBytes = 0
            let cache = slots.cachedRefs(id)
            var nextCache: [Int: WriteSlots.CachedRef] = [:]
            for index in stored.indices {
                guard let output = stored[index].output else { continue }
                // The note left for a blob that couldn't be read: the row goes on naming the blob (and the sweep below
                // keeps it), so the output comes back once the blob reads again.
                if let ref = ChatBlobs.unavailableRef(output) {
                    stored[index].output = nil
                    stored[index].outputBlob = ref
                    continue
                }
                guard ChatBlobs.belongsInBlob(output) else { continue }
                let seq = stored[index].seq
                let ref: String
                if let hit = cache[seq], hit.output == output {
                    ref = hit.ref
                } else {
                    ref = ChatBlobs.ref(for: output)
                    slots.count(hashed: output.utf8.count)
                }
                nextCache[seq] = WriteSlots.CachedRef(output: output, ref: ref)
                if !known.contains(ref) {
                    blobBytes += try ChatBlobs.write(output, ref: ref, in: blobs)
                    known.insert(ref)
                }
                stored[index].output = nil
                stored[index].outputBlob = ref
            }
            // The older rows go in sealed runs, written once each (see `ChatBlobs` "Sealed rows").
            let runs = sealableRuns(stored.count)
            let previousRuns = slots.sealedRuns(id)
            var sealedRuns: [WriteSlots.SealedRun] = []
            for run in 0..<runs {
                let range = (run * sealRunRows)..<((run + 1) * sealRunRows)
                let rows = Array(items[range])
                if run < previousRuns.count, previousRuns[run].rows == rows {
                    sealedRuns.append(previousRuns[run])
                    continue
                }
                let runData = try JSONEncoder().encode(Array(stored[range]))
                let ref = ChatBlobs.ref(for: runData)
                if !known.contains(ref) {
                    blobBytes += try ChatBlobs.write(data: runData, ref: ref, in: blobs)
                    known.insert(ref)
                }
                sealedRuns.append(WriteSlots.SealedRun(rows: rows, ref: ref))
            }
            let sealedRefs = sealedRuns.map(\.ref)
            let data = try JSONEncoder().encode(SessionFile(session: slot.session,
                                                            sealed: sealedRefs.isEmpty ? nil : sealedRefs,
                                                            items: Array(stored[(runs * sealRunRows)...])))
            try data.write(to: url, options: .atomic)
            if slot.sweep {
                known = sweep(blobs, keeping: Set(stored.compactMap(\.outputBlob)).union(sealedRefs))
            }
            slots.setKnownBlobs(id, known)
            slots.setCachedRefs(id, nextCache)
            slots.setSealedRuns(id, sealedRuns)
            let metaBytes = writeMeta(slot.session, for: url)
            slots.count(bytes: data.count + blobBytes + metaBytes)
            return WriteResult(itemsGeneration: slot.itemsGeneration, bytes: data.count)
        } catch {
            // Not saved: say so now, rather than at the next launch when the chat is simply shorter.
            return WriteResult(itemsGeneration: slot.itemsGeneration, error: error.localizedDescription)
        }
    }

    /// Remove the blobs in `folder` that `keeping` doesn't name; returns the ones left.
    private nonisolated static func sweep(_ folder: URL, keeping: Set<String>) -> Set<String> {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        var left: Set<String> = []
        for file in files {
            let ref = file.deletingPathExtension().lastPathComponent
            if keeping.contains(ref) { left.insert(ref) } else { try? fm.removeItem(at: file) }
        }
        if left.isEmpty { try? fm.removeItem(at: folder) }
        return left
    }

    /// A write finished: its rows are on disk (or it failed, and the file holds what it held), unless a newer one
    /// is still on its way.
    private func finished(_ id: String, _ result: WriteResult) {
        if let generation = result.itemsGeneration, unwritten[id]?.generation == generation { unwritten[id] = nil }
        if let bytes = result.bytes, rows[id] != nil { lastWrittenBytes[id] = bytes }
        if let reason = result.error { noteWriteFailure(reason) }
    }

    /// A chat's file as stored (its sealed runs named, not read); empty when there is no file yet. A file that is
    /// there but can't be read is an error: writing over it would lose the chat.
    private nonisolated static func storedFile(at url: URL) throws -> (sealed: [String]?, items: [StoredItem]) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (nil, []) }
        let file = try JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: url))
        return (file.sealed, file.items)
    }

    /// Rows per sealed run, and how many of the newest rows always stay in the file itself: those are the ones that
    /// still change (a tool row getting its output, an answer its footer), and a run, once written, never does.
    nonisolated static let sealRunRows = 256
    nonisolated static let sealKeepRows = 64

    /// How many whole runs of a chat with `count` rows are sealed.
    nonisolated static func sealableRuns(_ count: Int) -> Int {
        max(0, count - sealKeepRows) / sealRunRows
    }

    /// Hand a chat over to the archive: its last changes are written and its file (with the output kept beside it)
    /// is moved into `directory` on the I/O queue, so archiving never waits on the main thread for other chats'
    /// writes. The chat is forgotten here at once. Nil when it isn't here.
    public func releaseForArchive(_ id: String, into directory: URL) -> ArchiveMove? {
        guard rows[id] != nil else { return nil }
        due[id] = nil
        // Queued before the move, and on the same queue, so the move takes the file with these changes in it.
        write(id)
        forget(id)
        let source = fileURL(id)
        let move = ArchiveMove(source: source, target: directory.appendingPathComponent(source.lastPathComponent))
        let slots = slots
        io.async {
            let moved = Self.moveChat(from: move.source, to: move.target)
            slots.forgetBlobs(id)
            move.finish(moved)
        }
        return move
    }

    /// Move a chat's file, and the folder of output beside it, somewhere else. False when the file couldn't be moved
    /// (it then stays where it was).
    nonisolated static func moveChat(from source: URL, to target: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        do {
            try fm.moveItem(at: source, to: target)
        } catch {
            return false
        }
        try? fm.removeItem(at: metaURL(for: source))
        let blobs = ChatBlobs.directory(forChatFile: source)
        if fm.fileExists(atPath: blobs.path) {
            let targetBlobs = ChatBlobs.directory(forChatFile: target)
            try? fm.removeItem(at: targetBlobs)
            try? fm.moveItem(at: blobs, to: targetBlobs)
        }
        return true
    }

    /// Take a restored chat's file back in. The file is already in `dir`.
    public func adopt(fileAt url: URL) -> LogSession? {
        guard let session = Self.header(of: url) else { return nil }
        rows[session.id] = session
        return session
    }

    public var directory: URL { dir }

    // MARK: Test hooks

    /// Bytes written so far (chat files, blobs and sidecars), and how many chat files were encoded.
    nonisolated var bytesWritten: Int { slots.bytesWritten }
    nonisolated var encodeCount: Int { slots.encodeCount }
    /// Bytes of tool output run through SHA-256 so far.
    nonisolated var hashedBytes: Int { slots.hashedBytes }

    /// Wait for the writes already queued, without writing what is still being gathered.
    func waitForQueuedWrites() {
        io.sync {}
    }

    /// Hold the I/O queue until the returned closure is called: what is saved meanwhile waits in the slots.
    func holdWrites() -> @Sendable () -> Void {
        let gate = DispatchSemaphore(value: 0)
        io.async { gate.wait() }
        return { gate.signal() }
    }

    // MARK: Files

    private struct SessionFile: Codable {
        var session: LogSession
        /// The sealed runs holding the chat's older rows, oldest first; they come before `items`. Absent in a chat
        /// too short to have any, and in files from before runs were sealed.
        var sealed: [String]?
        var items: [StoredItem]
    }

    /// Just what listing a chat needs from its file: the session row, and when its first row happened (for an older
    /// file without `startedAt`). Each row's required fields are still checked, so a file the full read would reject
    /// is reported as unreadable here too, rather than listed and then found empty.
    private struct Header: Decodable {
        struct Item: Decodable {
            var at: Date?
            private enum CodingKeys: String, CodingKey { case seq, kind, isError, at }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                _ = try c.decode(Int.self, forKey: .seq)
                _ = try c.decode(String.self, forKey: .kind)
                _ = try c.decode(Bool.self, forKey: .isError)
                at = (try? c.decodeIfPresent(Date.self, forKey: .at)) ?? nil
            }
        }
        var session: LogSession
        var items: [Item]
    }

    /// The small file beside a chat's file that holds its session row, and the size and date of the chat file it
    /// was written with: at launch a chat is listed from it unless the chat file changed since (written by an older
    /// build, a crash between the two writes, the data-folder move rewriting its paths).
    private struct Meta: Codable {
        var session: LogSession
        var fileSize: Int
        var fileModified: Date
    }

    private nonisolated static func metaURL(for file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("meta")
    }

    private nonisolated static func fileStamp(_ url: URL) -> (size: Int, modified: Date)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date else { return nil }
        return (size, modified)
    }

    /// Write a chat's sidecar for the file as it is now. Returns its size (0 when it couldn't be written: the next
    /// launch reads the chat file instead).
    private nonisolated static func writeMeta(_ session: LogSession, for url: URL) -> Int {
        guard let stamp = fileStamp(url),
              let data = try? JSONEncoder().encode(Meta(session: session, fileSize: stamp.size, fileModified: stamp.modified)),
              (try? data.write(to: metaURL(for: url), options: .atomic)) != nil else { return 0 }
        return data.count
    }

    /// The session row from a chat's sidecar, when the sidecar matches the file.
    private nonisolated static func readMeta(for url: URL) -> LogSession? {
        guard let data = try? Data(contentsOf: metaURL(for: url)),
              let meta = try? JSONDecoder().decode(Meta.self, from: data),
              let stamp = fileStamp(url), stamp.size == meta.fileSize,
              abs(stamp.modified.timeIntervalSince(meta.fileModified)) < 0.001 else { return nil }
        return meta.session
    }

    /// The session row from the chat file itself (its start filled in from the first row when it has none).
    private nonisolated static func header(of url: URL) -> LogSession? {
        guard let data = try? Data(contentsOf: url),
              let header = try? JSONDecoder().decode(Header.self, from: data) else { return nil }
        var session = header.session
        if session.startedAt == nil { session.startedAt = header.items.first?.at }
        return session
    }

    /// Every chat in `dir`: from its sidecar when it has a current one, else from its file (read side by side on
    /// several threads — after an update, every chat is read this way once).
    private nonisolated static func scan(_ dir: URL) -> (sessions: [LogSession], unreadable: [URL],
                                                         withoutMeta: [(URL, LogSession)]) {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
        var sessions: [LogSession] = []
        var slow: [URL] = []
        for file in files {
            if let session = readMeta(for: file) { sessions.append(session) } else { slow.append(file) }
        }
        let toRead = slow
        let headers = ScanResults(count: toRead.count)
        DispatchQueue.concurrentPerform(iterations: toRead.count) { index in
            headers.set(index, header(of: toRead[index]))
        }
        var unreadable: [URL] = []
        var withoutMeta: [(URL, LogSession)] = []
        for (index, file) in slow.enumerated() {
            if let session = headers.value(index) {
                sessions.append(session)
                withoutMeta.append((file, session))
            } else {
                unreadable.append(file)
            }
        }
        return (sessions, unreadable, withoutMeta)
    }

    private final class ScanResults: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [LogSession?]
        init(count: Int) { values = Array(repeating: nil, count: count) }
        func set(_ index: Int, _ value: LogSession?) { lock.withLock { values[index] = value } }
        func value(_ index: Int) -> LogSession? { lock.withLock { values[index] } }
    }
}
