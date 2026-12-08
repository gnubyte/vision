import Foundation

// MARK: - Folders a chat works in besides its own
//
// The composer's "Add Folder…" puts a chip in the box; nothing goes into the text. On send, each chip becomes a line at
// the end of the message — "Attached folder: /Users/pat/code/api" — so the model, the transcript and ⌃↑ recall all read
// the same words, and the folder joins the chat's folders for the rest of the chat: the permission policy treats it like
// the project (`PermissionPolicy.additionalRoots`), the Environment block names it, and the list is kept with the chat.
// A line typed or pasted into the text names a folder but adds nothing: only a chip widens what the agent may change
// without asking. Vision for Windows writes the same line.

public enum ChatFolders {
    /// How a folder is written at the end of a message, before its absolute path.
    public static let linePrefix = "Attached folder: "

    /// The line for one folder.
    public static func line(_ folder: String) -> String { linePrefix + folder }

    /// The message as sent: what was typed, then a blank line and a line per folder. A folder whose line the text
    /// already carries (a recalled prompt sent again with its chip) isn't written twice, and a text that already ends
    /// with folder lines gets the new ones right under them.
    public static func compose(_ text: String, folders: [String]) -> String {
        var trimmed = Substring(text)
        while let last = trimmed.last, last.isWhitespace { trimmed = trimmed.dropLast() }
        let body = String(trimmed)
        var present = Set(named(in: body))
        let lines = folders.filter { !$0.isEmpty && present.insert($0).inserted }.map(line)
        guard !lines.isEmpty else { return body }
        let block = lines.joined(separator: "\n")
        if body.isEmpty { return block }
        let endsWithFolders = body.components(separatedBy: .newlines).last?.hasPrefix(linePrefix) == true
        return body + (endsWithFolders ? "\n" : "\n\n") + block
    }

    /// The folders a message's "Attached folder:" lines name, in order (absolute paths only).
    public static func named(in text: String) -> [String] {
        // `.newlines`, not a split on "\n": a pasted "\r\n" is one Character in Swift and wouldn't split.
        text.components(separatedBy: .newlines)
            .filter { $0.hasPrefix(linePrefix) }
            .map { String($0.dropFirst(linePrefix.count)).trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("/") }
    }

    /// The folder as a chat keeps it: absolute, `~` expanded, "." and ".." worked out, without a trailing slash. Only the
    /// text changes — links aren't followed, so `/private/var/…` stays as it was given.
    public static func normalize(_ folder: String, home: String = NSHomeDirectory()) -> String {
        var path = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "~" {
            path = home
        } else if path.hasPrefix("~/") {
            path = home + String(path.dropFirst())
        }
        guard path.hasPrefix("/") else { return path }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Why `folder` can't be one of a chat's folders, in a sentence — or nil when it can. The whole disk or a whole
    /// drive, the home folder (or the folder of everyone's), and the system's own folders are too wide: writing there
    /// without asking would mean writing almost anywhere. Says nothing about whether it exists.
    public static func refusal(_ folder: String, home: String = NSHomeDirectory()) -> String? {
        let full = normalize(folder, home: home)
        guard full.hasPrefix("/") else { return "\(folder) isn't a folder path." }
        let key = comparable(full)
        let parts = key.split(separator: "/")
        if parts.isEmpty { return "/ is the whole disk. Add a folder on it instead." }
        if parts[0] == "Volumes", parts.count <= 2 {
            return parts.count == 1
                ? "\(full) holds every drive. Add a folder on one instead."
                : "\(full) is a whole drive. Add a folder on it instead."
        }
        let homeKey = comparable(normalize(home, home: home))
        let homeParts = homeKey.split(separator: "/")
        if !homeParts.isEmpty {
            if key == homeKey { return "\(full) is your whole home folder. Add the folder you're working in instead." }
            if homeParts.count > 1, key == "/" + homeParts.dropLast().joined(separator: "/") {
                return "\(full) holds everyone's home folders. Add the folder you're working in instead."
            }
        }
        if systemFolders.contains(where: { contains(comparable($0), key) }) {
            return "\(full) is part of the operating system. Vision doesn't change things there without asking."
        }
        return nil
    }

    /// The chat's folders with `added` joined, in order: each one normalized and kept once; one inside the project or
    /// inside a folder already listed is covered (left out), one that holds a listed folder takes its place, and refused
    /// ones (`refusal`) never join.
    public static func merge(_ current: [String], adding added: [String], project: String?,
                             home: String = NSHomeDirectory()) -> [String] {
        let projectKey = project.flatMap { $0.isEmpty ? nil : comparable(normalize($0, home: home)) }
        var list: [String] = []
        for raw in current + added {
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  refusal(raw, home: home) == nil else { continue }
            let folder = normalize(raw, home: home)
            let key = comparable(folder)
            if let projectKey, contains(projectKey, key) { continue }
            if list.contains(where: { contains(comparable($0), key) }) { continue }
            list.removeAll { contains(key, comparable($0)) }
            list.append(folder)
        }
        return list
    }

    /// The Environment block's lines for a chat's folders (none when it has none).
    public static func environmentLines(_ folders: [String]) -> [String] {
        guard !folders.isEmpty else { return [] }
        return ["Also this chat's folders (the person added them; work in them as in your own folder, by their full paths):"]
            + folders.map { "- " + $0 }
    }

    /// Where the system's programs and settings live (not /var or /usr/local: people keep their own work there).
    static let systemFolders = ["/bin", "/boot", "/etc", "/sbin", "/usr/bin", "/usr/sbin", "/System"]

    /// The path to compare with: `/private/tmp`, `/private/var` and `/private/etc` are the same folders as `/tmp`,
    /// `/var` and `/etc` (see `PermissionPolicy.withoutPrivate`).
    static func comparable(_ path: String) -> String { PermissionPolicy.withoutPrivate(path) }

    /// `path` is `root` or inside it ("/code/app2" is not inside "/code/app").
    static func contains(_ root: String, _ path: String) -> Bool {
        root == "/" || path == root || path.hasPrefix(root + "/")
    }
}
