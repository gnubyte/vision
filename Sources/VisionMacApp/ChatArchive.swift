import Foundation
import Observation
import VisionHarnessCore

/// One chat in the archive, without its timeline.
struct ArchivedChat: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let project: String?
    let branch: String?
    let reason: String?
    let archivedAt: Date
    let updatedAt: Date
    /// When the chat began; nil for an older file whose rows carry no time.
    var startedAt: Date? = nil
    let file: URL
}

/// Chats kept on disk after they leave the sidebar:
/// `~/Library/Application Support/DSHMac/archive/`, a JSON file per chat (the
/// same format as a live one) with a readable Markdown copy beside it.
@MainActor
@Observable
public final class ChatArchive {
    private(set) var chats: [ArchivedChat] = [] {
        didSet { edits &+= 1 }
    }
    /// Bumped on every change to `chats`, so a scan that finishes after an archive or restore doesn't overwrite it
    /// with what the folder held before.
    @ObservationIgnored private var edits = 0
    let directory: URL
    /// The pictures and clips of the chats' work: a chat deleted for good takes its own with it.
    @ObservationIgnored private let workFiles: WorkFiles?

    /// The parts of a chat file the archive reads. `items` stays a raw value
    /// so reading can't lose fields, and writing back is byte-faithful enough.
    private struct File: Codable {
        struct Item: Codable {
            var kind: String
            var text: String?
            var toolName: String?
            var argSummary: String?
            var output: String?
            var at: Date?
        }
        var session: LogSession
        /// The chat's older rows, sealed in runs beside the file (`ChatBlobs` "Sealed rows"); read into `items` by
        /// `read(_:)`.
        var sealed: [String]?
        var items: [Item]
    }

    /// A chat file with its sealed runs read back in front of its own rows. Nil when the file or a run can't be read.
    nonisolated private static func read(_ url: URL) -> File? {
        guard let data = try? Data(contentsOf: url), var file = try? JSONDecoder().decode(File.self, from: data) else {
            return nil
        }
        if let sealed = file.sealed, !sealed.isEmpty {
            guard let earlier = ChatBlobs.readSealed(sealed, as: File.Item.self,
                                                     in: ChatBlobs.directory(forChatFile: url)) else { return nil }
            file.items = earlier + file.items
            file.sealed = nil
        }
        return file
    }

    /// Just what the index needs from a chat file: the session row and when its rows happened — not the message
    /// text and tool output, so building the index at launch doesn't decode the whole archive.
    private struct Header: Decodable {
        struct Item: Decodable { var at: Date? }
        var session: LogSession
        var items: [Item]?
    }

    /// The Markdown copy of the chat archived last, still being written (tests wait on it).
    @ObservationIgnored private(set) var pendingWrite: Task<Void, Never>?

    init(directory: URL, workFiles: WorkFiles? = nil) {
        self.directory = directory
        self.workFiles = workFiles
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        reload()
    }

    /// Read the index afresh. Off the main thread: an archive can get big.
    func reload() {
        let directory = directory, started = edits
        Task.detached(priority: .utility) {
            let chats = Self.scan(directory)
            await MainActor.run {
                // Changed meanwhile: read the folder again rather than lose the change.
                if self.edits == started { self.chats = chats } else { self.reload() }
            }
        }
    }

