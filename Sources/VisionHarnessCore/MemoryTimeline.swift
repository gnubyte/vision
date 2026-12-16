import Foundation

// MARK: - The memory timeline
//
// Every memory the harness keeps, in the order it was saved: newest first,
// grouped by day, with the chat it came from where that is known. The markdown
// files stay the single source of truth — they are what the model reads, and
// the timeline never changes their text beyond what the user edits or deletes.
// What the files can't hold (the exact time a line was saved, and which chat
// saved it) lives beside them in `memory/timeline.json`, one record per saved
// line. Lines without a record — written before the timeline existed, typed in
// by hand, imported — still show: dated by their `[YYYY-MM-DD]` stamp or their
// daily log's name, or as undated.

/// The chat a memory was saved from.
public struct MemorySource: Codable, Hashable, Sendable {
    public var chatID: String
    public var chatTitle: String?

    public init(chatID: String, chatTitle: String? = nil) {
        self.chatID = chatID
        self.chatTitle = chatTitle
    }
}

/// One memory line, as the timeline shows it.
public struct MemoryEntry: Identifiable, Hashable, Sendable {
    /// Stable while the file is unchanged: the file and the line's position.
    public var id: String { "\(fileName)#\(lineIndex)" }
    /// The fact itself, without its list marker or date stamp.
    public var text: String
    /// The whole line as stored, to find it again before changing it.
    public var rawLine: String
    /// What comes before `text` on the line ("- [2026-12-15] "), kept on edit.
    public var prefix: String
    /// `MEMORY.md`, or a daily log's name (`2026-12-15.md`).
    public var fileName: String
    public var lineIndex: Int
    /// True for `MEMORY.md` (lasting facts), false for a daily log.
    public var durable: Bool
    /// When it was saved: the exact moment when recorded, else the start of its day; nil when undated.
    public var at: Date?
    /// True when `at` is the exact moment it was saved (not just its day).
    public var exactTime: Bool
    /// `yyyy-MM-dd`, when the line's day is known.
    public var day: String?
    /// Came in through "Import Memories…".
    public var imported: Bool
    public var source: MemorySource?

    /// Case-insensitive match on the text and the chat's title, for the search field.
    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return text.localizedCaseInsensitiveContains(q)
            || (source?.chatTitle?.localizedCaseInsensitiveContains(q) ?? false)
            || (day?.contains(q) ?? false)
    }
}

/// One saved line's details that the markdown can't carry.
struct MemoryTimelineRecord: Codable, Hashable, Sendable {
    var file: String
    var line: String
    var at: Date
    var source: MemorySource?
}

extension HarnessMemory {
    /// Where the timeline's records live, beside the daily logs.
    public var timelineFile: URL { memoryDirectory.appendingPathComponent("timeline.json") }

    /// One lock for the timeline's read-modify-write cycles, across every copy of the memory.
    static let timelineLock = NSLock()

    private static let recordEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let recordDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    func readTimelineRecords() -> [MemoryTimelineRecord] {
        guard let data = try? Data(contentsOf: timelineFile) else { return [] }
        return (try? Self.recordDecoder.decode([MemoryTimelineRecord].self, from: data)) ?? []
    }

    /// The records, before they are changed and written back. A file that is there but doesn't decode (written by a
    /// newer build, or damaged) is moved aside first: writing back only the new record would lose every earlier
    /// line's date and chat for good. Nil when such a file couldn't be moved aside: then it mustn't be written.
    func readTimelineRecordsForChange() -> [MemoryTimelineRecord]? {
        guard let data = try? Data(contentsOf: timelineFile) else {
            return FileManager.default.fileExists(atPath: timelineFile.path) ? nil : []
        }
        if let records = try? Self.recordDecoder.decode([MemoryTimelineRecord].self, from: data) { return records }
        return Self.setAside(timelineFile) == nil ? nil : []
    }

