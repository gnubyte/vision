import Foundation

/// Tells a run that goes in circles from one that is getting somewhere.
///
/// A run has no step cap unless the user set one, so something has to end a model that sends the same failing call
/// for ever (an edit that never matches, a command that can't work), with or without the same look at the file in
/// between — or that only looks at the same few things again and again. What counts is a result seen before, exactly:
/// the same call with the same answer. Anything new — another argument, another result — starts the count again.
///
/// Two counts, kept apart:
/// - Failures that only repeat earlier ones. Calls that work in between, and give nothing new, don't reset them.
/// - Successes of the tools that answer at once from this Mac (`instantTools`): their answer can't change by waiting,
///   so the same one again is a circle. Any other tool starts this count again, because a build or a server is waited
///   for with exactly that: `sleep 60`, then the same `glob` that finds nothing yet. A success of any other tool is
///   never counted, for the same reason.
///
/// A goal hands the watch of a round that used up its steps to the next one (`RunResult.circles`), so a circle is
/// noticed across rounds too.
public struct CircleWatch: Sendable {
    /// How many repeats, with nothing new in between, end the run.
    static let limit = 30
    /// The same for a failure whose numbers are different each time: that can be a hopeless command saying how long it
    /// took, or a wait that is getting somewhere (45%, then 46%; a check still pending after another minute).
    static let movingLimit = 4 * limit
    /// The instant calls must also have come back this often each, on average: reading 35 different files once more
    /// (after a compaction, say) is 35 repeats and no circle.
    static let perResult = 3
    /// Tools that answer at once and only from what is already here.
    static let instantTools: Set<String> = ["read_file", "read_many_files", "grep", "glob", "list_directory",
                                            "todo_write", "use_skill"]

    private var seen: Set<Int> = []
    /// Failures as they were, numbers and all.
    private var seenExactly: Set<Int> = []
    private var lastFailure: Int?
    /// How often the last call has failed the same way back to back; 0 when it worked.
    private(set) var sameFailureInARow = 0
    /// Failures that only repeated earlier ones to the letter, since anything new happened.
    private(set) var repeats = 0
    /// And those that were the same but for their numbers.
    private var movingRepeats = 0

    /// How often each instant call has given the same result, since anything new happened or another tool ran.
    private var instantResults: [Int: Int] = [:]
    /// How many of those only repeated an earlier one.
    private var instantRepeats = 0
    /// How often the last call, an instant one that worked, has given this same result with nothing changed in
    /// between; 0 for any other call.
    private(set) var sameResultTimes = 0

    var isStuck: Bool {
        repeats >= Self.limit || repeats + movingRepeats >= Self.movingLimit
            || (instantRepeats >= Self.limit && instantRepeats >= Self.perResult * instantResults.count)
    }

    /// The user has said something: what failed before may be worth another try.
    mutating func startOver() { self = CircleWatch() }

    mutating func note(_ call: ToolCall, output: String, failed: Bool) {
        // A failure's timings and counters ("failed in 3.21s") change each time without making it another failure. The
        // arguments are taken as they are: another line number is another call.
        let result: String = failed ? output.filter { !($0.isASCII && $0.isNumber) } : output
        var hasher = Hasher()
        hasher.combine(call.name)
        hasher.combine(call.arguments.raw)
        hasher.combine(failed)
        hasher.combine(result)
        let signature = hasher.finalize()
        let isNew = seen.insert(signature).inserted

        if failed {
            sameFailureInARow = signature == lastFailure ? sameFailureInARow + 1 : 1
            lastFailure = signature
        } else {
            sameFailureInARow = 0
            lastFailure = nil
        }
        if isNew { (repeats, movingRepeats) = (0, 0) }
        if failed {
            var exact = Hasher()
            exact.combine(signature)
            exact.combine(output)
            let isNewExactly = seenExactly.insert(exact.finalize()).inserted
            if !isNew { if isNewExactly { movingRepeats += 1 } else { repeats += 1 } }
        }

        let instant = Self.instantTools.contains(call.name)
        if isNew || !instant {
            instantResults = [:]
            instantRepeats = 0
        }
        sameResultTimes = 0
        if instant, !failed {
            sameResultTimes = instantResults[signature, default: 0] + 1
            instantResults[signature] = sameResultTimes
            if !isNew { instantRepeats += 1 }
        }
    }
}
