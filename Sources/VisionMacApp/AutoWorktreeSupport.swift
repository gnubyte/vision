import SwiftUI
import Observation
import VisionHarnessCore

// MARK: - "Use worktree": a fresh worktree for every new code chat
//
// The choice is kept per repository (by its main checkout, so a project opened
// at one of its own worktrees shares it). With it on, a new code chat's first
// message first makes a worktree and branch named after that message
// (`AppTransport.sendInNewWorktree`), and the chat moves into it; until then the
// chat is an ordinary empty chat and the box above the composer can still turn
// it off. Nothing here blocks the main thread: git runs in the background and
// answers come back to the main actor.

/// Whether a folder is in a git repository, as far as the app has found out.
enum RepoState: Equatable {
    case unknown
    case notARepository
    /// In a repository whose main checkout is this path.
    case repository(String)
}

/// The first message of a chat, held while its worktree is made, or after
/// making one failed and the user hasn't said what to do instead.
struct PendingWorktreeSend {
    /// What the transcript shows (folder chips already composed in).
    var text: String
    /// What the model reads, when that differs (a skill invoked by name).
    var modelText: String? = nil
    var attachments: [MessageAttachment]
    /// What the user typed, which names the branch.
    var prompt: String
    /// Set for a `/goal`: the turn keeps at it round after round.
    var goal: String? = nil
    /// Set for `/loopuntil`: the absolute deadline and task survive worktree creation.
    var loopUntil: LoopUntilRequest? = nil
    /// What goes back in the composer when the message is taken back.
    var draft: String { loopUntil?.command ?? (goal != nil ? "/goal " + prompt : prompt) }
    /// What names the branch: the words, without the lines a chip or a recalled picture adds ("Attached file: /…"),
    /// so a message of only an attachment gets the default name rather than one made of a local path.
    var branchPrompt: String {
        guard ComposerLinks.mayName(prompt) else { return prompt }
        return prompt.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { ComposerLinks.parse(line: $0) == nil }
            .joined(separator: "\n")
    }
}

/// Where a chat's own worktree is, before its first message runs.
enum WorktreeSetup {
    /// Git is making it.
    case creating
    /// It couldn't be made; the message waits for the user's choice.
    case failed(reason: String, pending: PendingWorktreeSend)

    var isCreating: Bool {
        if case .creating = self { return true }
        return false
    }
}

/// The "Use worktree" choice per repository, the archive clean-up setting, and
/// what git said about which folders are repositories.
@MainActor
@Observable
final class WorktreePreferences {
    static let shared = WorktreePreferences(defaults: IsolatedRun.defaults)

    private enum Keys {
        static let projects = "worktree.autoProjects.v1"
        static let cleanUp = "worktree.cleanUpWhenArchived.v1"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var git = GitWorktrees()

    /// Main checkouts whose new code chats each get their own worktree.
    private(set) var projects: Set<String>
    /// Offer Archive on a worktree chat, removing its worktree and branch when they hold
    /// nothing that isn't on the base branch. Work that isn't merged is never removed.
    var cleanUpWhenArchived: Bool {
        didSet { defaults.set(cleanUpWhenArchived, forKey: Keys.cleanUp) }
    }

    private var repoStates: [String: RepoState] = [:]
    @ObservationIgnored private var resolving: Set<String> = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
        projects = Set(defaults.stringArray(forKey: Keys.projects) ?? [])
        cleanUpWhenArchived = defaults.object(forKey: Keys.cleanUp) as? Bool ?? true
    }

    /// What is known about `folder`; `resolve` finds out.
    func repoState(of folder: String) -> RepoState {
        repoStates[folder] ?? .unknown
    }

    /// Ask git (in the background) whether `folder` is in a repository, and remember the answer.
    @discardableResult
    func resolve(_ folder: String) async -> RepoState {
        guard !resolving.contains(folder) else { return repoState(of: folder) }
        resolving.insert(folder)
        defer { resolving.remove(folder) }
        let git = git
        let url = URL(fileURLWithPath: folder)
        let main = await git.mainCheckout(of: url)
        let state: RepoState = main.map { .repository($0) } ?? .notARepository
        if repoStates[folder] != state { repoStates[folder] = state }
        return state
    }

