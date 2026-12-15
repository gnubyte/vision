import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The shell's caches, orderings and throttles that keep the window smooth while several chats work at once.
@MainActor
final class ShellResponsivenessTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shell-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A transport over its own folders, with chats already on disk (id → (title, updatedAt, rows JSON)).
    private func transport(chats: [(id: String, updatedAt: Double, items: String)] = []) throws -> AppTransport {
        let dir = root.appendingPathComponent("log", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for chat in chats {
            try #"{"session":{"id":"\#(chat.id)","title":"\#(chat.id)","updatedAt":\#(chat.updatedAt)},"items":\#(chat.items)}"#
                .write(to: dir.appendingPathComponent("\(chat.id).json"), atomically: true, encoding: .utf8)
        }
        let config = AppConfig(defaults: UserDefaults(suiteName: "shell-\(UUID().uuidString)")!, secrets: MemorySecretStore())
        let log = ConversationLog(dir: dir)
        log.writeDelay = 0
        return AppTransport(config: config, log: log,
                            queueFile: root.appendingPathComponent("task-queue.json"),
                            skillLocations: SkillLocations(home: root, appSupport: root.appendingPathComponent("support")),
                            vault: CredentialVault(directory: root.appendingPathComponent("vault"), store: MemoryBlobStore()))
    }

    private static let twoRows = #"[{"seq":0,"kind":"user","text":"hi","isError":false,"at":900},{"seq":1,"kind":"assistant","text":"hello","isError":false,"at":901}]"#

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

    // MARK: The session list

    func testResortingAnUnchangedOrderTellsNoOne() throws {
        let transport = try transport(chats: [("a", 2000, "[]"), ("b", 1000, "[]")])
        XCTAssertEqual(transport.sessions.map(\.id), ["a", "b"])
        let told = Flag()
        withObservationTracking { _ = transport.sessions } onChange: { told.set() }
        transport.resortSessions()
        XCTAssertFalse(told.value, "the same order is not a change")
        transport.sessions[1].updatedAt = .now
        transport.resortSessions()
        XCTAssertTrue(told.value)
        XCTAssertEqual(transport.sessions.map(\.id), ["b", "a"])
    }

    func testOpeningAChatKeepsItsDate() throws {
        let transport = try transport(chats: [("new", 3000, "[]"), ("old", 1000, Self.twoRows)])
        let old = try XCTUnwrap(transport.sessions.first { $0.id == "old" })
        let before = old.updatedAt
        transport.hydrate(old)
        XCTAssertEqual(old.entries.count, 2)
        XCTAssertEqual(old.updatedAt, before, "viewing a chat is not activity")
        XCTAssertEqual(transport.sessions.map(\.id), ["new", "old"])
    }

    func testAnyWorkRunningFlipsWithTheWork() async throws {
        let transport = try transport()
        transport.watchAnyWorkRunning()
        let vm = transport.newSession(cwd: nil)
        XCTAssertFalse(transport.anyWorkRunning)
        vm.running = true
        try await waitUntil { transport.anyWorkRunning }
        vm.running = false
        try await waitUntil { !transport.anyWorkRunning }
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out"); return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// A flag an observation callback can raise from wherever it runs.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func set() { lock.lock(); raised = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return raised }
}
