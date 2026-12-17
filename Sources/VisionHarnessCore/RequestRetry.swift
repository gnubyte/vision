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

    public init(enabled: Bool = true,
                delay: @escaping @Sendable (Int) -> TimeInterval = RequestRetry.backoff(attempt:),
                maxFailures: Int? = nil) {
        self.enabled = enabled
        self.delay = delay
        self.maxFailures = maxFailures
    }

    /// Retry transient failures indefinitely with the standard backoff.
    public static let standard = RetryPolicy()
    /// Never retry.
    public static let off = RetryPolicy(enabled: false)

    /// Whether to try again after the `attempt`-th consecutive failure (1-based).
    public func shouldRetry(_ error: Error, attempt: Int) -> Bool {
        guard enabled else { return false }
        switch RequestRetry.disposition(for: error) {
        case .fail: return false
        case .untilAvailable: return true
        case .limited(let n): return attempt <= n
        }
    }
}

public enum RequestRetry {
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