    /// The key a folder's choice is kept under: its main checkout once known, the folder until then.
    private func key(for folder: String) -> String? {
        switch repoState(of: folder) {
        case .repository(let main): main
        case .unknown: folder
        case .notARepository: nil
        }
    }

    /// New code chats in `folder` start in their own worktree.
    func usesWorktrees(_ folder: String) -> Bool {
        key(for: folder).map { projects.contains($0) } ?? false
    }

    func setUsesWorktrees(_ on: Bool, for folder: String) {
        guard let key = key(for: folder) else { return }
        if on { projects.insert(key) } else { projects.remove(key) }
        defaults.set(projects.sorted(), forKey: Keys.projects)
    }
}

extension SessionVM {
    /// Anything said in this chat yet (the harness's own notices don't count). A chat whose
    /// timeline hasn't been read from disk counts as having begun.
    var hasConversation: Bool {
        !loaded || entries.contains { $0.message?.role == .user || $0.message?.role == .assistant }
    }
}

// MARK: - The app

extension AppModel {
    /// The folder the "Use worktree" choice is about for a new code chat now:
    /// the open project (a worktree chat's folder resolves to its repository).
    var worktreeChoiceFolder: String? {
        project?.path
    }

    /// Where a new code chat starts: the open project, except that with "Use worktree" on, a new chat started
    /// while another chat's worktree is open starts in the repository itself (and gets a worktree of its own).
    var newCodeChatFolder: String? {
        guard let path = project?.path else { return nil }
        guard transport.worktreePreferences.usesWorktrees(path),
              let owner = transport.sessions.first(where: { $0.worktree?.worktreePath == path }),
              let repo = owner.worktree?.repoPath else { return path }
        return repo
    }

    /// The chat moved into the worktree made for its first message: when it is
    /// the one on screen, the file tree, editor and terminal follow it there,
    /// as they do when a worktree chat is selected.
    func followIntoWorktree(_ session: SessionVM) {
        guard transport.selectedID == session.id, let ref = session.worktree,
              project?.path != ref.worktreePath else { return }
        openProject(URL(fileURLWithPath: ref.worktreePath), activateSession: false, remember: false)
    }

    /// Archive a worktree chat, taking its worktree and branch with it when they
    /// hold nothing the base branch lacks. With anything to lose, nothing is
    /// removed or archived and Finish… opens instead.
    func archiveWorktreeChat(_ session: SessionVM) {
        guard let ref = session.worktree, !session.running else { return }
        let transport = transport
        Task {
            let status = await transport.worktrees.status(of: ref)
            if status.exists && status.hasWork {
                transport.banner = "“\(ref.branch)” has work that isn't on \(ref.baseBranch) yet, so it wasn't archived. Merge or discard it with Finish…"
                finishingWorktree = session
                return
            }
            // Files `.gitignore` hides (a `.env.local`, local fixtures) don't count as work, but removing the
            // worktree would delete them: ask rather than archive.
            let ignored = await transport.worktrees.ignoredFiles(in: ref)
            if !ignored.isEmpty {
                let named = ignored.prefix(4).map { "“\($0)”" }.joined(separator: ", ") + (ignored.count > 4 ? " and \(ignored.count - 4) more" : "")
                transport.banner = "“\(ref.branch)” wasn't archived: its worktree holds files .gitignore hides (\(named)), which removing it would delete. Copy what you need, then use Finish…"
                finishingWorktree = session
                return
            }
            // A message sent while git looked: the chat is working in that folder now, so it stays.
            guard !session.running,
                  transport.sessions.contains(where: { $0.id == session.id }) else { return }
            var reason = status.exists
                ? "Archived; its worktree held nothing to merge, so \(ref.branch) was removed"
                : "Archived; its worktree folder was already gone"
            if status.exists {
                // One git job at a time in the main checkout (see `exclusiveMerge`): `branch -d` racing another chat's
                // auto-merge would fail on its locks.
                let git = transport.worktrees
                let failure: String? = await transport.exclusiveMerge {
                    do {
                        try await git.cleanUp(ref)
                        return nil
                    } catch {
                        // `cleanUp` refuses rather than lose anything; what it kept stays on disk.
                        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    }
                }
                if let failure { reason = "Archived; \(failure)" }
            }
            transport.archiveSession(session.id, reason: reason)
        }
    }
}

