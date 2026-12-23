import XCTest
@testable import VisionHarnessCore

/// The order of a fan-out, worked out before anything starts.
final class DelegatePlanTests: XCTestCase {
    private let policy = PermissionPolicy(preset: .workspaceWrite, workspaceRoot: URL(fileURLWithPath: "/tmp/vision-plan"))

    private func files(_ names: String...) -> [ClaimPath] {
        names.compactMap { ClaimPath.reserving($0, policy: policy) }
    }

    private func make(after: [[Int]], files: [[ClaimPath]]? = nil) throws -> DelegatePlan {
        try DelegatePlan.make(after: after, files: files ?? after.map { _ in [] }).get()
    }

    /// Tasks by number, as the model sees them.
    private func numbers(_ value: Any?, task: Int = 3) -> [Int]? {
        let names = ["api", "Write the docs", "tests"]
        guard case .success(let places) = DelegatePlan.after(from: value, task: task - 1, names: names) else { return nil }
        return places.map { $0 + 1 }
    }

    private func problem(_ value: Any?, task: Int = 3) -> String {
        guard case .failure(let problem) = DelegatePlan.after(from: value, task: task - 1, names: ["api", "docs", "tests"]) else { return "" }
        return problem.message
    }

    func testTasksThatShareAFileWaitForEachOtherInTheOrderGiven() throws {
        let plan = try make(after: [[], [], []], files: [files("src/a.ts"), files("docs/"), files("src/*.ts", "docs/x.md")])
        XCTAssertEqual(plan.behind, [[], [], [0, 1]])
        XCTAssertEqual(plan.turn(of: 0, ended: [nil, nil, nil]), .start)
        XCTAssertEqual(plan.turn(of: 1, ended: [nil, nil, nil]), .start)
        XCTAssertEqual(plan.turn(of: 2, ended: [true, nil, nil]), .wait)
        XCTAssertEqual(plan.turn(of: 2, ended: [false, false, nil]), .start, "it only had to wait: it needs nothing from them")
    }

    /// The first may only run after the third: sharing a file mustn't make them wait for each other.
    func testAfterDecidesTheOrderOfTasksThatShareAFile() throws {
        let shared = files("src/a.ts")
        let plan = try make(after: [[2], [], []], files: [shared, shared, shared])
        XCTAssertEqual(plan.after, [[2], [], []])
        XCTAssertEqual(plan.behind, [[], [0], []])
        // 3, then 1, then 2.
        XCTAssertEqual((0..<3).map { plan.turn(of: $0, ended: [nil, nil, nil]) }, [.wait, .wait, .start])
        XCTAssertEqual((0..<2).map { plan.turn(of: $0, ended: [nil, nil, true]) }, [.start, .wait])
        XCTAssertEqual(plan.turn(of: 1, ended: [true, nil, true]), .start)
    }

    func testATaskIsSkippedOnlyWhenNothingCameOfAnyItNeeds() throws {
        let plan = try make(after: [[], [], [0, 1]])
        XCTAssertEqual(plan.turn(of: 2, ended: [false, nil, nil]), .wait)
        XCTAssertEqual(plan.turn(of: 2, ended: [false, true, nil]), .start)
        XCTAssertEqual(plan.turn(of: 2, ended: [false, false, nil]), .skip)
    }

    func testACircleIsAnErrorThatNamesIt() {
        guard case .failure(let problem) = DelegatePlan.make(after: [[], [2], [3], [1]], files: [[], [], [], []]) else {
            return XCTFail("a circle has no order")
        }
        XCTAssertTrue(problem.message.contains("2 → 3 → 4 → 2"), problem.message)
    }

    func testAfterIsReadHoweverItIsSent() {
        XCTAssertEqual(numbers([1, 2]), [1, 2])
        XCTAssertEqual(numbers(1), [1])
        XCTAssertEqual(numbers(2.0), [2])
        XCTAssertEqual(numbers("1"), [1])
        XCTAssertEqual(numbers("1, 2"), [1, 2])
        XCTAssertEqual(numbers("[1, 2]"), [1, 2])
        XCTAssertEqual(numbers(["1", 2, "1"] as [Any]), [1, 2])
        XCTAssertEqual(numbers("task 2"), [2])
        XCTAssertEqual(numbers(["#1", "Task 2"]), [1, 2])
        XCTAssertEqual(numbers("write the docs"), [2])
        XCTAssertEqual(numbers(["API"]), [1])
        XCTAssertEqual(numbers(nil), [])
        XCTAssertEqual(numbers(NSNull()), [])
        XCTAssertEqual(numbers(""), [])
        XCTAssertEqual(numbers([Int]()), [])
    }

    func testABadNumberIsAnErrorThatSaysWhatIsWrong() {
        XCTAssertTrue(problem([4]).contains("there is no task 4"), problem([4]))
        XCTAssertTrue(problem(0).contains("there is no task 0"), problem(0))
        XCTAssertTrue(problem([3]).contains("task 3 comes after itself"), problem([3]))
        XCTAssertTrue(problem("the first one").contains("numbers of other tasks"), problem("the first one"))
        XCTAssertTrue(problem([1.5]).contains("numbers of other tasks"), problem([1.5]))
        XCTAssertTrue(problem(Int.min).contains("there is no task"), problem(Int.min))
    }
}
