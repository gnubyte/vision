import XCTest
@testable import VisionHarnessCore

/// A plan's used-up usage window (Kimi Code's five-hour limit and its weekly twin) is waited out until it resets,
/// and the turn carries on by itself — rather than failing, or polling every 30 seconds for five hours.
final class UsageLimitTests: XCTestCase {
    /// Kimi Code's wording, as its CLI and other tools log it.
    let kimiFiveHour = #"{"error":{"type":"rate_limit_error","message":"You've reached your 5-hour usage limit. Your quota will reset when the current 5-hour window ends. Check https://www.kimi.com/settings/subscription?tab=quota"}}"#
    let kimiWeekly = #"{"error":{"message":"You've reached your weekly (7-day) usage limit."}}"#
    let now = Date(timeIntervalSince1970: 1_797_800_000)

    func testKimiFiveHourLimitIsRecognisedAndProbedEveryFewMinutes() {
        let limit = RequestRetry.usageLimit(in: kimiFiveHour, now: now)
        XCTAssertEqual(limit, .init(window: .fiveHour, resetsIn: nil))
        XCTAssertEqual(limit?.wait, RequestRetry.fiveHourProbe)
        // As the client turns it into a throttle, and as the engine waits on it.
        guard case .throttled(429, let wait?, _)? = OpenAIClient.throttle(status: 429, headers: [:], body: kimiFiveHour, now: now) else {
            return XCTFail("a used-up five-hour window is a throttle")
        }
        XCTAssertEqual(wait, RequestRetry.fiveHourProbe)
        let error = LLMError.throttled(status: 429, retryAfter: wait, body: kimiFiveHour)
        XCTAssertEqual(RequestRetry.disposition(for: error), .untilAvailable)
        XCTAssertEqual(RequestRetry.hint(for: error), RequestRetry.fiveHourProbe)
        XCTAssertTrue(RetryPolicy.standard.shouldRetry(error, attempt: 500), "waited out for as long as it takes")
    }

    func testKimiWeeklyLimit() {
        let limit = RequestRetry.usageLimit(for: LLMError.http(429, kimiWeekly), now: now)
        XCTAssertEqual(limit?.window, .weekly)
        XCTAssertEqual(limit?.wait, RequestRetry.weeklyProbe)
    }

    /// Kimi Code sends some of these as a 403, which used to end the turn at once.
    func testAUsageLimitSentAs403IsWaitedOutToo() {
        let error = LLMError.http(403, kimiFiveHour)
        XCTAssertEqual(RequestRetry.disposition(for: error), .untilAvailable)
        XCTAssertTrue(RetryPolicy.standard.shouldRetry(error, attempt: 1))
        // An ordinary 403 still fails.
        XCTAssertEqual(RequestRetry.disposition(for: LLMError.http(403, "only available for Coding Agents")), .fail)
        XCTAssertEqual(RequestRetry.disposition(for: LLMError.http(403, "forbidden")), .fail)
    }