    nonisolated private static func scan(_ directory: URL) -> [ArchivedChat] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }.compactMap { url -> ArchivedChat? in
            guard let data = try? Data(contentsOf: url),
                  let header = try? JSONDecoder().decode(Header.self, from: data) else { return nil }
            return Self.row(header.session, firstAt: header.items?.first?.at, url: url)
        }
        .sorted { $0.archivedAt > $1.archivedAt }
    }

    nonisolated private static func row(_ file: File, url: URL) -> ArchivedChat {
        row(file.session, firstAt: file.items.first?.at, url: url)
    }

    nonisolated private static func row(_ session: LogSession, firstAt: Date?, url: URL) -> ArchivedChat {
        let projectPath = session.worktree?.repoPath ?? session.cwd
        return ArchivedChat(id: session.id, title: session.title,
                            project: projectPath.map { URL(fileURLWithPath: $0).lastPathComponent },
                            branch: session.worktree?.branch, reason: session.archiveReason,
                            archivedAt: session.archivedAt ?? session.updatedAt,
                            updatedAt: session.updatedAt,
                            startedAt: TranscriptStamp.known(session.startedAt ?? firstAt), file: url)
    }

    /// Chats whose files are still on their way into the archive (`ConversationLog.releaseForArchive`).
    @ObservationIgnored private var moving: [String: ArchiveMove] = [:]

    func archive(_ id: String, from log: ConversationLog, reason: String) {
        log.updateMeta(id) {
            $0.archivedAt = .now
            $0.archiveReason = reason
        }
        // (When the session row has no start time, the file's first row gives it once the file is read back below.)
        let session = log.session(id)
        let target = directory.appendingPathComponent("\(id).json")
        // A chat archived before (and restored since) mustn't be searched by its old text.
        Self.textCache.forget(target)
        // The file is written and moved on the log's I/O queue; nothing here waits for it.
        guard let move = log.releaseForArchive(id, into: directory) else { return }
        moving[id] = move
        // The row goes in now, from the session the log held; the file is read back and its Markdown copy written
        // off the main thread once it has arrived.
        if let session { chats.insert(Self.row(session, firstAt: nil, url: target), at: 0) }
        let previous = pendingWrite
        // The reading and writing happen off the main thread and hand back only the row; the main actor applies it.
        // (Swift 6.1 won't let a detached task carry `self` back to the main actor.)
        pendingWrite = Task { @MainActor [weak self] in
            await previous?.value
            let moved = await move.moved
            if self?.moving[id] === move { self?.moving[id] = nil }
            guard moved else {
                // The file stays with the live chats, so nothing is lost; it comes back next launch.
                _ = log.adopt(fileAt: move.source)
                self?.chats.removeAll { $0.id == id && $0.file == target }
                return
            }
            let row = await Task.detached(priority: .utility) { () -> ArchivedChat? in
                guard let file = Self.read(target) else { return nil }
                let copy = target.deletingPathExtension().appendingPathExtension("md")
                try? Self.markdown(file).write(to: copy, atomically: true, encoding: .utf8)
                // Restored or deleted while the copy was being written: it goes too.
                if !FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.removeItem(at: copy) }
                return Self.row(file, url: target)
            }.value
            // Restored or deleted forever meanwhile: nothing to show.
            guard let self, let row, FileManager.default.fileExists(atPath: target.path) else { return }
            if let index = self.chats.firstIndex(where: { $0.id == row.id }) {
                if self.chats[index] != row { self.chats[index] = row }
            } else {
                // Not there: no session row to show at once, or a scan of the folder that ran before the file arrived
                // replaced the list.
                self.chats.insert(row, at: 0)
            }
        }
    }

    /// A chat archived a moment ago may still be on its way here: wait for it before touching its files (restoring
    /// or deleting it straight after archiving it). This is the chat's own last write, nothing else.
    private func waitForArrival(_ id: String) {
        guard let move = moving.removeValue(forKey: id) else { return }
        move.waitUntilDone()
    }

    /// Move a chat back. Returns its session row, repointed at the project
    /// when its worktree no longer exists.
    func restore(_ id: String, into log: ConversationLog) -> LogSession? {
        waitForArrival(id)
        let source = directory.appendingPathComponent("\(id).json")
        let target = log.directory.appendingPathComponent("\(id).json")
        guard let data = try? Data(contentsOf: source), var file = try? JSONDecoder().decode(RawFile.self, from: data) else { return nil }
        file.session.archivedAt = nil
        file.session.archiveReason = nil
        if let worktree = file.session.worktree, !FileManager.default.fileExists(atPath: worktree.worktreePath) {
            file.session.cwd = worktree.repoPath
            file.session.worktree = nil
        }
        guard let updated = try? JSONEncoder().encode(file), (try? updated.write(to: target, options: .atomic)) != nil,
              let row = log.adopt(fileAt: target) else { return nil }
        // The output kept beside the file goes back with it.
        let blobs = ChatBlobs.directory(forChatFile: source)
        if FileManager.default.fileExists(atPath: blobs.path) {
            let liveBlobs = ChatBlobs.directory(forChatFile: target)
            try? FileManager.default.removeItem(at: liveBlobs)
            try? FileManager.default.moveItem(at: blobs, to: liveBlobs)
        }
        removeFiles(id)
        chats.removeAll { $0.id == id }
        return row
    }

    /// Keeps every stored field when a restore edits the session.
    private struct RawFile: Codable {
        var session: LogSession
        var sealed: [String]?
        var items: [JSONValue]
    }

    func deleteForever(_ id: String) {
        waitForArrival(id)
        removeFiles(id)
        // (Archiving keeps the pictures and clips of its work, for when it is brought back.)
        if let workFiles { Task.detached(priority: .utility) { workFiles.remove(id) } }
        chats.removeAll { $0.id == id }
    }

    private func removeFiles(_ id: String) {
        Self.textCache.forget(directory.appendingPathComponent("\(id).json"))
        let fm = FileManager.default
        try? fm.removeItem(at: directory.appendingPathComponent("\(id).json"))
        try? fm.removeItem(at: directory.appendingPathComponent("\(id).md"))
        try? fm.removeItem(at: ChatBlobs.directory(forChatFile: directory.appendingPathComponent("\(id).json")))
    }

    /// The readable transcript of an archived chat.
    nonisolated static func transcript(of chat: ArchivedChat) -> String {
        guard let file = read(chat.file) else {
            return "This chat's file couldn't be read: \(chat.file.path)"
        }
        return markdown(file)
    }

    /// Chats whose title or text contains every word of `query`. Stops early (with what it has) when the calling
    /// task is cancelled; a chat's text is read and lowercased once, then kept for later searches.
    nonisolated static func search(_ query: String, in chats: [ArchivedChat]) -> [ArchivedChat] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var found: [ArchivedChat] = []
        for chat in chats {
            if Task.isCancelled { break }
            if ModelSearch.matches(query: query, fields: [chat.title, chat.project ?? "", chat.branch ?? ""]) {
                found.append(chat)
                continue
            }
            guard !words.isEmpty, let text = textCache.text(for: chat.file, read: { url in
                guard let file = read(url) else { return nil }
                return file.items.compactMap(\.text).joined(separator: " ").lowercased()
            }) else { continue }
            if words.allSatisfy({ text.contains($0) }) { found.append(chat) }
        }
        return found
    }

    /// The same, off the main thread; cancelling the calling task stops the search.
    nonisolated static func matching(_ query: String, in chats: [ArchivedChat]) async -> [ArchivedChat] {
        let task = Task.detached(priority: .userInitiated) { search(query, in: chats) }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Archived chats' lowercased message text by file, filled by searches. An archived file doesn't change; a
    /// restored or deleted one drops out.
    nonisolated private static let textCache = TextCache()

    private final class TextCache: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [URL: String] = [:]

        func text(for url: URL, read: (URL) -> String?) -> String? {
            if let cached = lock.withLock({ texts[url] }) { return cached }
            guard let text = read(url) else { return nil }
            lock.withLock { texts[url] = text }
            return text
        }

        func forget(_ url: URL) {
            lock.withLock { texts[url] = nil }
        }
    }

    nonisolated private static func markdown(_ file: File) -> String {
        render(title: file.session.title, project: file.session.worktree?.repoPath ?? file.session.cwd,
               branch: file.session.worktree?.branch,
               rows: file.items.map { (kind: $0.kind, text: $0.text, tool: $0.toolName, args: $0.argSummary, output: $0.output) })
    }

    /// A chat as Markdown: the archive's copy, and what gets sent to Guardian.
    nonisolated static func render(title: String, project: String?, branch: String?,
                                   rows: [(kind: String, text: String?, tool: String?, args: String?, output: String?)]) -> String {
        var out = "# \(title)\n"
        if let project { out += "\nProject: `\(project)`" }
        if let branch { out += "\nBranch: `\(branch)`" }
        out += "\n"
        // Every change to the to-do list is a row of its own: the last one is how it was left.
        let plan = rows.lastIndex { $0.kind == "todos" }
        for (index, row) in rows.enumerated() {
            switch row.kind {
            case "user": out += "\n## You\n\n\(row.text ?? "")\n"
            case "assistant": out += "\n## Assistant\n\n\(row.text ?? "")\n"
            case "tool":
                out += "\n> Tool: `\(row.tool ?? "tool")` \(row.args ?? "")\n"
                if let summary = row.text, !summary.isEmpty { out += "> \(summary.replacingOccurrences(of: "\n", with: " "))\n" }
            case "compaction": out += "\n---\n\n*Earlier messages were summarized:*\n\n\(row.text ?? "")\n\n---\n"
            case "notice", "error", "ticks": out += "\n*\(row.text ?? "")*\n"
            case "todos":
                guard index == plan, let items = WorkPlan.read(row.output), !items.isEmpty else { break }
                out += "\n" + items.map { "- [\($0.status == .completed ? "x" : " ")] \($0.content)" }.joined(separator: "\n") + "\n"
            case "shots":
                guard let shots = WorkShots(goal: row.text, subject: row.args, stored: row.output) else { break }
                for picture in shots.pictures {
                    out += "\n*\(picture.isClip ? "Video" : "Screenshot") of \(shots.what): \(picture.path ?? picture.name)*\n"
                }
            default: break
            }
        }
        return out
    }
}
