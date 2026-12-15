import Foundation

// MARK: - A worktree for every new code chat
//
// With "Use worktree" on for a project, each new code chat works in its own
// worktree and branch, the way Claude Code does it: nothing is asked up front.
// The worktree is made when the chat's first message is sent, and its branch is
// named after that message (`vision/fix-login-bug`), so parallel chats never
// share a checkout. The rules for when that happens, and the names, are here,
// apart from git and the UI, so they can be tested on their own.

public enum AutoWorktree {
    /// The prefix of branches made this way. The manual "New Chat in a Worktree…"
    /// keeps its own (`dsh/`), so the two are easy to tell apart in `git branch`.
    public static let branchPrefix = "vision"

    /// Words that open a prompt without saying what it's about.
    static let fillerWords: Set<String> = [
        "please", "pls", "can", "could", "would", "will", "you", "hey", "hi", "hello", "ok", "okay",
        "so", "i", "we", "id", "need", "want", "wanna", "like", "to", "lets", "let", "us", "go", "ahead",
        "and", "the", "a", "an",
    ]
    static let articles: Set<String> = ["the", "a", "an"]

    /// The most words, and characters, a branch name takes from the prompt.
    static let maxWords = 5
    static let maxLength = 32

    /// The branch-name part of a prompt: its first line, without the filler it
    /// opens with, as a few lowercase ASCII words joined by dashes.
    /// "Please fix the login bug on Safari" → `fix-login-bug-on-safari`.
    public static func slug(fromPrompt prompt: String) -> String {
        let firstLine = prompt.split(whereSeparator: \.isNewline)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(String.init) ?? ""
        // Words of ASCII letters and digits. An apostrophe joins its word ("let's" → "lets").
        var words: [String] = []
        var current = ""
        // Accents fold first, so "Réparer le menu" names `reparer-le-menu` rather than `r-parer-le-menu`.
        let folded = firstLine.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        for scalar in folded.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if scalar == "'" || scalar == "\u{2019}" {
                continue
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }

        // Filler goes from the front only ("fix what you broke" keeps its "you"); articles go everywhere.
        let meaningful = words.drop { fillerWords.contains($0) }
            .filter { !articles.contains($0) }
        var name = ""
        for word in meaningful.prefix(maxWords) {
            let candidate = name.isEmpty ? word : name + "-" + word
            if candidate.count > maxLength {
                // One very long first word still names the branch, cut short.
                if name.isEmpty { name = String(word.prefix(maxLength)) }
                break
            }
            name = candidate
        }
        return name.isEmpty ? "chat" : name
    }

    /// `name`, or `name-2`, `name-3`… — the first that `isTaken` doesn't claim.
    public static func uniqueName(_ name: String, isTaken: (String) -> Bool) -> String {
        guard isTaken(name) else { return name }
        var attempt = 2
        while isTaken("\(name)-\(attempt)") { attempt += 1 }
        return "\(name)-\(attempt)"
    }

    /// What a chat is like when a message is about to be sent, as far as
    /// making it a worktree goes.
    public struct ChatFacts: Equatable, Sendable {
        /// A code-mode chat (not a conversation in chat mode).
        public var isCodeChat: Bool
        /// An Agent mode thread.
        public var isAgent: Bool
        /// The chat has a project folder.
        public var hasProject: Bool
        /// The chat already works in a worktree.
        public var inWorktree: Bool
        /// The chat already has messages: it began in the checkout it is in.
        public var hasMessages: Bool
        /// The user said to send this chat's messages in the main checkout after all.
        public var optedOut: Bool

        public init(isCodeChat: Bool, isAgent: Bool = false, hasProject: Bool, inWorktree: Bool = false,
                    hasMessages: Bool = false, optedOut: Bool = false) {
            self.isCodeChat = isCodeChat
            self.isAgent = isAgent
            self.hasProject = hasProject
            self.inWorktree = inWorktree
            self.hasMessages = hasMessages
            self.optedOut = optedOut
        }
    }

    /// True when this message should first move the chat into a fresh worktree:
    /// the project uses worktrees, and this is the first message of a code chat
    /// that isn't in one yet. A chat that already began in the main checkout
    /// stays there; moving it mid-conversation would leave its work behind.
    public static func shouldCreate(projectUsesWorktrees: Bool, chat: ChatFacts) -> Bool {
        projectUsesWorktrees
            && chat.isCodeChat
            && !chat.isAgent
            && chat.hasProject
            && !chat.inWorktree
            && !chat.hasMessages
            && !chat.optedOut
    }
}