    func testANamedResetTimeIsWaitedForPastTheHourCap() {
        // Three hours off, as a JSON field…
        let body = #"{"error":{"message":"5-hour usage limit reached","reset_at":"\#(iso(now.addingTimeInterval(3 * 3_600)))"}}"#
        let limit = RequestRetry.usageLimit(in: body, now: now)
        XCTAssertEqual(limit?.resetsIn ?? 0, 3 * 3_600, accuracy: 1)
        XCTAssertEqual(limit?.wait ?? 0, 3 * 3_600 + RequestRetry.resetGrace, accuracy: 1)
        guard case .throttled(429, let wait?, _)? = OpenAIClient.throttle(status: 429, headers: [:], body: body, now: now) else {
            return XCTFail("throttle")
        }
        XCTAssertGreaterThan(wait, RequestRetry.longestHint, "not cut to an hour")
        XCTAssertEqual(RequestRetry.hint(for: LLMError.throttled(status: 429, retryAfter: wait, body: body)) ?? 0,
                       3 * 3_600 + RequestRetry.resetGrace, accuracy: 2)
        // …as epoch seconds and milliseconds…
        let epoch = now.addingTimeInterval(600).timeIntervalSince1970
        XCTAssertEqual(RequestRetry.resetTime(in: #"{"resets_at": \#(Int(epoch))}"#, now: now) ?? 0, 600, accuracy: 1)
        XCTAssertEqual(RequestRetry.resetTime(in: #"{"error":{"resetAt": \#(Int(epoch * 1000))}}"#, now: now) ?? 0, 600, accuracy: 1)
        // …as seconds to wait…
        XCTAssertEqual(RequestRetry.resetTime(in: #"{"retry_after": 7200}"#, now: now), 7_200)
        // …and in the prose.
        XCTAssertEqual(RequestRetry.resetTime(in: "Usage limit reached. Resets in 3h 12m.", now: now), 3 * 3_600 + 12 * 60)
        XCTAssertEqual(RequestRetry.resetTime(in: "quota used up, try again in 2 hours 5 minutes", now: now), 2 * 3_600 + 5 * 60)
        XCTAssertEqual(RequestRetry.resetTime(in: "Your quota resets at \(iso(now.addingTimeInterval(1_800)))", now: now) ?? 0,
                       1_800, accuracy: 1)
        XCTAssertNil(RequestRetry.resetTime(in: "Your quota will reset when the current 5-hour window ends.", now: now),
                     "\"5-hour\" is the window's length, not the time left")
    }

    func testAMonthOffResetIsCappedAtAWeek() {
        let limit = RequestRetry.UsageLimit(window: .weekly, resetsIn: 40 * 86_400)
        XCTAssertEqual(limit.wait, RequestRetry.longestUsageWait)
    }

    func testPerMinuteLimitsAreNotUsageWindows() {
        XCTAssertNil(RequestRetry.usageLimit(in: "Rate limit exceeded: too many requests per minute"))
        XCTAssertNil(RequestRetry.usageLimit(in: #"{"error":{"message":"Your account request reached max request: 3, please try again after 1 seconds","type":"rate_limit_reached_error"}}"#))
        XCTAssertNil(RequestRetry.usageLimit(for: LLMError.http(500, kimiFiveHour)), "only refusals count")
    }

    func testTheSettingOffEndsTheTurnAtOnce() {
        var policy = RetryPolicy.standard
        policy.waitsOutUsageLimits = false
        XCTAssertFalse(policy.shouldRetry(LLMError.http(429, kimiFiveHour), attempt: 1))
        XCTAssertTrue(policy.shouldRetry(LLMError.http(503, ""), attempt: 1), "other failures still retry")
    }

    func testTheStatusLineSaysItIsPausedAndWhy() {
        let reason = RequestRetry.reason(for: LLMError.http(429, kimiFiveHour))
        XCTAssertTrue(reason.contains("5-hour usage limit"), reason)
        XCTAssertTrue(RequestRetry.isUsageReason(reason))
        XCTAssertFalse(RequestRetry.isUsageReason(RequestRetry.reason(for: LLMError.http(503, ""))))
        let named = RequestRetry.usageReason(.init(window: .fiveHour, resetsIn: 3 * 3_600 + 60), status: 429)
        XCTAssertTrue(named.contains("resets in 3h 1m"), named)
        XCTAssertEqual(RequestRetry.spoken(42), "42s")
        XCTAssertEqual(RequestRetry.spoken(2 * 86_400 + 3 * 3_600), "2d 3h")
    }

    /// The engine waits the usage window out and then finishes the turn by itself.
    func testTheEngineWaitsAndCarriesOn() async throws {
        let client = LimitedThenAnswering(body: kimiFiveHour, refusals: 2)
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        var config = EngineConfig(maxIterations: 3, toolTimeout: 5, model: "kimi-for-coding")
        config.retry = RetryPolicy(delay: { _ in 0 })
        let engine = Engine(client: client, registry: ToolRegistry(tools: []), systemPrompt: "system", config: config,
                            workspace: root, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true })
        let waits = WaitLog()
        // The real wait is minutes; the test only checks what the engine asked for, so it waits no time.
        let result = try await RequestRetry.$sleepOverride.withValue({ seconds in waits.add(seconds) }) {
            try await engine.run(messages: [], userText: "go", sink: { _ in })
        }
        XCTAssertEqual(result.finalText, "picked up again")
        XCTAssertEqual(client.calls, 3)
        XCTAssertEqual(waits.all.count, 2)
        XCTAssertTrue(waits.all.allSatisfy { $0 >= RequestRetry.fiveHourProbe }, "\(waits.all)")
    }

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// Refuses with a usage-limit body a few times, then answers.
private final class LimitedThenAnswering: LLMClient, @unchecked Sendable {
    let body: String
    private let lock = NSLock()
    private var left: Int
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }

    init(body: String, refusals: Int) {
        self.body = body
        self.left = refusals
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        lock.lock()
        count += 1
        let refuse = left > 0
        if refuse { left -= 1 }
        lock.unlock()
        let body = self.body
        return AsyncThrowingStream { continuation in
            if refuse {
                continuation.finish(throwing: LLMError.throttled(status: 429, retryAfter: RequestRetry.fiveHourProbe, body: body))
            } else {
                continuation.yield(.text("picked up again"))
                continuation.yield(.done(calls: [], finish: "stop", usage: nil))
                continuation.finish()
            }
        }
    }

    func listModels() async throws -> [String] { [] }
}

private final class WaitLog: @unchecked Sendable {
    private let lock = NSLock()
    private var waits: [TimeInterval] = []
    var all: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return waits }
    func add(_ seconds: TimeInterval) { lock.lock(); waits.append(seconds); lock.unlock() }
}
