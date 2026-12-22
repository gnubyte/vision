import Foundation

// MARK: - A run and its plan
//
// The prompt asks for a step to be ticked as soon as it is done. A model deep in a debugging session forgets, and the
// plan on screen stands still while the work goes on. This is the backstop, in the spirit of `FollowThrough`: it knows
// the plan as it is now and how much work was done since the plan last heard of any. After `firstReminder` steps of
// work it has the engine put a line under a tool's result; if nothing comes of it, the next one waits twice as long.
// (What a run leaves open at its end is asked about once, see `ClosingAsk`.)
//
// Only the run's own plan counts: one it wrote, or one it was started to carry on with. A list left over from some
// earlier request is nobody's to tick here. In between is a plan nobody has begun when the user writes something else than
// "go on": "looks good, build it" is about the plan, "what does this error mean?" isn't. Such a plan is taken for the
// run's own only as far as it can do no harm (`isAGuess`), until a call to `todo_write` says that it is.

struct PlanKeeper: Sendable {
    /// Steps with work in them, and none on the plan, before the first reminder.
    static let firstReminder = 6
    /// Tools that are no work on a step: they keep the plan itself, or only wait.
    static let idleTools: Set<String> = [TodoWriteTool.name, AgentStatusTool.name]

    /// The plan as it is now.
    private(set) var plan: [TodoItem]
    /// This run is working on it.
    private(set) var isOurs: Bool
    /// That is only likely: nobody has said so yet.
    private(set) var isAGuess: Bool
    private var updates: Int
    /// What the run has done for the plan: only looked at things and run commands, or changed files.
    private var looked = false
    private var changed = false

    private var workedThisStep = false
    /// Steps with work since the plan last changed, or since the last reminder, and how many bring the next one.
    private var unnoted = 0
    private var patience = PlanKeeper.firstReminder

    /// `carriedOn`: the run goes on with the work `plan` was made for; `maybeCarriedOn`: it may well.
    init(plan: [TodoItem] = [], carriedOn: Bool = false, maybeCarriedOn: Bool = false) {
        self.plan = plan
        isOurs = (carriedOn || maybeCarriedOn) && !plan.isEmpty
        isAGuess = isOurs && !carriedOn
        updates = isOurs ? 1 : 0
    }

    /// A tool ran; `todos` is what it made of the plan, if anything, and `changedFiles` whether it changed any.
    mutating func note(_ tool: String, todos: [TodoItem]?, changedFiles: Bool = false) {
        if let todos {
            plan = todos
            isOurs = !todos.isEmpty
            isAGuess = false
            updates += 1
            workedThisStep = false
            unnoted = 0
            patience = Self.firstReminder
            return
        }
        guard isOurs, !Self.idleTools.contains(tool) else { return }
        // (By what came of it: `ls` goes through the same tool as the build.)
        if changedFiles { changed = true } else { looked = true }
        workedThisStep = true
    }

    /// One reply's tools have all run: the line to put under the last result when the plan has been forgotten.
    mutating func stepEnded() -> String? {
        guard workedThisStep else { return nil }
        workedThisStep = false
        unnoted += 1
        guard hasOpenSteps, unnoted >= patience, !isAGuess || changed else { return nil }
        unnoted = 0
        patience *= 2
        return Self.reminder(for: plan, isAGuess: isAGuess)
    }

    var hasOpenSteps: Bool { isOurs && !WorkPlan.open(plan).isEmpty }

    /// The work the plan is for has begun. A plan that was only asked for ("how would you go about it?") may rightly
    /// be left with every step open, also when the model looked around for it (with `ls` or `git log`, say) or marked
    /// where it would start. And one that may not be this run's at all takes a changed file.
    var hasBegun: Bool {
        guard isOurs else { return false }
        if changed { return true }
        return !isAGuess && (looked || updates > 1) && plan.contains { $0.status != .pending }
    }

    static func reminder(for plan: [TodoItem], isAGuess: Bool = false) -> String {
        guard let (number, step) = WorkPlan.current(plan) else { return "" }
        if isAGuess {
            return "[Automatic note on the plan the user sees, still open: \(steps(plan)). If you are working on it, tick what is "
                + "done and mark the step you are on, like this: todo_write \(WorkPlan.tick(number, in: plan)). If this is about "
                + "something else, leave it as it is.]"
        }
        let opener = "[Automatic note on your plan: "
        guard step.status == .inProgress else {
            return opener + "no step is marked as started. Still open: \(steps(plan)). Tick what is done and mark the "
                + "one you are on, like this: todo_write \(WorkPlan.tick(number, in: plan)).]"
        }
        return opener + "step \(number) of \(plan.count) is still marked as in progress: \(clipped(step.content)). If it is "
            + "done and checked, tick it now: todo_write \(WorkPlan.tick(number, in: plan)). If it isn't, carry on.]"
    }

    /// The open steps in one line: "2. Wire the flag; 3. Test it".
    static func steps(_ plan: [TodoItem], limit: Int = 8) -> String {
        let left = WorkPlan.open(plan)
        var line = left.prefix(limit).map { "\($0.number). \(clipped($0.step.content))" }.joined(separator: "; ")
        if left.count > limit { line += "; and \(left.count - limit) more" }
        return line
    }

    private static func clipped(_ text: String) -> String {
        text.count > 100 ? String(text.prefix(97)) + "…" : text
    }
}
