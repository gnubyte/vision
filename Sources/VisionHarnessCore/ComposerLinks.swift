import Foundation

// MARK: - Folders and files a message links to
//
// The composer shows a linked folder or file as a chip; the message carries it as a line at its end with the absolute
// path — "Attached folder: /Users/pat/code/api" (see `ChatFolders`) or "Attached file: /Users/pat/notes/plan.md". The
// lines are the record: the model reads them, the transcript and the log keep them, and a prompt recalled with ⌃↑ or
// from the prompt history comes back with them written out, so what it referenced can be seen and edited. The
// transcript turns the block of lines at the end back into chips (`split`), and `compose` puts the same lines back, so
// the two always agree. A file link names the file and nothing more: it doesn't send the file's contents (that is
// "Attach File…") and, unlike a folder chip, widens nothing the agent may do without asking.
//
// A picture or a file a prompt carried is kept on disk (`AttachmentStore`), and a prompt recalled into the box — ⌃↑,
// Prompt History ▸ Reuse, a draft opened after a relaunch, a message the agent stopped before reading — writes each
// one out the same way: "Attached image: /…/attachments/ab12…-shot.png", "Attached file: /…". The composer shows those
// lines as picture and file cards while they are in the text, and sending the prompt makes each picture that is still
// on disk a picture of the message again, so the model sees it as well as its path.

/// One folder or file a message links to, by absolute path.
public struct ComposerLink: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case folder
        case file
        /// A picture by path: sent as a picture again while the file is there (see the comment at the top).
        case image
    }

    public var kind: Kind
    public var path: String

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }

    public static func folder(_ path: String) -> ComposerLink { .init(kind: .folder, path: path) }
    public static func file(_ path: String) -> ComposerLink { .init(kind: .file, path: path) }
    public static func image(_ path: String) -> ComposerLink { .init(kind: .image, path: path) }

    /// What a chip shows: the last part of the path.
    public var name: String {
        let last = path.split(separator: "/").last.map(String.init) ?? path
        return last.isEmpty ? path : last
    }

    /// The line the message carries for it.
    public var line: String { ComposerLinks.prefix(for: kind) + path }
}

public enum ComposerLinks {
    /// How a linked folder is written at the end of a message, before its absolute path (`ChatFolders` reads the same
    /// lines; the text lives here so the iPhone app, which has no folder chips, still parses them).
    public static let folderPrefix = "Attached folder: "
    /// How a linked file is written at the end of a message, before its absolute path.
    public static let filePrefix = "Attached file: "
    /// How a kept picture is written in a recalled prompt, before its absolute path.
    public static let imagePrefix = "Attached image: "

    public static func prefix(for kind: ComposerLink.Kind) -> String {
        switch kind {
        case .folder: folderPrefix
        case .file: filePrefix
        case .image: imagePrefix
        }
    }

    /// The link a line names, or nil when it isn't one ("Attached folder: /path", "Attached file: /path" or
    /// "Attached image: /path", the path absolute; spaces around it don't count).
    public static func parse(line: some StringProtocol) -> ComposerLink? {
        for kind in [ComposerLink.Kind.folder, .file, .image] {
            let prefix = prefix(for: kind)
            guard line.hasPrefix(prefix) else { continue }
            let path = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return path.hasPrefix("/") ? ComposerLink(kind: kind, path: path) : nil
        }
        return nil
    }

    /// Every link a message's lines name, in order, wherever they are in it.
    public static func links(in text: String) -> [ComposerLink] {
        lines(of: text).compactMap { parse(line: $0) }
    }

    /// The message as sent: what was typed (trailing whitespace trimmed), then a blank line and a line per link. A
    /// link whose line the text already carries (a recalled prompt sent again with its chip) isn't written twice,
    /// and a text that already ends with link lines gets the new ones right under them.
    public static func compose(_ text: String, links: [ComposerLink]) -> String {
        let body = trimmingTrailingWhitespace(Substring(text))
        var present = Set(Self.links(in: body))
        let lines = links.filter { !$0.path.isEmpty && present.insert($0).inserted }.map(\.line)
        guard !lines.isEmpty else { return body }
        let block = lines.joined(separator: "\n")
        if body.isEmpty { return block }
        let endsWithLinks = Self.lines(of: body).last.map { parse(line: $0) != nil } ?? false
        return body + (endsWithLinks ? "\n" : "\n\n") + block
    }

