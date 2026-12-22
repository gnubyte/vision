import Foundation

// MARK: - Retrying model calls
//
// A model server on the desk (the Spark) goes away for ordinary reasons: it is
// swapping models (minutes), restarting, loading a model cold (~11 min for
// Flash), prefilling a huge context slower than the idle timeout, or simply
// overloaded. None of those should kill a chat turn, a `/goal`, or a week-long
// task queue. So a model call that fails for a reason that can fix itself is
// retried — with backoff, indefinitely — until the server answers or the user
// presses Stop (task cancellation ends the wait at once). Failures that can't
// fix themselves (a malformed request, bad credentials, a bad URL) surface
// immediately instead of spinning.

/// How a failed model call should be handled.
public enum RetryDisposition: Equatable, Sendable {
    /// Surface the error now; trying again cannot help.
    case fail
    /// The server is unreachable, slow, restarting or busy: retry until it answers.
    case untilAvailable
    /// The server answered but choked on this request (HTTP 500): often
    /// transient (an OOM, a worker restart), sometimes deterministic — retry a
    /// bounded number of times, then surface it.
    case limited(Int)
}

/// Retry settings for an engine's model calls.
public struct RetryPolicy: Sendable {
    /// False disables retrying entirely (every failure surfaces at once).
    public var enabled: Bool
    /// Seconds to wait before retry attempt `n` (1-based).
    public var delay: @Sendable (Int) -> TimeInterval
    /// Give up (surface the error) after this many failures in a row, whatever
    /// their kind. Nil = keep retrying transient failures for as long as it
    /// takes. A subagent on a multi-server fleet sets this so a dead server
    /// hands its task to another instead of being waited on for ever.
    public var maxFailures: Int?
    /// Wait out a used-up plan allowance (Kimi Code's five-hour or weekly window, a coding plan's usage limit) and
    /// carry on by itself once it resets. False: such a refusal ends the turn at once.
    public var waitsOutUsageLimits: Bool
    /// Give up (surface the error) rather than wait longer than this before another try: a server can ask for an hour,
    /// a used-up plan for days. Nil = wait as long as it takes. A subagent that can move to another server sets this.
    public var longestWait: TimeInterval?

    public init(enabled: Bool = true,
                delay: @escaping @Sendable (Int) -> TimeInterval = RequestRetry.backoff(attempt:),
                maxFailures: Int? = nil,
                waitsOutUsageLimits: Bool = true,
                longestWait: TimeInterval? = nil) {
        self.enabled = enabled
        self.delay = delay
        self.maxFailures = maxFailures
        self.waitsOutUsageLimits = waitsOutUsageLimits
        self.longestWait = longestWait
    }

    /// Retry transient failures indefinitely with the standard backoff.
    public static let standard = RetryPolicy()
    /// Never retry.
    public static let off = RetryPolicy(enabled: false)

    /// Whether to try again after the `attempt`-th consecutive failure (1-based).
    public func shouldRetry(_ error: Error, attempt: Int) -> Bool {
        guard enabled else { return false }
        if !waitsOutUsageLimits, RequestRetry.usageLimit(for: error) != nil { return false }
        switch RequestRetry.disposition(for: error) {
        case .fail: return false
        case .untilAvailable: return true
        case .limited(let n): return attempt <= n
        }
    }
}

public enum RequestRetry {
    /// Tests: called with the wait instead of sleeping between retries, so a five-hour window's wait can be checked
    /// without waiting it.
    @TaskLocal public static var sleepOverride: (@Sendable (TimeInterval) -> Void)?

    /// Backoff: 2s, 4s, 8s, 16s, then every 30s for as long as it takes.
    public static func backoff(attempt: Int) -> TimeInterval {
        let n = max(1, attempt)
        if n >= 5 { return 30 }
        return TimeInterval(1 << n)   // 2, 4, 8, 16
    }

    /// How many times an HTTP 500 is retried before it is reported.
    public static let serverErrorRetries = 8

    // MARK: How long to wait

    /// How long a used-up quota ("insufficient_quota", a plan's "usage limit reached, resets in 5 hours") is
    /// left alone before trying again. It won't heal in seconds, and twenty chats asking every 30 s for hours is
    /// pointless traffic; unattended work still resumes on its own once the window resets.
    public static let quotaWait: TimeInterval = 15 * 60

    /// The longest wait a server's hint is taken at: a bad header must not park a chat for a day.
    public static let longestHint: TimeInterval = 3_600

