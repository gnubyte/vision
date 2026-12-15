import Foundation

/// One file a tool call created, changed or deleted, with how many lines it added and removed when that can be
/// told from the call. Kept on the tool's row in the chat's log, so the changed-files panel survives a relaunch.
public struct FileEdit: Codable, Hashable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case created, modified, deleted

        public var label: String {
            switch self {
            case .created: "Created"
            case .modified: "Edited"
            case .deleted: "Deleted"
            }
        }
    }

    /// Absolute when the tool or the chat's folder made that possible; otherwise as the call gave it.
    public var path: String
    public var operation: Operation
    /// Lines added and removed; nil when the call doesn't say (a command, a whole file written over another).
    public var added: Int?
    public var removed: Int?

    public init(path: String, operation: Operation, added: Int? = nil, removed: Int? = nil) {
        self.path = path
        self.operation = operation
        self.added = added
        self.removed = removed
    }
}

/// A `FileEdit` placed in the chat: which prompt's turn made it, and when.
public struct FileEditRecord: Hashable, Sendable {
    public var edit: FileEdit
    /// The transcript entry of the user prompt whose turn made the edit (nil before the first prompt).
    public var promptID: String?
    public var at: Date

    public init(edit: FileEdit, promptID: String?, at: Date) {
        self.edit = edit
        self.promptID = promptID
        self.at = at
    }
}

/// One row of the changed-files panel: a file and everything done to it in the chosen span.
public struct ChangedFile: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    /// What the span did to it overall: created (and maybe edited since), edited, or deleted.
    public var operation: FileEdit.Operation
    /// Sums over the edits that knew their counts; nil when none did.
    public var added: Int?
    public var removed: Int?
    /// How many tool calls touched it.
    public var touches: Int
    public var lastAt: Date
}

/// Working out which files a chat's tool calls touched, from the calls themselves.
///
/// `write_file` and `edit` say exactly which file and whether it was new (their `FileChange`s); their arguments give
/// the line counts. An `apply_patch` call (a plugin's) is read from its patch. A shell command is read for the
/// common ways a command changes files — `rm`, `git rm`, `mv`, `cp`, `touch`, `sed -i`, `tee` and `>`/`>>`
/// redirections — which catches most of what an agent does with a shell, but not what a script it runs does.
public enum FileEdits {
    /// The tools whose arguments this reads.
    public static let toolNames: Set<String> = ["write_file", "edit", "apply_patch", "run_shell_command"]

    // MARK: From a finished call

    /// The files a finished call touched. `changes` are the `FileChange`s the tool reported; `output` its result
    /// (for an edit's occurrence count); `base` the folder relative paths are resolved against.
    public static func edits(tool: String, arguments: JSONString?, output: String, changes: [FileChange],
                             base: String?) -> [FileEdit] {
        var out: [FileEdit] = []
        switch tool {
        case "write_file":
            let content = arguments.flatMap { JSONArgs.string($0, "content") }
            for change in changes {
                let lines = content.map(lineCount)
                out.append(FileEdit(path: change.url.path, operation: operation(change.kind), added: lines,
                                    removed: change.kind == .created ? 0 : nil))
            }
        case "edit":
            let old = arguments.flatMap { JSONArgs.string($0, "old_string") } ?? ""
            let new = arguments.flatMap { JSONArgs.string($0, "new_string") } ?? ""
            let counts = lineDelta(old: old, new: new)
            let times = max(1, occurrences(in: output))
            for change in changes {
                out.append(FileEdit(path: change.url.path, operation: operation(change.kind),
                                    added: counts.added * times, removed: counts.removed * times))
            }
        case "apply_patch":
            if let patch = arguments.flatMap({ JSONArgs.string($0, "input") ?? JSONArgs.string($0, "patch") }) {
                out = patchEdits(patch, base: base)
            }
        case "run_shell_command":
            if let command = arguments.flatMap({ JSONArgs.string($0, "command") }) {
                out = shellEdits(command, base: base)
            }
        default:
            break
        }
        // Anything else a tool reported (a plugin's own file tools) counts too, without line counts.
        for change in changes where !out.contains(where: { $0.path == change.url.path }) {
            out.append(FileEdit(path: change.url.path, operation: operation(change.kind)))
        }
        return out
    }

    /// For a tool row stored before edits were kept: what its name and preview (the path, or the command) still
    /// tell. No line counts, and a written file reads as edited (whether it was new isn't known).
    public static func fallback(tool: String, preview: String, base: String?) -> [FileEdit] {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != tool else { return [] }
        switch tool {
        case "write_file", "edit": return [FileEdit(path: resolve(trimmed, base: base), operation: .modified)]
        case "run_shell_command": return shellEdits(trimmed, base: base).map {
            FileEdit(path: $0.path, operation: $0.operation)
        }
        default: return []
        }
    }

