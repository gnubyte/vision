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
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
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
        let config = AppConfig(defaults: throwawayDefaults("shell").defaults, secrets: MemorySecretStore())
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

    func testToolCallsTouchTheChatsDateAFewTimesAMinuteNotEachTime() {
        let vm = SessionVM(id: "d", title: "T", cwd: nil)
        let recent = Date().addingTimeInterval(-2)
        vm.updatedAt = recent
        vm.startTool(id: "1", name: "bash", preview: "ls")
        vm.finishTool(id: "1", ok: true, summary: "ok", output: nil)
        XCTAssertEqual(vm.updatedAt, recent, "a burst of tool calls leaves the sidebar row alone")
        vm.updatedAt = Date().addingTimeInterval(-60)
        vm.startTool(id: "2", name: "bash", preview: "ls")
        XCTAssertGreaterThan(vm.updatedAt, Date().addingTimeInterval(-1), "a stale date is brought up to date")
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

    // MARK: Opening chats

    /// A chat file big enough to be read in the background.
    private static func longRows(_ count: Int) -> String {
        let filler = String(repeating: "x", count: 400)
        let rows = (0..<count).map { i in
            #"{"seq":\#(i),"kind":"\#(i % 2 == 0 ? "user" : "assistant")","text":"row \#(i) \#(filler)","isError":false,"at":\#(900 + i)}"#
        }
        return "[" + rows.joined(separator: ",") + "]"
    }

    func testALongChatLoadsInTheBackgroundInOneChange() async throws {
        let transport = try transport(chats: [("long", 1000, Self.longRows(600))])
        let vm = try XCTUnwrap(transport.sessions.first { $0.id == "long" })
        if vm.loaded { vm.entries = []; vm.loaded = false; transport.log.release("long") }   // (selected at launch)
        XCTAssertGreaterThan(transport.log.storedFile("long").size, AppTransport.backgroundReadThreshold)
        transport.hydrateAsync(vm)
        XCTAssertFalse(vm.loaded, "the click doesn't wait for the file")
        try await waitUntil { vm.loaded }
        XCTAssertEqual(vm.entries.count, 600)
        XCTAssertEqual(transport.log.itemsInMemory("long")?.count, 600)
    }

    func testABackgroundLoadStepsAsideWhenTheChatWasLoadedMeanwhile() async throws {
        let transport = try transport(chats: [("long", 1000, Self.longRows(600))])
        let vm = try XCTUnwrap(transport.sessions.first { $0.id == "long" })
        if vm.loaded { vm.entries = []; vm.loaded = false; transport.log.release("long") }
        transport.hydrateAsync(vm)
        transport.hydrate(vm)   // a message sent before the read finished
        XCTAssertTrue(vm.loaded)
        vm.note("after")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(vm.entries.count, 601, "nothing replayed twice, nothing added lost")
    }

    func testASmallChatLoadsAtOnce() throws {
        let transport = try transport(chats: [("new", 3000, "[]"), ("small", 1000, Self.twoRows)])
        let vm = try XCTUnwrap(transport.sessions.first { $0.id == "small" })
        transport.hydrateAsync(vm)
        XCTAssertTrue(vm.loaded)
        XCTAssertEqual(vm.entries.count, 2)
    }

    // MARK: The conversation log

    func testRowsOnTheirWayToDiskReadBackWithoutTheFile() throws {
        let dir = root.appendingPathComponent("c")
        let log = ConversationLog(dir: dir)
        log.writeDelay = 0
        log.upsert(id: "a", cwd: nil, title: "A", preset: nil)
        log.recordItem("a", kind: "user", text: "one", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.release("a")   // handed to the writer, dropped from memory
        XCTAssertEqual(log.loadItems("a").map(\.text), ["one"])
        log.flush(wait: true)
        XCTAssertEqual(ConversationLog(dir: dir).loadItems("a").map(\.text), ["one"])
    }

    func testChangingAnUnloadedChatsDetailsKeepsItsRows() throws {
        let dir = root.appendingPathComponent("d")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"session":{"id":"s","title":"T","updatedAt":1000},"items":\#(Self.twoRows)}"#
            .write(to: dir.appendingPathComponent("s.json"), atomically: true, encoding: .utf8)
        let log = ConversationLog(dir: dir)
        log.touch("s", title: "Renamed")   // timeline never loaded
        log.flush(wait: true)
        let again = ConversationLog(dir: dir)
        XCTAssertEqual(again.session("s")?.title, "Renamed")
        XCTAssertEqual(again.loadItems("s").map(\.text), ["hi", "hello"])
    }

    // MARK: Moving between projects

    func testAProjectSeenBeforeComesBackAtOnceAndIsCheckedAgainInTheBackground() async throws {
        let transport = try transport()
        let one = root.appendingPathComponent("one", isDirectory: true)
        let two = root.appendingPathComponent("two", isDirectory: true)
        for folder in [one, two] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let agents = one.appendingPathComponent("AGENTS.md")
        try "first rules".write(to: agents, atomically: true, encoding: .utf8)
        transport.adoptProject(one)
        XCTAssertTrue(transport.projectContext?.instructions.contains { $0.text.contains("first rules") } ?? false)
        transport.adoptProject(two)
        XCTAssertEqual(transport.projectContext?.root, two)
        try "second rules".write(to: agents, atomically: true, encoding: .utf8)
        transport.adoptProject(one)
        XCTAssertEqual(transport.projectContext?.root, one, "the folder is the project at once")
        try await waitUntil { transport.projectContext?.instructions.contains { $0.text.contains("second rules") } ?? false }
    }

    func testReloadProjectContextReadsTheFilesAgainAtOnce() throws {
        let transport = try transport()
        let one = root.appendingPathComponent("one", isDirectory: true)
        try FileManager.default.createDirectory(at: one, withIntermediateDirectories: true)
        let agents = one.appendingPathComponent("AGENTS.md")
        try "first rules".write(to: agents, atomically: true, encoding: .utf8)
        transport.adoptProject(one)
        try "second rules".write(to: agents, atomically: true, encoding: .utf8)
        transport.refreshProjectContext()
        XCTAssertTrue(transport.projectContext?.instructions.contains { $0.text.contains("second rules") } ?? false)
    }

    // MARK: The task queue on disk

    func testQueueChangesAreGatheredAndWrittenOffTheMainThread() async throws {
        let transport = try transport()
        let file = root.appendingPathComponent("task-queue.json")
        transport.queueWriteDelay = 0.05
        transport.queueAdd("one")
        transport.queueAdd("two")
        transport.queueAdd("three")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing written on the spot")
        try await waitUntil { FileManager.default.fileExists(atPath: file.path) }
        AppTransport.waitForQueueWrites()
        let onDisk = try JSONDecoder().decode(TaskQueue.self, from: Data(contentsOf: file))
        XCTAssertEqual(onDisk.tasks.map(\.title), ["one", "two", "three"])
        transport.queueAdd("four")
        transport.flushQueue(wait: true)
        XCTAssertEqual(try JSONDecoder().decode(TaskQueue.self, from: Data(contentsOf: file)).tasks.count, 4)
    }

    // MARK: The automations calendar

    func testCalendarStartsTheWeekWhereTheUserDoes() {
        // A month starting on a Wednesday (weekday 4).
        XCTAssertEqual(AutomationFormat.leadingBlanks(weekdayOfFirst: 4, firstWeekday: 2), 2, "Monday-first")
        XCTAssertEqual(AutomationFormat.leadingBlanks(weekdayOfFirst: 4, firstWeekday: 1), 3, "Sunday-first")
        XCTAssertEqual(AutomationFormat.leadingBlanks(weekdayOfFirst: 1, firstWeekday: 2), 6, "a Sunday 1st, Monday-first")
        var sundayFirst = Calendar(identifier: .gregorian)
        sundayFirst.locale = Locale(identifier: "en_US")
        sundayFirst.firstWeekday = 1
        XCTAssertEqual(AutomationFormat.weekdaySymbols(sundayFirst), ["S", "M", "T", "W", "T", "F", "S"])
        var mondayFirst = sundayFirst
        mondayFirst.firstWeekday = 2
        XCTAssertEqual(AutomationFormat.weekdaySymbols(mondayFirst), ["M", "T", "W", "T", "F", "S", "S"])
    }

    // MARK: Memory

    func testChatsOpenedLongAgoLetTheirTimelinesGo() throws {
        let count = AppTransport.openedChatsKept + 3
        let chats = (0..<count).map { (id: "c\($0)", updatedAt: Double(1000 + $0), items: Self.twoRows) }
        let transport = try transport(chats: chats)
        let ordered = (0..<count).map { i in transport.sessions.first { $0.id == "c\(i)" }! }
        let busy = ordered[1]
        for vm in ordered {
            transport.selectedID = vm.id
            transport.hydrate(vm)
            transport.noteOpened(vm)
            if vm === busy { vm.running = true }
        }
        XCTAssertFalse(ordered[0].loaded, "opened long ago: its timeline went")
        XCTAssertTrue(ordered[0].entries.isEmpty)
        XCTAssertTrue(busy.loaded, "a working chat keeps its timeline")
        XCTAssertTrue(ordered[count - 1].loaded)
        XCTAssertTrue(ordered[count - AppTransport.openedChatsKept].loaded)
        // Opened again, it reads back as it was.
        transport.hydrate(ordered[0])
        XCTAssertEqual(ordered[0].entries.compactMap { $0.message?.text }, ["hi", "hello"])
        busy.running = false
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
