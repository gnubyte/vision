import Foundation

// MARK: - Auto-merge
//
// A worktree chat with "Auto-merge" checked merges its branch back into the
// branch it was cut from after every turn or goal that finishes, so committed
// work lands without a trip to "Merge & Finish…". The same conservative rules
// as the manual merge apply — only into the base branch, only while the main
// checkout is on it and clean, a conflict is aborted and reported — with two
// differences that suit doing it unattended:
//   • git fast-forwards when it can (no merge commit per turn), and makes a
//     merge commit when the base branch has moved on
//   • untracked files in the worktree (build output) don't hold it up;
//     uncommitted edits to tracked files skip the merge until they're committed
// It never forces and never pushes.

/// What one automatic merge did.
public enum WorktreeAutoMergeResult: Equatable, Sendable {
    /// The branch has no commits the base lacks: nothing happened.
    case nothingToMerge
    /// The base branch was moved up to the work branch.
    case fastForwarded(commits: Int)
    /// The base branch had moved on, so a merge commit joined the two.
    case mergeCommit(commits: Int)
    /// Tracked files have uncommitted edits: merging part of the work could mislead.
    case skippedUncommitted(files: Int)
    /// Not attempted; the reason is user-facing. Nothing changed.
    case refused(String)
    /// Conflicted and was aborted. Nothing changed.
    case conflict(files: [String])

    /// True when the base branch now has the work.
    public var merged: Bool {
        switch self {
        case .fastForwarded, .mergeCommit: true
        default: false
        }
    }

    /// True when the user should look (it didn't merge for a reason they can fix).
    public var isProblem: Bool {
        switch self {
        case .refused, .conflict: true
        default: false
        }
    }

    /// The note posted into the chat; nil when there's nothing worth saying.
    public func notice(for ref: WorktreeRef) -> String? {
        let branch = "“\(ref.branch)”"
        let base = "“\(ref.baseBranch)”"
        func commits(_ n: Int) -> String { "\(n) commit\(n == 1 ? "" : "s")" }
        switch self {
        case .nothingToMerge:
            return nil
        case .fastForwarded(let n):
            return "🔀 Auto-merge: fast-forwarded \(base) to \(branch) (\(commits(n))). Nothing was pushed."
        case .mergeCommit(let n):
            return "🔀 Auto-merge: merged \(branch) into \(base) with a merge commit (\(commits(n))). Nothing was pushed."
        case .skippedUncommitted(let n):
            return "🔀 Auto-merge waited: \(n) file\(n == 1 ? " has" : "s have") uncommitted changes in the worktree. "
                + "Commit them (or ask the agent to) and the next finished turn merges into \(base)."
        case .refused(let why):
            return "🔀 Auto-merge didn't run: \(why)"
        case .conflict(let files):
            let named = files.isEmpty ? "" : " (" + files.prefix(6).joined(separator: ", ") + (files.count > 6 ? ", …" : "") + ")"
            return "🔀 Auto-merge stopped: merging \(branch) into \(base) conflicts\(named). The merge was aborted, so \(base) "
                + "is unchanged. Ask the agent to merge \(base) into this branch and resolve the conflicts; the next finished turn merges again."
        }
    }
}

extension GitWorktrees {
    /// Merge a worktree's committed work into its base branch, fast-forwarding
    /// when possible. See the rules above; `title` names the merge commit.
    public func autoMerge(_ ref: WorktreeRef, title: String) async -> WorktreeAutoMergeResult {
        let current = await status(of: ref)
        guard current.exists else { return .refused("The worktree folder is gone: \(ref.worktreePath)") }
        let tracked = current.changedFiles.filter { !$0.hasPrefix("??") }
        guard tracked.isEmpty else { return .skippedUncommitted(files: tracked.count) }
        guard current.ahead > 0 else { return .nothingToMerge }

        switch await merge(ref, title: title, fastForward: true, ignoreUntracked: true) {
        case .nothingToMerge:
            return .nothingToMerge
        case .refused(let why):
            return .refused(why)
        case .conflict(let files):
            return .conflict(files: files)
        case .merged(let commits):
            // A fast-forward leaves the base exactly at the branch's tip; a merge commit doesn't.
            let base = await run(ref.repoPath, ["rev-parse", ref.baseBranch], timeout)
            let tip = await run(ref.repoPath, ["rev-parse", ref.branch], timeout)
            let same = base.code == 0 && tip.code == 0
                && base.output.trimmingCharacters(in: .whitespacesAndNewlines) == tip.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return same ? .fastForwarded(commits: commits) : .mergeCommit(commits: commits)
        }
    }
}