// MARK: - Views

/// Above the composer of an empty code chat: the "Use worktree" checkbox, then
/// "Creating worktree…" while the first message waits on git, or what went
/// wrong and what to do about it.
struct AutoWorktreeBar: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    private var prefs: WorktreePreferences { model.transport.worktreePreferences }

    /// The folder of a code chat that may still choose where it runs, by what is cheap to read: the bar asks
    /// `hasConversation` (which reads the timeline, so the bar would follow every streamed token) only after these,
    /// and only for a folder known to be a repository.
    fileprivate static func choiceFolder(_ session: SessionVM) -> String? {
        guard !session.worktreeOptOut, session.worktree == nil, session.historyBucket == .code, !session.isAgent else {
            return nil
        }
        return session.cwd
    }

    var body: some View {
        Group {
            switch session.worktreeSetup {
            case .creating:
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("Creating worktree…").font(.system(size: 11, weight: .medium))
                    Text("Your message runs in its own branch once it's ready.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .statusStrip()
            case .failed(let reason, _):
                failure(reason)
            case nil:
                if let cwd = Self.choiceFolder(session), case .repository = prefs.repoState(of: cwd),
                   !session.hasConversation {
                    checkbox(cwd)
                }
            }
        }
    }

    /// Finds out whether the chat's folder is a repository, so the checkbox can show. It hangs off a view that is
    /// always there (`ChatContextBars`' background): a `.task` on the bar's `Group` attached to nothing while the
    /// bar was empty, which is exactly when the answer was needed.
    struct Resolver: View {
        @Environment(AppModel.self) private var model
        let session: SessionVM

        var body: some View {
            Color.clear.task(id: AutoWorktreeBar.choiceFolder(session)) {
                // Read here, not in the body: a chat that has begun has nothing to choose.
                guard let cwd = AutoWorktreeBar.choiceFolder(session), !session.hasConversation else { return }
                await model.transport.worktreePreferences.resolve(cwd)
            }
        }
    }

    private func checkbox(_ cwd: String) -> some View {
        let on = prefs.usesWorktrees(cwd)
        return HStack(spacing: 6) {
            Toggle(isOn: Binding(get: { on }, set: { prefs.setUsesWorktrees($0, for: cwd) })) {
                Text("Use worktree").font(.system(size: 11, weight: .medium))
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            Text(on ? "This chat gets its own branch and folder when you send." : "Runs in your checkout.")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .help("Each new code chat in this repository works in its own git worktree, on a branch named after its first message (vision/…), so chats running side by side never touch each other's files or your checkout. Remembered for this repository.")
    }

    private func failure(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.system(size: 11))
                Text("Couldn't create a worktree for this chat. \(reason)")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button("Edit Message") { model.transport.cancelWorktreeSend(session) }
                Button("Try Again") { model.transport.retryWorktreeSend(session) }
                Button("Send in My Checkout") { model.transport.sendInMainCheckout(session) }
                    .buttonStyle(.borderedProminent)
                    .help("Run this chat in the project folder itself, without a worktree")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The New Chat ▾ menu's checkbox for the open project, when it is a git repository.
struct UseWorktreesMenuToggle: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let prefs = model.transport.worktreePreferences
        if let folder = model.worktreeChoiceFolder, case .repository = prefs.repoState(of: folder) {
            Toggle("Use Worktrees for New Code Chats", isOn: Binding(
                get: { prefs.usesWorktrees(folder) },
                set: { prefs.setUsesWorktrees($0, for: folder) }))
        }
    }
}
