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
        let previous = autoMergeChain
        autoMergeChain = Task { [weak self] in
            // One merge at a time: two chats of one repo finishing together would race on its index.
            await previous?.value
            let result = await Task.detached(priority: .utility) { await git.autoMerge(ref, title: title) }.value
            guard let self else { return }
            if let text = result.notice(for: ref) {
                vm.note(text, role: result.isProblem ? .error : .notice)
                log.recordItem(vm.id, kind: result.isProblem ? "error" : "notice", text: text, toolName: nil,
                               argSummary: nil, output: nil, isError: result.isProblem)
            }
            await refreshWorktreeStatus(vm)
        }
    }
}
