import Foundation

/// Tells a run that goes in circles from one that is getting somewhere.
///
/// A run has no step cap unless the user set one, so something has to end a model that sends the same failing call
/// for ever (an edit that never matches, a command that can't work), with or without the same look at the file in
/// between. What counts is a failure seen before, exactly: the same call with the same error. Anything new — another
/// argument, another result — starts the count again. A call that succeeds the same way every time is never counted:
/// that is how a build or a server is waited for.
struct CircleWatch {
    /// How many repeated failures, with nothing new in between, end the run.
    static let limit = 30

    private var seen: Set<Int> = []
    private var lastFailure: Int?
    /// How often the last call has failed the same way back to back; 0 when it worked.
    private(set) var sameFailureInARow = 0
    /// Failures that only repeated earlier ones, since anything new happened.
    private(set) var repeats = 0

    var isStuck: Bool { repeats >= Self.limit }

    /// The user has said something: what failed before may be worth another try.
    mutating func startOver() { self = CircleWatch() }

    mutating func note(_ call: ToolCall, output: String, failed: Bool) {
        var hasher = Hasher()
        hasher.combine(call.name)
        hasher.combine(call.arguments.raw)
        hasher.combine(output)
        let signature = hasher.finalize()
        if failed {
            sameFailureInARow = signature == lastFailure ? sameFailureInARow + 1 : 1
            lastFailure = signature
        } else {
            sameFailureInARow = 0
            lastFailure = nil
        }
        if seen.insert(signature).inserted {
            repeats = 0
        } else if failed {
            repeats += 1
        }
    }
}
