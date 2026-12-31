import Foundation

// MARK: - /loopuntil

/// A parsed `/loopuntil` command. The deadline is captured when the command is sent: a duration never moves when a
/// round takes longer than expected, and a clock time is interpreted in the user's current time zone.
public struct LoopUntilRequest: Equatable, Sendable {
    public var task: String
    public var deadline: Date
    /// The time expression exactly as the user wrote it, for the transcript and a draft restored after Stop.
    public var timeExpression: String

    public init(task: String, deadline: Date, timeExpression: String) {
        self.task = task
        self.deadline = deadline
        self.timeExpression = timeExpression
    }

    public var command: String { "/loopuntil \(timeExpression) \(task)" }

    public static func parse(_ argument: String, now: Date = .now,
                             calendar: Calendar = .current) -> Result<LoopUntilRequest, LoopUntilParseError> {
        let tokens = argument.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return .failure(.missingTime) }

        guard tokens.count > 1 else { return .failure(.missingTask) }

        // Durations are intentionally checked first: "30m" means thirty minutes from now, never a clock time.
        for count in stride(from: min(2, tokens.count - 1), through: 1, by: -1) {
            let expression = tokens.prefix(count).joined(separator: " ")
            if let seconds = durationSeconds(expression), seconds > 0 {
                return success(task: tokens.dropFirst(count), expression: expression,
                               deadline: now.addingTimeInterval(seconds))
            }
        }

        // ISO dates may carry an explicit offset. Without one, the user's calendar supplies the zone.
        if tokens.count > 1 {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            if let date = iso.date(from: tokens[0]) {
                guard date > now else { return .failure(.invalidTime) }
                return success(task: tokens.dropFirst(), expression: tokens[0], deadline: date)
            }
        }

        let formats = [
            "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd h:mm a", "yyyy-MM-dd h a",
            "HH:mm:ss", "HH:mm", "h:mma", "h:mm a", "ha", "h a",
        ]
        for count in 1...min(3, tokens.count - 1) {
            let expression = tokens.prefix(count).joined(separator: " ")
            let tomorrow = expression.lowercased().hasPrefix("tomorrow ")
            let dateText = tomorrow ? String(expression.dropFirst("tomorrow ".count)) : expression
            for format in formats {
                // Date-only formats are not accepted: /loopuntil names a time, not the beginning of a whole day.
                if !format.hasPrefix("yyyy"), expression.contains("-"), count == 1 { continue }
                let formatter = DateFormatter()
                formatter.calendar = calendar
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = calendar.timeZone
                formatter.dateFormat = format
                formatter.isLenient = false
                guard var date = formatter.date(from: dateText) else { continue }
                if format.hasPrefix("yyyy") {
                    // DateFormatter uses the current year for a clock-only format only; full dates are already exact.
                } else {
                    var parts = calendar.dateComponents([.year, .month, .day], from: now)
                    let clock = calendar.dateComponents([.hour, .minute, .second], from: date)
                    parts.hour = clock.hour
                    parts.minute = clock.minute
                    parts.second = clock.second ?? 0
                    guard let combined = calendar.date(from: parts) else { continue }
                    date = combined
                    if tomorrow || date <= now {
                        guard let next = calendar.date(byAdding: .day, value: 1, to: date) else { continue }
                        date = next
                    }
                }
                guard date > now else { continue }
                return success(task: tokens.dropFirst(count), expression: expression, deadline: date)
            }
        }
        return .failure(.invalidTime)
    }

    private static func success(task: ArraySlice<String>, expression: String,
                                deadline: Date) -> Result<LoopUntilRequest, LoopUntilParseError> {
        let task = task.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return .failure(.missingTask) }
        return .success(LoopUntilRequest(task: task, deadline: deadline, timeExpression: expression))
    }

    /// Compact durations (`1h30m`, `45s`) and their spaced equivalents (`1 hour`, `30 minutes`). A plain number is
    /// deliberately not accepted: it is too easy to mistake a task's first word for an accidental multi-day run.
    static func durationSeconds(_ raw: String) -> TimeInterval? {
        let compact = raw.lowercased().replacingOccurrences(of: " ", with: "")
        guard !compact.isEmpty else { return nil }
        var rest = Substring(compact)
        var total = 0.0
        var found = false
        while !rest.isEmpty {
            let number = rest.prefix { $0.isNumber || $0 == "." }
            guard !number.isEmpty, number.filter({ $0 == "." }).count <= 1,
                  let value = Double(number) else { return nil }
            rest = rest.dropFirst(number.count)
            let units: [(String, TimeInterval)] = [
                ("seconds", 1), ("second", 1), ("secs", 1), ("sec", 1), ("s", 1),
                ("minutes", 60), ("minute", 60), ("mins", 60), ("min", 60), ("m", 60),
                ("hours", 3_600), ("hour", 3_600), ("hrs", 3_600), ("hr", 3_600), ("h", 3_600),
                ("days", 86_400), ("day", 86_400), ("d", 86_400),
            ]
            guard let (unit, multiplier) = units.first(where: { rest.hasPrefix($0.0) }) else { return nil }
            total += value * multiplier
            rest = rest.dropFirst(unit.count)
            found = true
        }
        return found && total.isFinite && total > 0 ? total : nil
    }
}