    /// The wait before the next attempt: the policy's backoff, or what the server (or another chat on the same
    /// route) asked for if that is longer, spread by ±20% so twenty chats that failed together don't retry in
    /// lockstep — but never shorter than the server's own wait, since trying before it only earns another refusal
    /// (and the shared cool-down would refuse it anyway). `jitter` is a test hook.
    public static func wait(backoff: TimeInterval, after error: Error,
                            jitter: Double = Double.random(in: 0.8...1.2)) -> TimeInterval {
        let asked = max(0, hint(for: error) ?? 0)
        let floor = max(0, backoff, asked)
        return max(asked, floor * min(max(jitter, 0.8), 1.2))
    }

    /// The wait an error itself asks for, if any: a throttled reply's Retry-After, or the long wait of a used-up
    /// quota when the server named no time.
    public static func hint(for error: Error) -> TimeInterval? {
        guard let llm = error as? LLMError else { return nil }
        // A used-up plan window: the wait it calls for (its reset time when the reply names one), past the
        // hour a plain Retry-After is held to — a five-hour window that resets in three hours is waited out.
        if let limit = usageLimit(for: error) {
            if case .throttled(_, let wait?, _) = llm { return min(max(0, max(wait, limit.wait)), longestUsageWait) }
            return limit.wait
        }
        switch llm {
        case .throttled(let code, let wait, let body):
            if let wait { return min(max(0, wait), longestHint) }
            return code == 429 && isQuotaExhausted(body) ? quotaWait : nil
        case .http(429, let body), .rejected(429, _, let body, false):
            return isQuotaExhausted(body) ? quotaWait : nil
        default:
            return nil
        }
    }

    // MARK: Plan usage windows (Kimi Code's five-hour limit and the like)

    /// The longest a used-up plan window is waited out in one go: a weekly limit that resets in six days is
    /// waited for, and a reply naming a reset a month off is taken as a mistake and checked again in a week.
    public static let longestUsageWait: TimeInterval = 7 * 24 * 3_600
    /// How often a five-hour window that named no reset time is checked again. The window rolls from first use,
    /// so the reset can be minutes away; a refused request costs nothing.
    public static let fiveHourProbe: TimeInterval = 5 * 60
    /// The same for a weekly window.
    public static let weeklyProbe: TimeInterval = 30 * 60
    /// Added to a named reset time, so the next try lands after the window has turned over rather than on it.
    public static let resetGrace: TimeInterval = 20

    /// A plan's usage allowance that is used up for now, and when it comes back.
    public struct UsageLimit: Equatable, Sendable {
        public enum Window: String, Equatable, Sendable {
            case fiveHour, weekly, daily, other
            /// "5-hour", "weekly", "daily" — nil for one the reply didn't name.
            public var label: String? {
                switch self {
                case .fiveHour: "5-hour"
                case .weekly: "weekly"
                case .daily: "daily"
                case .other: nil
                }
            }
        }
        public var window: Window
        /// Seconds until the allowance resets, when the reply says.
        public var resetsIn: TimeInterval?

        public init(window: Window, resetsIn: TimeInterval? = nil) {
            self.window = window
            self.resetsIn = resetsIn
        }

        /// How long to wait before trying again: until the named reset (and a little), else the window's probe.
        public var wait: TimeInterval {
            if let resetsIn { return min(max(0, resetsIn) + RequestRetry.resetGrace, RequestRetry.longestUsageWait) }
            switch window {
            case .fiveHour: return RequestRetry.fiveHourProbe
            case .weekly: return RequestRetry.weeklyProbe
            case .daily: return RequestRetry.quotaWait
            case .other: return RequestRetry.quotaWait
            }
        }
    }

    /// The used-up plan window an error reports, if it is one: a 429 (or the 402/403 some plans send) whose body
    /// says the usage allowance is spent — Kimi Code's "You've reached your 5-hour usage limit. Your quota will
    /// reset when the current 5-hour window ends." and its weekly (7-day) twin, its `APIProviderQuotaExhaustedError`,
    /// a coding plan's "usage limit reached, resets at …". A per-minute rate limit is not one.
    public static func usageLimit(for error: Error, now: Date = Date()) -> UsageLimit? {
        guard let llm = error as? LLMError else { return nil }
        switch llm {
        case .throttled(let code, _, let body), .http(let code, let body), .rejected(let code, _, let body, _):
            guard [402, 403, 429].contains(code) || (code == 400 && mentionsPlanWindow(body.lowercased())) else { return nil }
            return usageLimit(in: body, now: now)
        default:
            return nil
        }
    }

