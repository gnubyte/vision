import Foundation

/// A run of tool calls said the way a person would say it: "Ran 2 commands, edited 3 files, 1 failed".
///
/// The chat folds every run of finished calls into one quiet line with this sentence on it, so a long agent run
/// reads as its prose with a few gray lines between, not as a wall of cards.
public enum ToolRunSummary {
    /// The most kinds of work named before the rest become "and N more".
    static let maxPhrases = 3

    /// `calls`: each call's tool name, its preview (the path or command it worked on) and whether it worked.
    public static func sentence(_ calls: [(name: String, preview: String, ok: Bool)]) -> String {
        guard !calls.isEmpty else { return "" }
        var order: [Kind] = []
        var counts: [Kind: Int] = [:]
        var targets: [Kind: Set<String>] = [:]
        for call in calls {
            let kind = Kind(call.name)
            if counts[kind] == nil { order.append(kind) }
            counts[kind, default: 0] += 1
            if !call.preview.isEmpty { targets[kind, default: []].insert(call.preview) }
        }
        var phrases = order.prefix(maxPhrases).map { kind -> String in
            // File work counts the files (reading one file three times is "read a file"); the rest count the calls.
            let n = kind.countsTargets ? max(1, targets[kind]?.count ?? counts[kind]!) : counts[kind]!
            return kind.phrase(n)
        }
        let others = order.dropFirst(maxPhrases).reduce(0) { $0 + counts[$1]! }
        if others > 0 { phrases.append("\(others) more") }
        let failed = calls.filter { !$0.ok }.count
        if failed > 0 { phrases.append("\(failed) failed") }
        let joined = phrases.joined(separator: ", ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    /// What a call did, for counting.
    enum Kind: Hashable {
        case command, read, write, edit, search, list, fetch, todo, subagent, browser, screen, process, skill
        case other(String)

        init(_ name: String) {
            switch name {
            case "run_shell_command": self = .command
            case "read_file", "read_many_files": self = .read
            case "write_file": self = .write
            case "edit": self = .edit
            case "grep", "glob": self = .search
            case "list_directory": self = .list
            case "web_fetch": self = .fetch
            case "todo_write": self = .todo
            case "agent", "delegate": self = .subagent
            case "use_skill": self = .skill
            case "screenshot", "list_windows", "screen_watch", "record_video", "ui_tree", "mouse", "keyboard", "focus_app":
                self = .screen
            default:
                if name.hasPrefix("browser_") { self = .browser }
                else if name.hasPrefix("process_") || name == "inspect_process" { self = .process }
                else { self = .other(name) }
            }
        }

        var countsTargets: Bool {
            switch self {
            case .read, .write, .edit: true
            default: false
            }
        }

        func phrase(_ n: Int) -> String {
            let one = n == 1
            switch self {
            case .command: return one ? "ran a command" : "ran \(n) commands"
            case .read: return one ? "read a file" : "read \(n) files"
            case .write: return one ? "wrote a file" : "wrote \(n) files"
            case .edit: return one ? "edited a file" : "edited \(n) files"
            case .search: return one ? "searched the code" : "searched \(n) times"
            case .list: return one ? "listed a folder" : "listed \(n) folders"
            case .fetch: return one ? "fetched a page" : "fetched \(n) pages"
            case .todo: return "updated the to-do list"
            case .subagent: return one ? "started a subagent" : "started \(n) subagents"
            case .browser: return one ? "used the browser" : "used the browser \(n) times"
            case .screen: return one ? "used the screen" : "used the screen \(n) times"
            case .process: return one ? "managed a process" : "managed processes \(n) times"
            case .skill: return one ? "used a skill" : "used \(n) skills"
            case .other(let name):
                let words = name.replacingOccurrences(of: "_", with: " ")
                return one ? "used \(words)" : "used \(words) \(n) times"
            }
        }
    }
}