public enum LoopUntilParseError: Error, Equatable, Sendable {
    case missingTime, missingTask, invalidTime

    public var message: String {
        let usage = "Usage: `/loopuntil <duration or time> <task>` — for example `/loopuntil 45m improve the tests` or `/loopuntil 6:30pm polish the app`."
        switch self {
        case .missingTime, .invalidTime:
            return usage + " Use a duration (30s, 45m, 1h30m) or a future local/ISO time. A clock time already passed means tomorrow."
        case .missingTask:
            return "Add what the agent should keep improving. " + usage
        }
    }
}

/// The prompt protocol for timed improvement. Unlike `/goal`, no model-authored verdict can finish the loop.
public enum LoopUntilProtocol {
    public static func kickoff(_ request: LoopUntilRequest) -> String {
        """
        TIMED IMPROVEMENT LOOP: \(request.task)

        Work autonomously and keep making concrete, verified improvements until the harness tells you the requested \
        time has arrived. The deadline is \(request.deadline.formatted(date: .abbreviated, time: .standard)) \
        (\(request.deadline.formatted(.iso8601))). Use your tools and a todo plan for substantial work. Verify each \
        change; do not assume a build, test, or visual check passed. Do not wait for permission you can safely decide \
        yourself, and do not stop merely because the original request looks complete: review the result, find the \
        next highest-value defect or missing test, and improve that. Do not manufacture churn or weaken checks to \
        appear busy. Do not end the loop yourself; GOAL_COMPLETE and GOAL_BLOCKED have no special meaning here.
        """
    }

    public static func continuation(_ request: LoopUntilRequest, round: Int, now: Date,
                                    hitIterationLimit: Bool, error: String? = nil) -> String {
        let remaining = max(0, request.deadline.timeIntervalSince(now))
        let state = error.map { "The previous round failed (\($0.prefix(240))). Inspect the current state and recover." }
            ?? (hitIterationLimit
                ? "The previous round reached its per-turn step cap. Continue from the actual state."
                : "Review what changed and choose the next useful, verified improvement. Do not repeat unchanged work.")
        return """
        [Loop until \(request.timeExpression) · round \(round) · \(remaining.formattedDuration) remaining]
        TASK (unchanged): \(request.task)
        \(state)
        Keep going until the harness's deadline message. A model reply, completion marker, or blocked marker does not \
        end this timed loop. If there is nothing left to add, audit correctness, regressions, tests and user-facing \
        behavior again rather than making cosmetic churn.
        """
    }

    public static func remaining(_ deadline: Date, now: Date = .now) -> String {
        max(0, deadline.timeIntervalSince(now)).formattedDuration
    }
}