    /// A message taken apart for showing: the words above the block of link lines at its end, and the links that
    /// block names, in order. Lines that name links in the middle of the text stay part of the words. Composing the
    /// two again gives the message back (`compose(split(t).body, links: split(t).links) == t` for a sent message).
    public static func split(_ text: String) -> (body: String, links: [ComposerLink]) {
        let all = lines(of: text)
        var end = all.endIndex
        // Blank lines after the block (a hand-edited message) don't end it.
        while end > all.startIndex, all[end - 1].allSatisfy(\.isWhitespace) { end -= 1 }
        var start = end
        while start > all.startIndex, parse(line: all[start - 1]) != nil { start -= 1 }
        guard start < end else { return (text, []) }
        let links = all[start..<end].compactMap { parse(line: $0) }
        let body = trimmingTrailingWhitespace(text[..<all[start].startIndex])
        return (body, links)
    }

    /// A draft saved with its chips written out (`compose`), taken back into a box that still holds those chips: the
    /// lines the chips stand for come off, so nothing shows twice. A box without them (the app was quit) keeps every
    /// line, and the paths stay in the text, where they can be read and edited.
    public static func restore(_ saved: String, chips: [ComposerLink]) -> String {
        guard !chips.isEmpty else { return saved }
        let (body, links) = split(saved)
        guard !links.isEmpty else { return saved }
        let held = Set(chips)
        return compose(body, links: links.filter { !held.contains($0) })
    }

    /// Whether `text` may name any link at all: a quick look before reading it line by line (every line starts
    /// "Attached ").
    public static func mayName(_ text: String) -> Bool {
        text.contains("Attached ")
    }

    /// The pictures and files a text names by path, anywhere in it, each once and in order — what the composer shows
    /// as cards while a recalled prompt is in the box. Folder lines aren't included (a folder joins a chat only from
    /// a chip).
    public static func referenced(in text: String) -> [ComposerLink] {
        guard mayName(text) else { return [] }
        var seen = Set<ComposerLink>()
        return links(in: text).filter { $0.kind != .folder && seen.insert($0).inserted }
    }

    /// A prompt as it comes back into the box (⌃↑, Prompt History ▸ Reuse, a returned message): its words, then a
    /// line for every picture and file it carried that is kept on disk ("Attached image: /…", "Attached file: /…").
    /// A line the text already has isn't written twice, so a prompt that was sent with its lines comes back the same.
    /// A picture named by a line outside the store (a path typed or pasted into the prompt) travels as a kept copy,
    /// so the message carries both; that copy isn't written out again either.
    public static func recallText(_ text: String, attachments: [AttachmentReference]) -> String {
        let named = links(in: text)
        let links = attachments.compactMap { file -> ComposerLink? in
            guard let path = file.path, path.hasPrefix("/"), !named.contains(where: { covers($0, file) }) else {
                return nil
            }
            return file.isImage ? .image(path) : .file(path)
        }
        return links.isEmpty ? text : compose(text, links: links)
    }

    /// Whether `file`, kept with a message, is what `link` names: the same path, or — for a picture line whose path is
    /// outside the store — the copy sending it made (kept under the file's own name, or the name with ".png" when it
    /// was re-encoded). A line that names a kept file ("…/0123456789abcdef-shot.png") matches by path only, so two
    /// pictures that only share a name stay two.
    public static func covers(_ link: ComposerLink, _ file: AttachmentReference) -> Bool {
        guard let path = file.path else { return false }
        if path == link.path { return true }
        guard link.kind == .image, file.isImage else { return false }
        let own = (link.path as NSString).lastPathComponent
        guard AttachmentStore.attachedName(ofKeptFile: link.path) == own else { return false }
        let names = [own, (own as NSString).deletingPathExtension + ".png"]
        guard names.contains(file.name) else { return false }
        // And it is the store's copy: a content prefix, then that name as the store writes it.
        let kept = (path as NSString).lastPathComponent
        return kept != AttachmentStore.attachedName(ofKeptFile: path)
            && AttachmentStore.attachedName(ofKeptFile: path) == AttachmentStore.keptName(file.name)
    }