    private static func operation(_ kind: FileChange.Kind) -> FileEdit.Operation {
        switch kind {
        case .created: .created
        case .modified: .modified
        case .deleted: .deleted
        }
    }

    // MARK: Lines

    /// Lines in `text`; a final line break doesn't start another line.
    public static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var lines = text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        if text.last != "\n" { lines += 1 }
        return lines
    }

    /// Lines added and removed going from `old` to `new`: a line diff, so lines the two blocks share aren't counted.
    /// Blocks too big to diff cheaply count every line on each side. (It runs on the main thread as a tool finishes:
    /// the diff's cost grows with lines × differences, so the cap stays small.)
    public static func lineDelta(old: String, new: String) -> (added: Int, removed: Int) {
        let before = lines(old), after = lines(new)
        guard before.count + after.count <= 600 else { return (after.count, before.count) }
        var added = 0, removed = 0
        for change in after.difference(from: before) {
            switch change {
            case .insert: added += 1
            case .remove: removed += 1
            }
        }
        return (added, removed)
    }

    private static func lines(_ text: String) -> [Substring] {
        guard !text.isEmpty else { return [] }
        var parts = text.split(separator: "\n", omittingEmptySubsequences: false)
        if text.hasSuffix("\n") { parts.removeLast() }
        return parts
    }

    /// "replaced 3 occurrences" in an edit's result.
    private static func occurrences(in output: String) -> Int {
        guard let range = output.range(of: #"replaced (\d+) occurrence"#, options: .regularExpression) else { return 1 }
        return Int(output[range].split(separator: " ")[1]) ?? 1
    }

    // MARK: Patches

    /// The files an `*** Begin Patch` style patch adds, updates, deletes or moves.
    public static func patchEdits(_ patch: String, base: String?) -> [FileEdit] {
        var out: [FileEdit] = []
        var current: Int?
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if let path = value(line, after: "*** Add File: ") {
                out.append(FileEdit(path: resolve(path, base: base), operation: .created, added: 0, removed: 0))
                current = out.count - 1
            } else if let path = value(line, after: "*** Update File: ") {
                out.append(FileEdit(path: resolve(path, base: base), operation: .modified, added: 0, removed: 0))
                current = out.count - 1
            } else if let path = value(line, after: "*** Delete File: ") {
                out.append(FileEdit(path: resolve(path, base: base), operation: .deleted))
                current = nil
            } else if let path = value(line, after: "*** Move to: "), let index = current {
                // The old name goes; the new one carries the changes.
                let moved = out[index]
                out[index] = FileEdit(path: moved.path, operation: .deleted)
                out.append(FileEdit(path: resolve(path, base: base), operation: .created,
                                    added: moved.added, removed: moved.removed))
                current = out.count - 1
            } else if line.hasPrefix("***") {
                current = nil
            } else if let index = current {
                if line.hasPrefix("+") { out[index].added = (out[index].added ?? 0) + 1 }
                if line.hasPrefix("-") { out[index].removed = (out[index].removed ?? 0) + 1 }
            }
        }
        return out
    }

    private static func value(_ line: Substring, after prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        let rest = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    // MARK: Shell commands

    /// The files a shell command evidently changes. Paths with globs or variables are skipped (what they name
    /// isn't known without running the shell), and so is `/dev/null`.
    public static func shellEdits(_ command: String, base: String?) -> [FileEdit] {
        var out: [FileEdit] = []
        var folder = base
        func add(_ raw: String, _ op: FileEdit.Operation) {
            guard isPlainPath(raw) else { return }
            let path = resolve(raw, base: folder)
            out.removeAll { $0.path == path }
            out.append(FileEdit(path: path, operation: op))
        }
        for segment in ShellWords.segments(command) {
            var words = segment
            // Redirections first: `cmd > file`, `cmd >> file` (not `2>&1`, not into a descriptor).
            var index = 0
            while index < words.count {
                let word = words[index]
                if word.isOperator, word.text == ">" || word.text == ">>" || word.text == "&>" {
                    if index + 1 < words.count, !words[index + 1].isOperator {
                        add(words[index + 1].text, .modified)
                        words.removeSubrange(index...(index + 1))
                        continue
                    }
                }
                if word.isOperator, word.text.hasSuffix(">") || word.text == "<" {
                    // `2> log` writes a log, not the command's output file; `< in` only reads.
                    words.removeSubrange(index...min(index + 1, words.count - 1))
                    continue
                }
                index += 1
            }
            var args = words.filter { !$0.isOperator }.map(\.text)
            // `sudo`, `env X=1`, `command` in front don't change what runs.
            while let first = args.first, ["sudo", "command", "env", "nohup", "time"].contains(first) || first.contains("=") && !first.hasPrefix("-") {
                args.removeFirst()
            }
            guard let program = args.first else { continue }
            let rest = Array(args.dropFirst())
            let operands = rest.filter { !$0.hasPrefix("-") }
            let flags = rest.filter { $0.hasPrefix("-") }
            switch program {
            case "cd":
                if let target = operands.first, isPlainPath(target) { folder = resolve(target, base: folder) }
            case "rm", "unlink":
                operands.forEach { add($0, .deleted) }
            case "git":
                let paths = Array(rest.dropFirst().filter { !$0.hasPrefix("-") })
                if rest.first == "rm" { paths.forEach { add($0, .deleted) } }
                if rest.first == "mv", paths.count == 2 {
                    add(paths[0], .deleted)
                    add(paths[1], .created)
                }
            case "mv":
                if operands.count == 2 {
                    add(operands[0], .deleted)
                    add(operands[1], .created)
                }
            case "cp":
                // A folder copied whole (`-r`, `-R`, `-a`) names no single file.
                let recursive = flags.contains { flag in
                    flag.hasPrefix("--") ? flag == "--recursive" || flag == "--archive"
                        : flag.contains("r") || flag.contains("R") || flag.contains("a")
                }
                if operands.count == 2, !recursive { add(operands[1], .created) }
            case "touch":
                operands.forEach { add($0, .created) }
            case "tee":
                operands.forEach { add($0, .modified) }
            case "sed":
                // In place only: `sed -i '' 's/a/b/' file`, `sed -i.bak …`, `sed --in-place …`.
                if flags.contains(where: { $0.hasPrefix("-i") || $0.hasPrefix("--in-place") }),
                   operands.count >= 2, let target = operands.last {
                    add(target, .modified)
                }
            case "perl":
                // `perl -pi -e '…' file`: the script follows -e, the file comes last.
                if flags.contains(where: { !$0.hasPrefix("--") && $0.contains("i") }),
                   operands.count >= 2, let target = operands.last {
                    add(target, .modified)
                }
            default:
                break
            }
        }
        return out
    }

    private static func isPlainPath(_ text: String) -> Bool {
        guard !text.isEmpty, text != "/dev/null", !text.hasPrefix("/dev/") else { return false }
        return !text.contains(where: { "*?[]$`{}".contains($0) })
    }

    /// `path` made absolute against `base` (a leading `~` is the home folder), standardized.
    public static func resolve(_ path: String, base: String?) -> String {
        var path = path
        if path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst() }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL.path }
        guard let base, !base.isEmpty else { return path }
        return URL(fileURLWithPath: base).appendingPathComponent(path).standardizedFileURL.path
    }

    /// `path` as the panel shows it: relative to `root` when it's inside it, otherwise with `~` for the home folder.
    public static func displayPath(_ path: String, root: String?) -> String {
        if let root, !root.isEmpty {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        }
        let home = NSHomeDirectory()
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    // MARK: The panel's rows

    /// One row per file, the most recently touched first. `promptID` limits it to that prompt's turn; nil takes the
    /// whole chat.
    public static func summarize(_ records: [FileEditRecord], promptID: String?) -> [ChangedFile] {
        var rows: [String: ChangedFile] = [:]
        for record in records where promptID == nil || record.promptID == promptID {
            let edit = record.edit
            guard var row = rows[edit.path] else {
                rows[edit.path] = ChangedFile(path: edit.path, operation: edit.operation, added: edit.added,
                                              removed: edit.removed, touches: 1, lastAt: record.at)
                continue
            }
            row.operation = merged(row.operation, then: edit.operation)
            if let added = edit.added { row.added = (row.added ?? 0) + added }
            if let removed = edit.removed { row.removed = (row.removed ?? 0) + removed }
            row.touches += 1
            row.lastAt = max(row.lastAt, record.at)
            rows[edit.path] = row
        }
        return rows.values.sorted { $0.lastAt != $1.lastAt ? $0.lastAt > $1.lastAt : $0.path < $1.path }
    }

    /// What a file amounts to after `first` and then `next`.
    static func merged(_ first: FileEdit.Operation, then next: FileEdit.Operation) -> FileEdit.Operation {
        switch (first, next) {
        case (_, .deleted): .deleted
        case (.created, _): .created          // new in this span, edited since
        case (.deleted, _): .modified         // deleted and written again: replaced
        case (.modified, _): .modified
        }
    }
}

