import Foundation

/// How a turn's answer came out of the model: how many tokens it wrote, how fast it wrote them, how long the first
/// one took, and how long the whole turn ran. Shown in a small footer under the reply and kept with it in the chat's
/// log.
public struct GenerationStats: Codable, Hashable, Sendable {
    /// Every token the model wrote over the turn's model calls (reasoning and tool-call arguments included).
    public var outputTokens: Int
    /// True when every call's count came from the server (`usage.completion_tokens`); false when at least one was
    /// estimated from the text (about four characters a token).
    public var tokensReported: Bool
    /// Decode speed: tokens written per second between each call's first streamed token and the end of its stream.
    /// Nil when nothing streamed over a measurable stretch (a server that sends the whole answer at once).
    public var tokensPerSecond: Double?
    /// From the request going out to the first streamed token, on the first call that streamed anything.
    public var timeToFirstToken: TimeInterval?
    /// The whole turn, tools and all.
    public var duration: TimeInterval

    public init(outputTokens: Int, tokensReported: Bool, tokensPerSecond: Double?,
                timeToFirstToken: TimeInterval?, duration: TimeInterval) {
        self.outputTokens = outputTokens
        self.tokensReported = tokensReported
        self.tokensPerSecond = tokensPerSecond
        self.timeToFirstToken = timeToFirstToken
        self.duration = duration
    }

    /// "412 tokens · 38.2 tok/s · first token 0.8s · 12.4s" — the footer's one line. An estimated count reads "~412".
    public var summary: String {
        var parts = ["\(tokensReported ? "" : "~")\(outputTokens.formatted()) token\(outputTokens == 1 ? "" : "s")"]
        if let rate = tokensPerSecond { parts.append(String(format: "%.1f tok/s", rate)) }
        if let first = timeToFirstToken { parts.append("first token \(Self.seconds(first))") }
        parts.append(Self.seconds(duration))
        return parts.joined(separator: " · ")
    }

    /// The footer's tooltip: what each figure means.
    public var explanation: String {
        var lines = ["\(outputTokens.formatted()) output tokens"
                     + (tokensReported ? " (reported by the server)" : " (estimated from the text — the server didn't report usage)")]
        if let rate = tokensPerSecond {
            lines.append(String(format: "%.1f tokens a second while generating (first streamed token to the end of each reply)", rate))
        }
        if let first = timeToFirstToken { lines.append("\(Self.seconds(first)) until the first token arrived") }
        lines.append("\(Self.seconds(duration)) for the whole turn, tools included")
        return lines.joined(separator: "\n")
    }

    /// "0.8s", "12.4s", "2m 05s".
    public static func seconds(_ value: TimeInterval) -> String {
        let value = max(0, value)
        if value < 60 { return String(format: "%.1fs", value) }
        let whole = Int(value.rounded())
        return String(format: "%dm %02ds", whole / 60, whole % 60)
    }
}

/// Times a run's model calls as they stream, to produce `GenerationStats`.
///
/// A run is one or more model calls with tool work between them. Each call is timed from its first streamed token
/// to the end of its stream — the stream ends once the model has written its last token, tool-call arguments
/// included — and only those stretches count toward the decode speed, so the time tools take never drags the rate
/// down. A call that streamed nothing (the answer arrived in one piece, or held only tool calls) still adds its
/// tokens to the total, but not to the rate, since there is no stretch to divide by.
public struct GenerationMeter: Sendable {
    private let start: Date
    private var callStart: Date?
    private var callFirstToken: Date?
    private var callCharacters = 0
    private var callTimeToFirstToken: TimeInterval?

    private var timeToFirstToken: TimeInterval?
    private var outputTokens = 0
    private var allReported = true
    private var calls = 0
    private var timedTokens = 0
    private var timedSeconds: TimeInterval = 0

    /// Stretches shorter than this are a burst, not a measurement.
    static let shortestStretch: TimeInterval = 0.05

    public init(start: Date = .now) {
        self.start = start
    }

    /// A request is going out.
    public mutating func callStarted(at time: Date = .now) {
        callStart = time
        callFirstToken = nil
        callCharacters = 0
        callTimeToFirstToken = nil
    }

    /// A chunk of text or reasoning streamed in.
    public mutating func streamed(_ chunk: String, at time: Date = .now) {
        guard !chunk.isEmpty else { return }
        if callFirstToken == nil {
            callFirstToken = time
            if let callStart { callTimeToFirstToken = max(0, time.timeIntervalSince(callStart)) }
        }
        callCharacters += chunk.count
    }

    /// The call failed and will be tried again: what it streamed doesn't count.
    public mutating func callFailed() {
        callStart = nil
        callFirstToken = nil
        callCharacters = 0
        callTimeToFirstToken = nil
    }

    /// The call's stream ended. `usage` is what the server reported for this call, if anything; `extraCharacters`
    /// is text the model wrote that didn't stream (tool-call arguments), for the estimate.
    public mutating func callFinished(usage: LLMUsage?, extraCharacters: Int = 0, at time: Date = .now) {
        let tokens: Int
        if let reported = usage?.completionTokens, reported > 0 {
            tokens = reported
        } else {
            tokens = max(0, (callCharacters + extraCharacters) / 4)
            if tokens > 0 || usage == nil { allReported = false }
        }
        outputTokens += tokens
        calls += 1
        if timeToFirstToken == nil { timeToFirstToken = callTimeToFirstToken }
        if let first = callFirstToken {
            let stretch = time.timeIntervalSince(first)
            if stretch >= Self.shortestStretch, tokens > 1 {
                // The first token arrived at `first`: the stretch covers the ones after it.
                timedTokens += tokens - 1
                timedSeconds += stretch
            }
        }
        callStart = nil
        callFirstToken = nil
        callCharacters = 0
        callTimeToFirstToken = nil
    }

    /// What the run came to, as of `end`. Nil when no call finished.
    public func stats(end: Date = .now) -> GenerationStats? {
        guard calls > 0 else { return nil }
        let rate = timedSeconds > 0 && timedTokens > 0 ? Double(timedTokens) / timedSeconds : nil
        return GenerationStats(outputTokens: outputTokens, tokensReported: allReported, tokensPerSecond: rate,
                               timeToFirstToken: timeToFirstToken, duration: max(0, end.timeIntervalSince(start)))
    }
}
