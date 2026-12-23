import Foundation

/// A git command that changes the working tree (or the index) as a whole: a branch switch, a stash, `reset --hard`,
/// `add -A`. Harmless when one agent works in a folder; with several, it changes the files under the others, or sweeps
/// their half-done work into a commit. Read from the text of a shell command, with just enough parsing for what agents
/// write (`cd x && git …`, `git -C dir …`, `FOO=1 git …`, several commands in a row). What can't be told is let through.
struct TreeCommand: Equatable, Sendable {
    /// How messages name it: "git reset --hard".
    var name: String
    /// The folder it runs in (absolute).
    var folder: String
    /// It can throw away changes that aren't committed.
    var isDestructive: Bool
    /// The files and folders it changes, when it names them (absolute). Empty: the whole tree.
    var paths: [String] = []

    /// What `command`, run in `base`, does to a tree, in order.
    static func read(_ command: String, in base: String) -> [TreeCommand] {
        read(command, in: base, nested: false)
    }

    private static func read(_ command: String, in base: String, nested: Bool) -> [TreeCommand] {
        var found: [TreeCommand] = []
        // Nil once it can't be told (`cd $DIR`).
        var folder: String? = base
        // The folders to go back to after "( … )".
        var outer: [String?] = []
        for segment in ShellWords.segments(command) {
            var words = withoutRedirections(segment)
            while let first = words.first, first.hasPrefix("(") {
                outer.append(folder)
                words[0] = String(first.dropFirst())
                if words[0].isEmpty { words.removeFirst() }
            }
            var closed = 0
            while closed < outer.count, let last = words.last, last.hasSuffix(")") {
                closed += 1
                words[words.count - 1] = String(last.dropLast())
                if words[words.count - 1].isEmpty { words.removeLast() }
            }
            words = withoutPrefixes(words)
            if let program = words.first.map({ ($0 as NSString).lastPathComponent }) {
                let arguments = Array(words.dropFirst())
                switch program {
                case "cd", "pushd":
                    folder = changed(folder, to: arguments.first { !$0.hasPrefix("-") || $0 == "-" })
                case "bash", "sh", "zsh", "dash":
                    // `bash -c "…"`, `bash -lc "…"`: the text is a command line of its own.
                    if !nested, let folder,
                       let flag = arguments.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.hasSuffix("c") }),
                       flag + 1 < arguments.count {
                        found += read(arguments[flag + 1], in: folder, nested: true)
                    }
                case "git":
                    if let folder, let tree = git(arguments, in: folder) { found.append(tree) }
                case "gh":
                    if let folder, arguments.count >= 2, arguments[0] == "pr", arguments[1] == "checkout" {
                        let force = arguments.contains("--force") || arguments.contains("-f")
                        found.append(TreeCommand(name: "gh pr checkout", folder: folder, isDestructive: force))
                    }
                default:
                    break
                }
            }
            for _ in 0..<closed { folder = outer.removeLast() }
        }
        return found
    }

    // MARK: Around the command

    /// The words of a simple command, without its redirections and the files those name.
    private static func withoutRedirections(_ segment: [ShellWords.Word]) -> [String] {
        var out: [String] = []
        var skipsNext = false
        for word in segment {
            if word.isOperator {
                skipsNext = word.text.hasSuffix(">") || word.text == "<"
            } else if skipsNext {
                skipsNext = false
            } else {
                out.append(word.text)
            }
        }
        return out
    }

    /// Words that come before a command without changing what it does to the tree.
    private static let prefixes: Set<String> =
        ["sudo", "command", "env", "nohup", "time", "exec", "builtin", "then", "do", "else", "if", "while", "until", "!", "{"]

    private static func withoutPrefixes(_ words: [String]) -> [String] {
        var words = words
        while let first = words.first {
            if prefixes.contains(first) {
                words.removeFirst()
                while let flag = words.first, flag.hasPrefix("-") { words.removeFirst() }
            } else if isAssignment(first) {
                words.removeFirst()
            } else {
                break
            }
        }
        return words
    }

    /// `NAME=value`
    private static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    /// Whether the shell passes `text` on as it is: no variables, no command output.
    private static func isPlain(_ text: String) -> Bool { !text.contains(where: { $0 == "$" || $0 == "`" }) }

    private static func changed(_ folder: String?, to target: String?) -> String? {
        guard let target, target != "~" else { return NSHomeDirectory() }
        guard target != "-", isPlain(target) else { return nil }
        let path = FileEdits.resolve(target, base: folder)
        return path.hasPrefix("/") ? path : nil
    }

    // MARK: git

    /// A git command's words after its name: its options, and what they are about.
    private struct Arguments {
        var flags: [String] = []
        /// The words that aren't options, before any `--`.
        var operands: [String] = []
        /// The words after `--` (nil without one).
        var paths: [String]?

        /// `letters`: the one-letter options that take a value; `long`: the long ones that take it as the next word.
        init(_ words: [String], letters: String = "", long: Set<String> = []) {
            var index = 0
            while index < words.count {
                let word = words[index]
                index += 1
                if word == "--" {
                    paths = Array(words[index...])
                    return
                }
                guard word.hasPrefix("-"), word != "-" else {
                    operands.append(word)
                    continue
                }
                if word.hasPrefix("--") {
                    flags.append(word)
                    if long.contains(word) { index += 1 }
                    continue
                }
                // `-am message` is `-a -m message`; what follows a letter that takes a value, in the same word, is it.
                var rest = word.dropFirst()
                while let letter = rest.popFirst() {
                    flags.append("-\(letter)")
                    if letters.contains(letter) {
                        if rest.isEmpty { index += 1 }
                        break
                    }
                }
            }
        }

        func has(_ options: String...) -> Bool { flags.contains { options.contains($0) } }

        /// Everything that isn't an option.
        var all: [String] { operands + (paths ?? []) }
    }

    private static func git(_ line: [String], in base: String) -> TreeCommand? {
        var folder = base
        var rest = line[...]
        while let option = rest.first, option.hasPrefix("-") {
            rest.removeFirst()
            switch option {
            case "-C":
                guard let target = rest.popFirst(), isPlain(target) else { return nil }
                folder = FileEdits.resolve(target, base: folder)
            case "-c", "--namespace":
                _ = rest.popFirst()
            default:
                // Another tree than the folder's: which one isn't worked out here.
                if option.hasPrefix("--git-dir") || option.hasPrefix("--work-tree") { return nil }
            }
        }
        guard let verb = rest.popFirst() else { return nil }
        let words = Array(rest)
        if words.contains("--help") || words.contains("-h") { return nil }

        func whole(_ detail: String = "", destructive: Bool = false) -> TreeCommand {
            TreeCommand(name: "git " + verb + (detail.isEmpty ? "" : " " + detail), folder: folder, isDestructive: destructive)
        }
        // Whether a path given to git means the whole tree: its top folder, or everything in it.
        func isEverything(_ path: String) -> Bool {
            if path == ":/" || path == "*" || path == ":/*" { return true }
            guard isPlain(path) else { return false }
            let key = ClaimPath.key(FileEdits.resolve(path, base: folder)), tree = ClaimPath.treeKey(of: folder)
            return key == tree || ClaimPath.isInside(tree, key)
        }
        // A command that throws away the changes in the paths it names.
        func discarding(_ paths: [String]) -> TreeCommand? {
            guard !paths.isEmpty else { return nil }
            if let every = paths.first(where: { isEverything($0) }) { return whole(every, destructive: true) }
            // (What a glob names isn't known without running git.)
            let named = paths.filter { path in
                isPlain(path) && !path.hasPrefix(":") && !path.contains(where: { "*?[]{}".contains($0) })
            }
            guard !named.isEmpty else { return nil }
            return TreeCommand(name: "git " + verb, folder: folder, isDestructive: true,
                               paths: named.map { FileEdits.resolve($0, base: folder) })
        }
        func exists(_ path: String) -> Bool {
            isPlain(path) && FileManager.default.fileExists(atPath: FileEdits.resolve(path, base: folder))
        }

        switch verb {
        case "checkout":
            let given = Arguments(words, letters: "bB", long: ["--orphan", "--conflict", "--pathspec-from-file"])
            let force = given.has("-f", "--force")
            let creates = given.has("-b", "-B", "--orphan", "-d", "--detach", "-t", "--track")
            if let paths = given.paths, !paths.isEmpty { return discarding(paths) }
            if creates { return whole(destructive: force) }
            guard let first = given.operands.first else { return force ? whole("--force", destructive: true) : nil }
            // `git checkout <commit> <files>`, `git checkout <file>`; else a branch.
            if given.operands.count > 1 { return discarding(Array(given.operands.dropFirst())) }
            if first != "-", given.paths == nil, isEverything(first) || exists(first) { return discarding([first]) }
            return whole(force ? "--force" : first, destructive: force)

        case "switch":
            let given = Arguments(words, letters: "cC", long: ["--orphan", "--conflict"])
            guard !words.isEmpty else { return nil }
            return whole(destructive: given.has("-f", "--force", "--discard-changes"))

        case "restore":
            let given = Arguments(words, letters: "s", long: ["--source", "--conflict", "--pathspec-from-file"])
            if given.has("-S", "--staged"), !given.has("-W", "--worktree") {
                // Only the index: what others have staged counts, the files stay.
                return given.all.contains(where: { isEverything($0) }) ? whole("--staged") : nil
            }
            return discarding(given.all)

        case "reset":
            let given = Arguments(words, long: ["--pathspec-from-file"])
            if given.has("--hard") { return whole("--hard", destructive: true) }
            if given.has("--merge") { return whole("--merge", destructive: true) }
            if given.has("--keep", "--soft", "--mixed") { return whole() }
            // Naming files only takes them out of the index.
            if !given.all.isEmpty, given.all.contains(where: { isEverything($0) }) { return whole() }
            if given.paths?.isEmpty == false || given.operands.count > 1 || given.has("-p", "--patch") { return nil }
            if let only = given.operands.first, exists(only) { return nil }
            return whole()

        case "stash":
            let action = words.first.flatMap { $0.hasPrefix("-") ? nil : $0 } ?? "push"
            switch action {
            case "push":
                let given = Arguments(words.first == "push" ? Array(words.dropFirst()) : words, letters: "m",
                                      long: ["--message", "--pathspec-from-file"])
                return given.all.isEmpty ? whole(destructive: true) : discarding(given.all)
            case "save": return whole(destructive: true)
            case "pop", "apply", "branch", "drop", "clear": return whole(action)
            default: return nil
            }

        case "clean":
            let given = Arguments(words, letters: "e", long: ["--exclude"])
            // Without -f git refuses to do anything.
            guard given.has("-f", "--force"), !given.has("-n", "--dry-run") else { return nil }
            return given.all.isEmpty ? whole(destructive: true) : discarding(given.all)

        case "rebase", "merge", "pull", "cherry-pick", "revert", "am":
            return whole()

        case "commit":
            let given = Arguments(words, letters: "mFCct",
                                  long: ["--message", "--file", "--author", "--date", "--template", "--reuse-message",
                                         "--reedit-message", "--fixup", "--squash", "--cleanup", "--trailer", "--pathspec-from-file"])
            if given.has("--dry-run") { return nil }
            if given.has("-a", "--all") { return whole("-a") }
            return given.all.contains(where: { isEverything($0) }) ? whole(".") : nil

        case "add", "stage":
            let given = Arguments(words, long: ["--chmod", "--pathspec-from-file"])
            if given.has("-n", "--dry-run") { return nil }
            if let every = given.all.first(where: { isEverything($0) }) { return whole(every) }
            guard given.all.isEmpty else { return nil }
            if given.has("-A", "--all") { return whole("-A") }
            return given.has("-u", "--update") ? whole("-u") : nil

        default:
            return nil
        }
    }
}