    /// The used-up plan window a refusal's body describes, with its reset time when it names one.
    public static func usageLimit(in body: String, now: Date = Date()) -> UsageLimit? {
        let text = body.lowercased()
        let markers = ["apiproviderquotaexhaustederror", "quota_exhausted", "quotaexhausted", "usage_limit_reached",
                       "usage limit reached", "reached your usage limit", "usage limit has been reached"]
        guard mentionsPlanWindow(text) || markers.contains(where: text.contains) || isQuotaExhausted(body) else { return nil }
        let window: UsageLimit.Window
        if text.contains("5-hour") || text.contains("5 hour") || text.contains("five-hour") || text.contains("five hour")
            || text.contains("5h window") || text.contains("5-hour window") {
            window = .fiveHour
        } else if text.contains("weekly") || text.contains("7-day") || text.contains("7 day") || text.contains("per week") {
            window = .weekly
        } else if text.contains("daily") || text.contains("24-hour") || text.contains("per day") {
            window = .daily
        } else {
            window = .other
        }
        return UsageLimit(window: window, resetsIn: resetTime(in: body, now: now))
    }

    /// Whether a body speaks of a plan's usage window ("5-hour usage limit", "weekly usage limit", "quota will reset").
    static func mentionsPlanWindow(_ text: String) -> Bool {
        let windowWords = ["5-hour", "5 hour", "five-hour", "five hour", "weekly", "7-day", "daily"]
        let limitWords = ["usage limit", "quota", "allowance", "limit reached"]
        if windowWords.contains(where: text.contains) && limitWords.contains(where: text.contains) { return true }
        return text.contains("quota will reset") || text.contains("usage limit") && text.contains("window")
    }

    /// The seconds until a reset a refusal's body names, if it names one: a JSON field (`reset_at`, `resets_at`,
    /// `reset_time`, `resetAt`… as a date, epoch seconds or milliseconds; `retry_after`, `reset_in`… as seconds), a
    /// date in the prose ("resets at 2026-12-20T18:00:00Z", "at 2026-12-20 18:00:00 UTC"), or a span ("resets in
    /// 3h 12m", "try again in 2 hours 5 minutes", "after 45 minutes"). Nil when it names none.
    public static func resetTime(in body: String, now: Date = Date()) -> TimeInterval? {
        if let fromJSON = resetFromJSON(body, now: now) { return fromJSON }
        let text = body.lowercased()
        // A date written out after "reset", "until" or "available" (not a request's own timestamp).
        for word in ["reset", "until", "available", "again at"] {
            guard let found = text.range(of: word) else { continue }
            let offset = text.distance(from: text.startIndex, to: found.lowerBound)
            let tail = String(body.dropFirst(offset).prefix(120))
            if let date = firstDate(in: tail) {
                let wait = date.timeIntervalSince(now)
                if wait > -60 { return max(0, wait) }
            }
        }
        // A span after "in", "after" or "within".
        for lead in ["resets in ", "reset in ", "try again in ", "retry in ", "available in ", "again in ", "in about ",
                     "try again after ", "after ", "within "] {
            var search = text.startIndex..<text.endIndex
            while let found = text.range(of: lead, range: search) {
                let tail = String(text[found.upperBound...].prefix(48))
                if let span = spokenDuration(tail), span > 0 { return span }
                search = found.upperBound..<text.endIndex
            }
        }
        return nil
    }

    /// A reset time from the JSON fields services put it in.
    static func resetFromJSON(_ body: String, now: Date) -> TimeInterval? {
        guard let data = body.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let dateKeys: Set<String> = ["reset_at", "resets_at", "reset_time", "resetat", "resetsat", "resettime", "next_reset",
                                     "next_reset_at", "nextresetat", "window_reset_at", "quota_reset_at", "reset"]
        let spanKeys: Set<String> = ["retry_after", "retryafter", "reset_in", "resetin", "reset_after", "resets_in",
                                     "reset_seconds", "seconds_until_reset", "retry_after_seconds"]
        var found: TimeInterval?
        func visit(_ value: Any, depth: Int) {
            guard depth < 6, found == nil else { return }
            if let dict = value as? [String: Any] {
                for (key, inner) in dict {
                    let name = key.lowercased()
                    if dateKeys.contains(name), let wait = waitUntil(inner, now: now) { found = wait; return }
                    if spanKeys.contains(name), let seconds = number(inner), seconds >= 0 {
                        found = seconds > 10_000_000 ? waitUntil(seconds, now: now) : seconds; return
                    }
                }
                for inner in dict.values { visit(inner, depth: depth + 1) }
            } else if let list = value as? [Any] {
                for inner in list { visit(inner, depth: depth + 1) }
            } else if let text = value as? String, depth > 0, text.contains("{"),
                      let wait = resetFromJSON(text, now: now) {
                // A message that carries the provider's own JSON as a string.
                found = wait
            }
        }
        visit(object, depth: 0)
        return found
    }