    /// `text` without the lines that name `link` (a card's × in the composer). When what's left ends in blank lines
    /// only because the line went, they go too.
    public static func removing(_ link: ComposerLink, from text: String) -> String {
        let all = lines(of: text)
        var out = ""
        var keptAny = false
        var removed = false
        var removedAtEnd = false
        for (index, line) in all.enumerated() {
            if parse(line: line) == link {
                removed = true
                removedAtEnd = all[(index + 1)...].allSatisfy { $0.allSatisfy(\.isWhitespace) || parse(line: $0) == link }
                continue
            }
            // The break before this line, as the text had it ("\n" or a pasted "\r\n").
            if keptAny { out += text[all[index - 1].endIndex..<line.startIndex] }
            out += line
            keptAny = true
        }
        guard removed else { return text }
        return removedAtEnd ? trimmingTrailingWhitespace(Substring(out)) : out
    }

    /// The lines of a text as slices of it. (`Character.isNewline` keeps a pasted "\r\n" as one break, so the
    /// slices' positions are the text's own and the words above a block come back exactly as they were.)
    static func lines(of text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    static func trimmingTrailingWhitespace(_ text: Substring) -> String {
        var trimmed = text
        while let last = trimmed.last, last.isWhitespace { trimmed = trimmed.dropLast() }
        return String(trimmed)
    }
}

// MARK: - What a paste into the composer is

/// What ⌘V, the right-click Paste or a drop into the composer brings: files (Finder's copy, a drag from Finder), a
/// picture (a screenshot, Preview's Copy, a browser's Copy Image), or text. Decided from the pasteboard's type
/// identifiers and its plain text, so the rule is the same on every platform and can be tested.
public enum ComposerPaste: Equatable, Sendable {
    case files
    case image
    case text

    /// The type identifiers that mean a file on disk.
    public static let fileTypes: Set<String> = ["public.file-url", "NSFilenamesPboardType"]

    /// The type identifiers that mean picture data.
    public static let imageTypes: Set<String> = [
        "public.png", "public.tiff", "public.jpeg", "public.heic", "public.heif", "com.compuserve.gif",
        "org.webmproject.webp", "com.microsoft.bmp", "NeXT TIFF v4.0 pasteboard type", "Apple PNG pasteboard type",
    ]

    /// Files win (Finder puts the file's name beside it as text, which isn't what was meant). A picture wins over
    /// text only when the text is nothing more than an address — a browser's Copy Image puts the picture's URL beside
    /// it — because a spreadsheet or a word processor puts a picture of the cells beside the words, and the words are
    /// what was meant.
    public static func choice(types: [String], string: String?) -> ComposerPaste {
        if types.contains(where: fileTypes.contains) { return .files }
        guard types.contains(where: imageTypes.contains) else { return .text }
        let words = (string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if words.isEmpty || isAddress(words) { return .image }
        return .text
    }

    /// One web, file or data address and nothing else.
    static func isAddress(_ text: String) -> Bool {
        guard !text.contains(where: { $0.isWhitespace }), let url = URL(string: text),
              let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "file", "data"].contains(scheme)
    }
}

// MARK: - The pictures and files a sent message carried

public enum SentAttachments {
    /// Which of a chat's user messages carried which kept attachments, for a chat opened again: its transcript keeps
    /// only text, the prompt history keeps what each prompt carried (`PromptHistoryRecord.attachmentFiles`). Both are
    /// in the order they were sent, so each record goes to the first message after the previous match with the same
    /// text; a record no message matches (the transcript was compacted away, or it was never shown) is skipped.
    /// Returns attachments by index into `messages`.
    public static func match(messages: [String],
                             records: [(text: String, files: [AttachmentReference])]) -> [Int: [AttachmentReference]] {
        var out: [Int: [AttachmentReference]] = [:]
        var cursor = messages.startIndex
        for record in records where !record.files.isEmpty {
            guard let index = messages[cursor...].firstIndex(of: record.text) else { continue }
            out[index] = record.files
            cursor = index + 1
        }
        return out
    }
}

extension AttachmentStore {
    /// The name a kept file was attached under, read off its path: the file name without the content prefix the store
    /// puts in front ("…/attachments/0123456789abcdef-shot.png" → "shot.png"). Any other file keeps its own name. A
    /// picture sent again from its "Attached image:" line goes under this name, so it is kept at the same path.
    public static func attachedName(ofKeptFile path: String) -> String {
        let file = (path as NSString).lastPathComponent
        let hex = file.prefix(16)
        guard file.count > 17, hex.allSatisfy(\.isHexDigit), file.dropFirst(16).first == "-" else { return file }
        return String(file.dropFirst(17))
    }
}