/// Just enough shell parsing to read a command line's words: quotes, backslashes, and the operators that separate
/// commands (`&&`, `||`, `;`, `|`, newlines) or redirect them (`>`, `>>`, `2>`, `&>`, `<`).
enum ShellWords {
    struct Word: Equatable {
        var text: String
        var isOperator: Bool
    }

    /// The command line split into simple commands, each a list of words (redirections kept as operator words).
    static func segments(_ line: String) -> [[Word]] {
        var segments: [[Word]] = []
        var words: [Word] = []
        var current = ""
        var inWord = false
        var chars = Array(line)[...]
        func endWord() {
            if inWord { words.append(Word(text: current, isOperator: false)) }
            current = ""
            inWord = false
        }
        func endSegment() {
            endWord()
            if !words.isEmpty { segments.append(words) }
            words = []
        }
        // Here-documents opened on the current line (`cat > f <<'EOF'`): their bodies start on the next line and
        // are data, not commands — a body line reading "rm old notes" or "cd there" must not count.
        var heredocs: [(delimiter: String, stripTabs: Bool)] = []
        func skipHeredocBodies() {
            for doc in heredocs {
                while !chars.isEmpty {
                    var line = ""
                    while let next = chars.popFirst(), next != "\n" { line.append(next) }
                    let compared = doc.stripTabs ? String(line.drop(while: { $0 == "\t" })) : line
                    if compared == doc.delimiter { break }
                }
            }
            heredocs = []
        }
        while let c = chars.popFirst() {
            switch c {
            case "#" where !inWord:
                // A comment runs to the end of the line.
                while let next = chars.first, next != "\n" { chars.removeFirst() }
            case "<" where chars.first == "<":
                chars.removeFirst()
                endWord()
                if chars.first == "<" {
                    // `<<< word`: a here-string, read like an input redirection.
                    chars.removeFirst()
                    words.append(Word(text: "<", isOperator: true))
                    continue
                }
                let stripTabs = chars.first == "-"
                if stripTabs { chars.removeFirst() }
                while let next = chars.first, next == " " || next == "\t" { chars.removeFirst() }
                // The delimiter word, quotes removed (quoting it only turns off expansion in the body).
                var delimiter = ""
                while let next = chars.first, !" \t\n;&|<>".contains(next) {
                    chars.removeFirst()
                    if next == "'" || next == "\"" {
                        while let quoted = chars.popFirst(), quoted != next { delimiter.append(quoted) }
                    } else if next == "\\", let escaped = chars.popFirst() {
                        delimiter.append(escaped)
                    } else {
                        delimiter.append(next)
                    }
                }
                if !delimiter.isEmpty { heredocs.append((delimiter, stripTabs)) }
                words.append(Word(text: "<<", isOperator: true))
            case "\n" where !heredocs.isEmpty:
                endSegment()
                skipHeredocBodies()
            case "'":
                inWord = true
                while let next = chars.popFirst(), next != "'" { current.append(next) }
            case "\"":
                inWord = true
                while let next = chars.popFirst(), next != "\"" {
                    if next == "\\", let escaped = chars.popFirst() { current.append(escaped) } else { current.append(next) }
                }
            case "\\":
                inWord = true
                if let escaped = chars.popFirst(), escaped != "\n" { current.append(escaped) }
            case " ", "\t":
                endWord()
            case "\n", ";":
                endSegment()
            case "&":
                if chars.first == "&" { chars.removeFirst(); endSegment() }
                else if chars.first == ">" {
                    chars.removeFirst()
                    endWord()
                    words.append(Word(text: "&>", isOperator: true))
                } else { endSegment() }   // a background job
            case "|":
                if chars.first == "|" { chars.removeFirst() }
                endSegment()
            case ">", "<":
                // A descriptor number right before it belongs to the operator (`2>`).
                var op = String(c)
                if c == ">", inWord, current.allSatisfy(\.isNumber), !current.isEmpty {
                    op = current + op
                    current = ""
                    inWord = false
                } else {
                    endWord()
                }
                if chars.first == ">" { chars.removeFirst(); op += ">" }
                if chars.first == "&" {
                    // `>&2`: into a descriptor, no file.
                    chars.removeFirst()
                    op += "&"
                    while let d = chars.first, d.isNumber || d == "-" { chars.removeFirst(); op.append(d) }
                }
                words.append(Word(text: op, isOperator: true))
            default:
                inWord = true
                current.append(c)
            }
        }
        endSegment()
        return segments
    }
}
