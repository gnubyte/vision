import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The shell's caches, orderings and throttles that keep the window smooth while several chats work at once.
@MainActor
final class ShellResponsivenessTests: XCTestCase {

    // MARK: Sidebar ordering

    func testRunningFirstIsAStablePartition() {
        let items = [("a", false), ("b", true), ("c", false), ("d", true), ("e", false)]
        let ordered = SidebarLayout.runningFirst(items, isRunning: { $0.1 }).map(\.0)
        XCTAssertEqual(ordered, ["b", "d", "a", "c", "e"], "working first, each part in its own order")
    }

    func testGroupsComeInTheOrderOfTheirFirstItem() {
        let items = [("x", "p2"), ("y", "p1"), ("z", "p2"), ("w", "")]
        let groups = SidebarLayout.grouped(items, key: { $0.1 })
        XCTAssertEqual(groups.map(\.key), ["p2", "p1", ""])
        XCTAssertEqual(groups[0].items.map(\.0), ["x", "z"])
    }

    func testRelativeLabel() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        XCTAssertEqual(SidebarLayout.relativeLabel(now.addingTimeInterval(-10), now: now), "just now")
        XCTAssertEqual(SidebarLayout.relativeLabel(now.addingTimeInterval(-300), now: now), "5m ago")
        XCTAssertEqual(SidebarLayout.relativeLabel(now.addingTimeInterval(-7_200), now: now), "2h ago")
        XCTAssertEqual(SidebarLayout.relativeLabel(now.addingTimeInterval(-90_000), now: now), "yesterday")
        XCTAssertFalse(SidebarLayout.relativeLabel(now.addingTimeInterval(-900_000), now: now).contains("ago"))
    }

    func testTreeIndentLinesRowsUpUnderTheFolderIcon() {
        XCTAssertEqual(SidebarLayout.treeIndent, SidebarLayout.chevronWidth + SidebarLayout.chevronSpacing)
    }

    // MARK: Session state kept as it changes

    func testProjectKeyIsStandardizedAndFollowsTheFolder() {
        let vm = SessionVM(id: "k", title: "T", cwd: "/tmp/a/../b")
        XCTAssertEqual(vm.projectKey, "/tmp/b")
        vm.cwd = "/tmp/c"
        XCTAssertEqual(vm.projectKey, "/tmp/c", "a new folder is worked out again")
        vm.cwd = nil
        XCTAssertEqual(vm.projectKey, "")
    }

    func testRunningToolNameFollowsToolsInFlight() {
        let vm = SessionVM(id: "t", title: "T", cwd: nil)
        vm.running = true
        XCTAssertNil(vm.runningToolName)
        vm.startTool(id: "1", name: "read_file", preview: "a")
        vm.startTool(id: "2", name: "bash", preview: "ls")
        XCTAssertEqual(vm.runningToolName, "bash")
        XCTAssertEqual(vm.runningToolName, vm.runningTool?.name)
        vm.finishTool(id: "2", ok: true, summary: "ok", output: nil)
        XCTAssertEqual(vm.runningToolName, "read_file", "the one still in flight")
        vm.finishTool(id: "1", ok: true, summary: "ok", output: nil)
        XCTAssertNil(vm.runningToolName)
        vm.startTool(id: "3", name: "grep", preview: "x")
        vm.running = false
        XCTAssertNil(vm.runningToolName, "a turn that ended leaves nothing in flight")
    }
}
