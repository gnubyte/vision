import Foundation
import VisionHarnessCore

// MARK: - Goal checkpoints
//
// An interactive `/goal` writes its progress after every round (see
// `GoalCheckpoint`): the rounds done, the plan's steps, the end of its last
// reply. The checkpoint outlives a Stop, a block, an error, a quit or a crash,
// and `/goal-resume` (or the "Resume Goal" button) restarts the goal from it.
// Only a completed goal removes it. Queue tasks don't write one: the queue
// already resumes its own tasks.

extension AppTransport {
    /// Read every chat's saved goal off the main thread, then hand each to its chat.
    func loadGoalCheckpoints() {
        let store = goalCheckpoints
        Task { [weak self] in
            let all = await Task.detached(priority: .utility) { store.loadAll() }.value
            guard let self, !all.isEmpty else { return }
            for vm in sessions {
                guard let checkpoint = all[vm.id], vm.goal == nil else { continue }
                vm.goalCheckpoint = checkpoint
                if vm.lastGoal == nil { vm.lastGoal = checkpoint.goal }
            }
        }
    }

    /// Read one chat's saved goal off the main thread (a chat brought back from the archive) and hand it over.
    func loadGoalCheckpoint(for id: String) {
        let store = goalCheckpoints
        Task { [weak self] in
            let checkpoint = await Task.detached(priority: .utility) { store.load(id) }.value
            guard let self, let checkpoint,
                  let vm = sessions.first(where: { $0.id == id }), vm.goal == nil, vm.goalCheckpoint == nil else { return }
            vm.goalCheckpoint = checkpoint
            if vm.lastGoal == nil { vm.lastGoal = checkpoint.goal }
        }
    }

    /// Start saving a goal's progress. A fresh goal replaces the chat's old
    /// checkpoint; a resumed one carries its rounds, steps and start time on.
    func goalCheckpointBegin(_ vm: SessionVM, goal: String, from previous: GoalCheckpoint?) -> GoalCheckpoint {
        var checkpoint = previous ?? GoalCheckpoint(chatID: vm.id, goal: goal)
        checkpoint.status = .running
        checkpoint.reason = nil
        checkpoint.updatedAt = .now
        // The plan panel shows where it was, until the agent writes its plan again.
        if let previous, !previous.steps.isEmpty {
            if vm.todos.isEmpty { vm.todos = previous.todos }
            // (Whatever the user asked in between, this goes on with the goal's own plan.)
            if vm.todos.map(\.content) == previous.steps.map(\.content) { vm.planIsCurrent = true }
        }
        vm.goalCheckpoint = checkpoint
        goalCheckpoints.save(checkpoint)
        return checkpoint
    }

    /// A round finished: save how far the goal has got.
    func goalCheckpointRound(_ vm: SessionVM, _ checkpoint: inout GoalCheckpoint, round: Int, reply: String) {
        checkpoint.roundsDone = round
        if vm.planIsCurrent, !vm.todos.isEmpty { checkpoint.steps = GoalCheckpoint.steps(from: vm.todos) }
        if let summary = GoalCheckpoint.summary(of: reply) { checkpoint.lastSummary = summary }
        checkpoint.updatedAt = .now
        vm.goalCheckpoint = checkpoint
        goalCheckpoints.save(checkpoint)
    }

    /// The goal's verdict is in and its run only shows the work now, which can take minutes: a quit or a crash meanwhile
    /// leaves nothing unfinished to come back to.
    func goalCheckpointVerdict(_ vm: SessionVM) {
        guard vm.goalCheckpoint?.status == .running,
              let said = vm.entries.last(where: { $0.message?.role == .assistant })?.message?.text,
              GoalProtocol.status(of: said) == .complete else { return }
        goalCheckpoints.remove(vm.id)
        log.updateMeta(vm.id) { $0.turnStartedAt = nil }
    }

    /// The user wrote to a goal that only showed its work any more: it goes on, and is saved again.
    func goalCheckpointGoesOn(_ vm: SessionVM) {
        guard let checkpoint = vm.goalCheckpoint, checkpoint.status == .running,
              log.session(vm.id)?.turnStartedAt == nil else { return }
        goalCheckpoints.save(checkpoint)
        log.updateMeta(vm.id) { $0.turnStartedAt = .now }
    }

    /// The goal loop ended. `end` nil means it completed: the checkpoint goes.
    /// Otherwise it stays, marked with how the run ended, for `/goal-resume`.
    func goalCheckpointEnd(_ vm: SessionVM, _ checkpoint: GoalCheckpoint,
                           _ end: (status: GoalCheckpoint.Status, reason: String?)?) {
        // Deleted while the goal ran: nothing to come back to.
        guard let end, sessions.contains(where: { $0 === vm }) else {
            vm.goalCheckpoint = nil
            goalCheckpoints.remove(vm.id)
            return
        }
        var saved = checkpoint
        saved.status = end.status
        saved.reason = end.reason
        saved.updatedAt = .now
        vm.goalCheckpoint = saved
        goalCheckpoints.save(saved)
    }

    /// Forget a chat's unfinished goal (the banner's ✕): nothing to resume any more.
    public func dismissGoalCheckpoint(_ vm: SessionVM) {
        let goal = vm.goalCheckpoint?.goal ?? vm.lastGoal
        vm.goalCheckpoint = nil
        vm.lastGoal = nil
        goalCheckpoints.remove(vm.id)
        // Kept in the transcript, so `/goal-resume` and a bare `/goal` don't find the goal above it again.
        recordNote(Self.goalForgottenNotice + (goal.map { ": \($0)" } ?? "."), in: vm)
    }
}
