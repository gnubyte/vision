import Foundation
import VisionHarnessCore

// MARK: - Auto-merge for worktree chats
//
// The "Auto-merge" checkbox on a worktree chat's bar. When it is on, every turn
// or goal that finishes merges the chat's committed work into the branch it was
// cut from (`GitWorktrees.autoMerge`: fast-forward when possible, a merge
// commit otherwise, abort on conflicts, never force or push) and says what
// happened in the chat. Git runs off the main thread.

extension AppTransport {
    /// Turn the chat's auto-merge on or off. Stored with the chat's worktree.
    public func setAutoMerge(_ on: Bool, in vm: SessionVM) {
        guard var ref = vm.worktree else { return }
        ref.autoMerge = on ? true : nil
        vm.worktree = ref
        log.updateMeta(vm.id) { $0.worktree = ref }
    }

    /// A turn or goal finished: merge its work when the chat asks for that.
    func autoMergeAfterTurn(_ vm: SessionVM) {
        guard let ref = vm.worktree, ref.autoMerge == true else { return }
        let git = worktrees
        let title = vm.title
        Task { [weak self, weak vm] in
            guard let self else { return }
            let result: WorktreeAutoMergeResult? = await exclusiveMerge { [weak self, weak vm] in
                // It may have waited behind another chat's merge: merge only if the chat still asks for it — not
                // deleted, finished or archived, auto-merge still on, and not already working on its next turn.
                guard let self, let vm, self.sessions.contains(where: { $0 === vm }),
                      vm.worktree == ref, !vm.running else { return nil }
                return await Task.detached(priority: .utility) { await git.autoMerge(ref, title: title) }.value
            }
            guard let vm, let result else { return }
            if let text = result.notice(for: ref) {
                vm.note(text, role: result.isProblem ? .error : .notice)
                log.recordItem(vm.id, kind: result.isProblem ? "error" : "notice", text: text, toolName: nil,
                               argSummary: nil, output: nil, isError: result.isProblem)
            }
            await refreshWorktreeStatus(vm)
        }
    }

    /// Run `work` (git in a main checkout: a merge, a worktree's clean-up) after every merge asked for before it has
    /// finished. One at a time: two merges into one checkout would race on its index, and one's `merge --abort`
    /// could undo the other's.
    func exclusiveMerge<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let previous = autoMergeChain
        let task = Task { @MainActor () -> T in
            await previous?.value
            return await work()
        }
        autoMergeChain = Task { _ = await task.value }
        return await task.value
    }
}
