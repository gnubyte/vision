import XCTest
@testable import VisionHarnessCore

final class LoopUntilTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }
    private var now: Date {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 12; parts.day = 30
        parts.hour = 16; parts.minute = 0; parts.second = 0
        return calendar.date(from: parts)!
    }

    private func request(_ argument: String) throws -> LoopUntilRequest {
        switch LoopUntilRequest.parse(argument, now: now, calendar: calendar) {
        case .success(let request): return request
        case .failure(let error): throw error
        }
    }

    func testSlashCommandAndCatalog() {
        XCTAssertEqual(SlashCommand.parse(" /loopuntil 45m improve tests "), .loopUntil("45m improve tests"))
        XCTAssertEqual(SlashCommand.parse("/loop-until 18:00 polish"), .loopUntil("18:00 polish"))
        XCTAssertTrue(SlashCommand.catalog.contains { $0.usage.hasPrefix("/loopuntil ") })
        XCTAssertNil(SlashCommand.parse("/loopuntilish 30m nope"))
    }

    func testDurationsCaptureAnAbsoluteDeadline() throws {
        let short = try request("45m improve the tests")
        XCTAssertEqual(short.task, "improve the tests")
        XCTAssertEqual(short.timeExpression, "45m")
        XCTAssertEqual(short.deadline.timeIntervalSince(now), 2_700)
        XCTAssertEqual(short.command, "/loopuntil 45m improve the tests")

        XCTAssertEqual(try request("1h30m polish").deadline.timeIntervalSince(now), 5_400)
        XCTAssertEqual(try request("1h 30m polish").task, "polish")
        XCTAssertEqual(try request("1h 30m polish").deadline.timeIntervalSince(now), 5_400)
        XCTAssertEqual(try request("90s audit").deadline.timeIntervalSince(now), 90)
        XCTAssertEqual(try request("1 hour review").deadline.timeIntervalSince(now), 3_600)
        XCTAssertEqual(try request("1.5h review").deadline.timeIntervalSince(now), 5_400)
        XCTAssertEqual(try request("2 days audit").deadline.timeIntervalSince(now), 172_800)
    }

    func testClockTimesUseTheUsersZoneAndRollPastTimesToTomorrow() throws {
        let future = try request("6:30pm polish the app")
        XCTAssertEqual(calendar.component(.hour, from: future.deadline), 18)
        XCTAssertEqual(calendar.component(.minute, from: future.deadline), 30)
        XCTAssertEqual(calendar.component(.day, from: future.deadline), 30)
        XCTAssertEqual(future.task, "polish the app")

        let tomorrow = try request("15:45 improve overnight")
        XCTAssertEqual(calendar.component(.day, from: tomorrow.deadline), 31)
        XCTAssertEqual(calendar.component(.hour, from: tomorrow.deadline), 15)

        let namedTomorrow = try request("tomorrow 18:15 audit")
        XCTAssertEqual(calendar.component(.day, from: namedTomorrow.deadline), 31)
        XCTAssertEqual(calendar.component(.hour, from: namedTomorrow.deadline), 18)
    }

    func testFullDatesAndISOOffsets() throws {
        let local = try request("2026-12-31 09:30 finish the release")
        XCTAssertEqual(calendar.component(.day, from: local.deadline), 31)
        XCTAssertEqual(calendar.component(.hour, from: local.deadline), 9)
        XCTAssertEqual(local.task, "finish the release")

        let iso = try request("2026-12-31T18:00:00Z check everything")
        XCTAssertEqual(iso.deadline, ISO8601DateFormatter().date(from: "2026-12-31T18:00:00Z"))
        XCTAssertEqual(iso.task, "check everything")
    }

    func testMalformedOrIncompleteCommandsExplainUsage() {
        for argument in ["", "30m", "18:00", "0m test", "-5m test", "soon test", "2026-12-29 18:00 old", "2026-12-29T18:00:00Z old"] {
            switch LoopUntilRequest.parse(argument, now: now, calendar: calendar) {
            case .success(let parsed): XCTFail("unexpected parse: \(parsed) for \(argument)")
            case .failure(let error): XCTAssertTrue(error.message.contains("/loopuntil <duration or time> <task>"))
            }
        }
    }

    func testProtocolRequiresContinuousVerifiedImprovementAndNoEarlyMarkerExit() throws {
        let request = try request("30m improve the parser")
        let kickoff = LoopUntilProtocol.kickoff(request)
        XCTAssertTrue(kickoff.contains(request.task))
        XCTAssertTrue(kickoff.contains("Do not end the loop yourself"))
        XCTAssertTrue(kickoff.contains("find the"))
        XCTAssertTrue(kickoff.contains("Do not manufacture churn"))

        let next = LoopUntilProtocol.continuation(request, round: 3, now: now.addingTimeInterval(600),
                                                  hitIterationLimit: true)
        XCTAssertTrue(next.contains("round 3"))
        XCTAssertTrue(next.contains("20m remaining"))
        XCTAssertTrue(next.contains("step cap"))
        XCTAssertTrue(next.contains("does not"))
        XCTAssertEqual(LoopUntilProtocol.remaining(request.deadline, now: request.deadline.addingTimeInterval(1)), "0s")
    }
}