    func writeTimelineRecords(_ records: [MemoryTimelineRecord]) {
        try? FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: true)
        guard let data = try? Self.recordEncoder.encode(records) else { return }
        do {
            try data.write(to: timelineFile, options: .atomic)
        } catch {
            Log.persistence.error("memory timeline not saved: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Note when (and from which chat) a line was saved. The caller holds `timelineLock`.
    func appendTimelineRecord(file: URL, line: String, at date: Date, source: MemorySource?) {
        guard var records = readTimelineRecordsForChange() else { return }
        records.append(MemoryTimelineRecord(file: file.lastPathComponent, line: line, at: date, source: source))
        writeTimelineRecords(records)
    }

    // MARK: Reading

    /// Every memory, newest first. Reads the files; call it off the main thread.
    public func timeline() -> [MemoryEntry] {
        Self.timelineLock.lock()
        defer { Self.timelineLock.unlock() }
        var records = readTimelineRecords()
        var entries: [MemoryEntry] = []
        var files: [(url: URL, durable: Bool)] = [(memoryFile, true)]
        let logs = (try? FileManager.default.contentsOfDirectory(at: memoryDirectory, includingPropertiesForKeys: nil)) ?? []
        files += logs.filter { $0.pathExtension == "md" && Self.isDated($0) }.map { ($0, false) }
        for file in files {
            guard let text = try? String(contentsOf: file.url, encoding: .utf8) else { continue }
            let fileDay = file.durable ? nil : file.url.deletingPathExtension().lastPathComponent
            for (index, raw) in text.components(separatedBy: "\n").enumerated() {
                guard var entry = Self.parseMemoryLine(raw, fileName: file.url.lastPathComponent, lineIndex: index,
                                                       durable: file.durable, fileDay: fileDay) else { continue }
                // Each record vouches for one line: the first unclaimed one that matches.
                if let match = records.firstIndex(where: { $0.file == entry.fileName && $0.line == raw }) {
                    entry.at = records[match].at
                    entry.exactTime = true
                    entry.source = records[match].source
                    records.remove(at: match)
                }
                entries.append(entry)
            }
        }
        return entries.sorted { a, b in
            switch (a.at, b.at) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default:
                // Same moment (or both undated): later lines were written later.
                if a.fileName != b.fileName { return a.fileName > b.fileName }
                return a.lineIndex > b.lineIndex
            }
        }
    }

    /// A list line ("- [2026-12-15] fact") as a timeline entry; nil for
    /// headings, prose, blank lines and the scaffold's empty "-".
    static func parseMemoryLine(_ raw: String, fileName: String, lineIndex: Int, durable: Bool,
                                fileDay: String?) -> MemoryEntry? {
        let leading = raw.prefix { $0 == " " || $0 == "\t" }
        var rest = Substring(raw.dropFirst(leading.count))
        guard rest.hasPrefix("- ") || rest.hasPrefix("* ") else { return nil }
        rest = rest.dropFirst(2)
        var day = fileDay
        var imported = false
        if rest.hasPrefix("["), let close = rest.range(of: "] ") {
            var stamp = rest[rest.index(after: rest.startIndex)..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if stamp.hasPrefix("imported ") {
                imported = true
                stamp = String(stamp.dropFirst("imported ".count))
            }
            let candidate = String(stamp.prefix(10))
            if Self.isDayStamp(candidate) {
                day = candidate
                rest = rest[close.upperBound...]
            }
        }
        let text = rest.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        let prefix = String(raw[raw.startIndex..<rest.startIndex])
        let at = day.flatMap(Self.startOfDay)
        return MemoryEntry(text: text, rawLine: raw, prefix: prefix, fileName: fileName, lineIndex: lineIndex,
                           durable: durable, at: at, exactTime: false, day: day, imported: imported, source: nil)
    }

    static func isDayStamp(_ s: String) -> Bool {
        let parts = s.split(separator: "-")
        return s.count == 10 && parts.count == 3 && parts.allSatisfy { $0.allSatisfy(\.isNumber) }
    }

    static func startOfDay(_ stamp: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: stamp)
    }

    // MARK: Changing

    /// Remove a memory: its line leaves its file (and the model's memory), and its record goes.
    @discardableResult
    public func deleteMemory(_ entry: MemoryEntry) -> Bool {
        rewriteLine(of: entry, with: nil)
    }

    /// Change a memory's text, keeping its stamp. One line: newlines become spaces.
    @discardableResult
    public func editMemory(_ entry: MemoryEntry, to newText: String) -> Bool {
        let clean = newText.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return deleteMemory(entry) }
        return rewriteLine(of: entry, with: entry.prefix + clean)
    }

    private func rewriteLine(of entry: MemoryEntry, with replacement: String?) -> Bool {
        Self.timelineLock.lock()
        defer { Self.timelineLock.unlock() }
        let url = entry.durable ? memoryFile : memoryDirectory.appendingPathComponent(entry.fileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        var lines = text.components(separatedBy: "\n")
        // The line where it was, or — when the file changed since — wherever it is now.
        let index: Int
        if entry.lineIndex < lines.count, lines[entry.lineIndex] == entry.rawLine {
            index = entry.lineIndex
        } else if let found = lines.firstIndex(of: entry.rawLine) {
            index = found
        } else {
            return false
        }
        if let replacement { lines[index] = replacement } else { lines.remove(at: index) }
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        if var records = readTimelineRecordsForChange(),
           let match = records.firstIndex(where: { $0.file == entry.fileName && $0.line == entry.rawLine }) {
            if let replacement { records[match].line = replacement } else { records.remove(at: match) }
            writeTimelineRecords(records)
        }
        return true
    }
}