    /// Seconds from `now` until a date given as text, epoch seconds or epoch milliseconds.
    static func waitUntil(_ value: Any, now: Date) -> TimeInterval? {
        if let seconds = number(value) {
            guard seconds > 0 else { return nil }
            // Epoch milliseconds, epoch seconds, or (small) a span in seconds.
            let date: Date
            if seconds > 100_000_000_000 { date = Date(timeIntervalSince1970: seconds / 1_000) }
            else if seconds > 1_000_000_000 { date = Date(timeIntervalSince1970: seconds) }
            else { return seconds }
            return max(0, date.timeIntervalSince(now))
        }
        if let text = value as? String, let date = firstDate(in: text) { return max(0, date.timeIntervalSince(now)) }
        return nil
    }

    static func number(_ value: Any) -> Double? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        if let text = value as? String, let n = Double(text.trimmingCharacters(in: .whitespaces)) { return n }
        return nil
    }

    /// The first ISO-8601-ish date in a text: "2026-12-20T18:00:00Z", "2026-12-20T18:00:00+08:00",
    /// "2026-12-20 18:00:00 UTC", "2026-12-20 18:00" (UTC when no zone is given).
    static func firstDate(in text: String) -> Date? {
        let pattern = #"(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})(:\d{2})?(\.\d+)?\s*(Z|UTC|GMT|[+-]\d{2}:?\d{2})?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func group(_ i: Int) -> String? {
            guard let range = Range(match.range(at: i), in: text) else { return nil }
            return String(text[range])
        }
        guard let day = group(1), let minute = group(2) else { return nil }
        let seconds = group(3) ?? ":00"
        var zone = (group(5) ?? "Z").uppercased()
        if zone == "UTC" || zone == "GMT" { zone = "Z" }
        if zone.count == 5, !zone.contains(":") { zone.insert(":", at: zone.index(zone.startIndex, offsetBy: 3)) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: "\(day)T\(minute)\(seconds)\(zone)")
    }

    /// A span written in words or units at the start of a text: "3h 12m", "2 hours 5 minutes", "45 minutes",
    /// "1.5 hours", "30s", "2 days". Nil when it doesn't start with one.
    static func spokenDuration(_ text: String) -> TimeInterval? {
        let pattern = #"^\s*(?:(\d+(?:\.\d+)?)\s*(d|days?|h|hrs?|hours?|m|mins?|minutes?|s|secs?|seconds?)\b[\s,]*(?:and\s+)?)+"#
        guard let whole = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = whole.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        let span = String(text[range])
        guard let part = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*(d|days?|h|hrs?|hours?|m|mins?|minutes?|s|secs?|seconds?)\b"#,
                                                  options: [.caseInsensitive]) else { return nil }
        var total: TimeInterval = 0
        for piece in part.matches(in: span, range: NSRange(span.startIndex..., in: span)) {
            guard let numberRange = Range(piece.range(at: 1), in: span), let unitRange = Range(piece.range(at: 2), in: span),
                  let value = Double(span[numberRange]) else { continue }
            switch span[unitRange].lowercased().first {
            case "d": total += value * 86_400
            case "h": total += value * 3_600
            case "m": total += value * 60
            default: total += value
            }
        }
        return total > 0 ? total : nil
    }

    /// The status line for a used-up plan window: "the 5-hour usage limit is used up — it resets in 3h 12m".
    public static func usageReason(_ limit: UsageLimit, status: Int) -> String {
        let name = limit.window.label.map { "the \($0) usage limit" } ?? "the plan's usage limit"
        if let resetsIn = limit.resetsIn {
            return "\(name) is used up (HTTP \(status)) — it resets in \(spoken(resetsIn)), and the chat carries on then"
        }
        return "\(name) is used up (HTTP \(status)) — waiting for it to reset; the chat carries on by itself"
    }

    /// Whether a status line from `reason(for:)` is a used-up plan window's (see `usageReason`).
    public static func isUsageReason(_ reason: String) -> Bool {
        reason.contains("usage limit is used up")
    }

    /// "4h 59m", "12m", "40s".
    public static func spoken(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds).rounded())
        if s >= 86_400 { return "\(s / 86_400)d \((s % 86_400) / 3_600)h" }
        if s >= 3_600 { return "\(s / 3_600)h \((s % 3_600) / 60)m" }
        if s >= 60 { return "\(s / 60)m" }
        return "\(s)s"
    }

    /// Whether a 429's body says the quota or plan allowance is used up (as opposed to "slow down"): OpenAI's
    /// `insufficient_quota`, "You exceeded your current quota", a coding plan's "usage limit … resets …". A
    /// per-minute or per-second quota (Bedrock's tokens-per-minute, "quota exceeded for requests per minute")
    /// heals in seconds and is not one.
    public static func isQuotaExhausted(_ body: String) -> Bool {
        let text = body.lowercased()
        if text.contains("insufficient_quota") { return true }
        // Gemini words its per-minute limits as "You exceeded your current quota" too, and says to retry in
        // seconds ("Please retry in 41.37s", a RetryInfo `retryDelay`): those heal in seconds.
        let shortWindow = ["per minute", "per second", "per-minute", "per-second", "/min", "tokens per", "requests per",
                           "retry in", "retrydelay", "perminute", "persecond"]
        if shortWindow.contains(where: text.contains) { return false }
        if text.contains("exceeded your current quota") { return true }
        return (text.contains("usage limit") || text.contains("quota")) && text.contains("reset")
    }

    /// The seconds a Retry-After header asks for: a number of seconds, or an HTTP date. Nil when there is none or
    /// it can't be read.
    public static func retryAfter(header: String?, now: Date = Date()) -> TimeInterval? {
        guard let text = header?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if let seconds = Double(text), seconds.isFinite, seconds >= 0 { return seconds }
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return max(0, date.timeIntervalSince(now)) }
        }
        return nil
    }

    /// The wait a refused reply's headers ask for: Retry-After (also as `retry-after-ms`), else the reset time of
    /// whichever OpenAI-style rate limit is used up (`x-ratelimit-remaining-requests: 0` with
    /// `x-ratelimit-reset-requests: 6m0s`, and the same for tokens). `headers` are matched without regard to case.
    public static func retryAfter(headers: [AnyHashable: Any], now: Date = Date()) -> TimeInterval? {
        var lower: [String: String] = [:]
        for (key, value) in headers {
            guard let name = key as? String else { continue }
            lower[name.lowercased()] = (value as? String) ?? "\(value)"
        }
        if let ms = lower["retry-after-ms"].flatMap(Double.init), ms.isFinite, ms >= 0 { return ms / 1_000 }
        if let seconds = retryAfter(header: lower["retry-after"], now: now) { return seconds }
        var reset: TimeInterval?
        for kind in ["requests", "tokens"] {
            guard lower["x-ratelimit-remaining-\(kind)"].flatMap(Double.init) == 0,
                  let wait = lower["x-ratelimit-reset-\(kind)"].flatMap(duration) else { continue }
            reset = max(reset ?? 0, wait)
        }
        return reset
    }

    /// A rate-limit reset written as a duration: "20ms", "1.5s", "6m0s", "1h2m3s", or plain seconds.
    static func duration(_ text: String) -> TimeInterval? {
        let text = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let seconds = Double(text), seconds.isFinite, seconds >= 0 { return seconds }
        var total: TimeInterval = 0
        var number = ""
        var matched = false
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch.isNumber || ch == "." {
                number.append(ch)
                index = text.index(after: index)
                continue
            }
            guard let value = Double(number) else { return nil }
            let rest = text[index...]
            if rest.hasPrefix("ms") {
                total += value / 1_000
                index = text.index(index, offsetBy: 2)
            } else {
                switch ch {
                case "h": total += value * 3_600
                case "m": total += value * 60
                case "s": total += value
                default: return nil
                }
                index = text.index(after: index)
            }
            number = ""
            matched = true
        }
        return matched && number.isEmpty ? total : nil
    }

    /// Classify a model-call failure.
    public static func disposition(for error: Error) -> RetryDisposition {
        if error is CancellationError { return .fail }
        // A used-up plan window heals by waiting, whatever status it came with (Kimi Code sends some as a 403).
        if usageLimit(for: error) != nil { return .untilAvailable }
        if let llm = error as? LLMError {
            switch llm {
            case .noModel, .unsupported, .overflow:
                return .fail
            case .connection, .sse:
                // Unreachable, or the stream was cut off mid-reply.
                return .untilAvailable
            case .http(let code, let body):
                return disposition(httpStatus: code, body: body)
            case .rejected(let code, _, let body, let permanent):
                // The client knows better than the status code: a Bedrock 404
                // for a model id will not appear by waiting, unlike a
                // self-hosted server that is swapping models.
                return permanent ? .fail : disposition(httpStatus: code, body: body)
            case .throttled(let code, _, let body):
                return disposition(httpStatus: code, body: body)
            }
        }
        if let url = error as? URLError { return disposition(urlCode: url.code) }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return disposition(urlCode: URLError.Code(rawValue: ns.code)) }
        // Socket-level failures (connection reset/refused) that escape URLSession's mapping.
        if ns.domain == NSPOSIXErrorDomain { return .untilAvailable }
        return .fail
    }

    static func disposition(urlCode code: URLError.Code) -> RetryDisposition {
        switch code {
        case .cancelled,
             .badURL, .unsupportedURL,
             .userAuthenticationRequired, .userCancelledAuthentication,
             .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection,
             .fileDoesNotExist, .fileIsDirectory, .noPermissionsToReadFile,
             .dataLengthExceedsMaximum:
            return .fail
        default:
            // timedOut, cannotConnectToHost, networkConnectionLost,
            // notConnectedToInternet, cannotFindHost, dnsLookupFailed,
            // badServerResponse, secureConnectionFailed, resourceUnavailable, …
            return .untilAvailable
        }
    }

    static func disposition(httpStatus code: Int, body: String) -> RetryDisposition {
        switch code {
        case 408, 409, 425, 429, 502, 503, 504, 507, 520...524, 529, 598, 599:
            // Timeout, overloaded, gateway can't reach the model (nginx in
            // front of a server that is down or restarting).
            return .untilAvailable
        case 500:
            return .limited(serverErrorRetries)
        case 404:
            // "The model `x` does not exist" while the Spark swaps models: the
            // route re-resolves between attempts, so this heals itself.
            let lower = body.lowercased()
            if lower.contains("model"),
               lower.contains("not found") || lower.contains("does not exist") || lower.contains("not exist")
                || lower.contains("unknown") || lower.contains("not loaded") || lower.contains("loading") {
                return .untilAvailable
            }
            return .fail
        case 400:
            // A few servers say "still loading" with a 400.
            let lower = body.lowercased()
            if lower.contains("loading model") || lower.contains("model is loading") || lower.contains("model is not loaded")
                || lower.contains("server is starting") || lower.contains("not ready") {
                return .untilAvailable
            }
            return .fail
        default:
            return code >= 500 ? .limited(serverErrorRetries) : .fail
        }
    }

    /// A short, plain reason for the status line ("timed out", "server unreachable").
    public static func reason(for error: Error) -> String {
        if let llm = error as? LLMError {
            if let limit = usageLimit(for: error) {
                switch llm {
                case .throttled(let code, _, _), .http(let code, _), .rejected(let code, _, _, _):
                    return usageReason(limit, status: code)
                default: break
                }
            }
            switch llm {
            case .throttled(let code, _, let body):
                if isQuotaExhausted(body) { return "the usage quota is used up for now (HTTP \(code))" }
                return "the server is limiting requests (HTTP \(code))"
            case .http(let code, let body), .rejected(let code, _, let body, _):
                let snippet = body.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                return snippet.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(snippet.prefix(80))"
            case .sse(let why): return "stream cut off (\(why.prefix(80)))"
            case .connection(let why): return "server unreachable (\(why.prefix(80)))"
            default: return llm.errorDescription ?? "\(llm)"
            }
        }
        let code: URLError.Code?
        if let url = error as? URLError {
            code = url.code
        } else if (error as NSError).domain == NSURLErrorDomain {
            code = URLError.Code(rawValue: (error as NSError).code)
        } else {
            code = nil
        }
        if let code {
            switch code {
            case .timedOut: return "the request timed out"
            case .cannotConnectToHost: return "the server refused the connection"
            case .networkConnectionLost: return "the connection dropped"
            case .notConnectedToInternet: return "no network connection"
            case .cannotFindHost, .dnsLookupFailed: return "the server's address can't be found"
            case .secureConnectionFailed: return "the secure connection failed"
            case .badServerResponse: return "the server sent a bad response"
            default: break
            }
        }
        return error.localizedDescription
    }
}
