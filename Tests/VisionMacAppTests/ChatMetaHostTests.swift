import XCTest
@testable import VisionMacApp
import VisionHarnessCore

/// Times, reply footers and the changed-files panel on the app's side: what the log keeps, what a chat rebuilds
/// when it loads, and what the panel lists.
@MainActor
final class ChatMetaHostTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("meta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: The log

    func testAnOlderLogWithoutTimesStillLoadsAndShowsNoTime() throws {
        let dir = root.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"session":{"id":"old","title":"Old","updatedAt":1000},"items":[{"seq":0,"kind":"user","text":"hi","isError":false}]}"#
            .write(to: dir.appendingPathComponent("old.json"), atomically: true, encoding: .utf8)
        let log = ConversationLog(dir: dir)
        XCTAssertTrue(log.unreadableFiles.isEmpty)
        XCTAssertNil(log.session("old")?.startedAt, "no time to start from: none is made up")
        let row = try XCTUnwrap(log.loadItems("old").first)
        XCTAssertEqual(row.text, "hi")
        XCTAssertNil(TranscriptStamp.known(row.at))

        // Written back, the row still has no time (not the placeholder date).
        log.writeDelay = 0
        log.touch("old")
        log.flush(wait: true)
        let raw = try String(contentsOf: dir.appendingPathComponent("old.json"), encoding: .utf8)
        XCTAssertFalse(raw.contains("\"at\""), raw)
    }

    func testARowWithExtrasThisBuildCannotReadStillLoadsTheChat() throws {
        let dir = root.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A later build's edit operation, and a footer missing keys this build needs.
        try #"""
        {"session":{"id":"newer","title":"Newer","updatedAt":1000},"items":[
          {"seq":0,"kind":"user","text":"go","isError":false,"at":900},
          {"seq":1,"kind":"tool","text":"ok","toolName":"edit","isError":false,"at":901,
           "edits":[{"path":"/a","operation":"renamed"},{"path":"/b","operation":"modified","added":1,"removed":0}]},
          {"seq":2,"kind":"assistant","text":"done","isError":false,"at":902,"stats":{"outputTokens":5}}]}
        """#.write(to: dir.appendingPathComponent("newer.json"), atomically: true, encoding: .utf8)
        let log = ConversationLog(dir: dir)
        XCTAssertTrue(log.unreadableFiles.isEmpty)
        let rows = log.loadItems("newer")
        XCTAssertEqual(rows.map(\.text), ["go", "ok", "done"])
        XCTAssertEqual(rows[1].edits?.map(\.path), ["/b"], "only the edit this build can't read drops")
        XCTAssertNil(rows[2].stats)
    }

    func testAGuardianRoundTripKeepsFootersEditsAndSteering() throws {
        let vm = SessionVM(id: "g", title: "G", cwd: nil, preset: .workspaceWrite)
        let at = Date(timeIntervalSince1970: 5_000)
        let stats = GenerationStats(outputTokens: 7, tokensReported: true, tokensPerSecond: 3, timeToFirstToken: 1, duration: 2)
        let edit = FileEdit(path: "/x.swift", operation: .modified, added: 2, removed: 1)
        vm.entries = [
            ChatEntry(at: at, kind: .message(.init(role: .user, text: "do it"))),
            ChatEntry(at: at, kind: .message(.init(role: .user, text: "also this", steer: .read))),
            ChatEntry(at: at, kind: .tool(.init(name: "apply_patch", preview: "", summary: "ok", output: nil, isOk: true, edits: [edit]))),
            ChatEntry(at: at, kind: .message(.init(role: .assistant, text: "done", stats: stats))),
        ]
        let payload = GuardianSettings.chatJSON(vm)
        let transport = AppTransport(config: AppConfig(defaults: throwawayDefaults("meta").defaults,
                                                         secrets: MemorySecretStore()), log: ConversationLog(dir: root.appendingPathComponent("log")),
                                     queueFile: root.appendingPathComponent("q.json"),
                                     skillLocations: SkillLocations(home: root, appSupport: root),
                                     vault: CredentialVault(directory: root.appendingPathComponent("vault"), store: MemoryBlobStore()))
        GuardianSettings.restoreChat(id: "g2", title: "G", updatedAt: at, payload: payload, transport: transport)
        let rows = transport.log.loadItems("g")
        XCTAssertEqual(rows.map(\.steered), [false, true, false, false])
        XCTAssertEqual(rows[2].edits, [edit])
        XCTAssertEqual(rows[3].stats, stats)
        XCTAssertEqual(transport.log.session("g")?.startedAt, at)
    }

    func testStartTimeComesFromTheFirstRowForFilesThatPredateIt() throws {
        let dir = root.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"session":{"id":"s","title":"T","updatedAt":5000},"items":[{"seq":0,"kind":"user","text":"hi","isError":false,"at":4000}]}"#
            .write(to: dir.appendingPathComponent("s.json"), atomically: true, encoding: .utf8)
        let log = ConversationLog(dir: dir)
        XCTAssertEqual(log.session("s")?.startedAt, Date(timeIntervalSinceReferenceDate: 4000))
    }

    func testANewChatRecordsWhenItStarted() {
        let log = ConversationLog(dir: root.appendingPathComponent("c"))
        log.upsert(id: "n", cwd: nil, title: "New chat", preset: nil)
        let started = try? XCTUnwrap(log.session("n")?.startedAt)
        XCTAssertNotNil(started)
        XCTAssertLessThan(abs(started?.timeIntervalSinceNow ?? 99), 5)
    }

    func testFootersAndEditsSurviveARelaunch() throws {
        let dir = root.appendingPathComponent("conversations")
        let log = ConversationLog(dir: dir)
        log.writeDelay = 0
        log.upsert(id: "c", cwd: "/repo", title: "Work", preset: nil)
        log.recordItem("c", kind: "user", text: "go", toolName: nil, argSummary: nil, output: nil, isError: false)
        let edit = FileEdit(path: "/repo/a.swift", operation: .modified, added: 3, removed: 1)
        log.recordItem("c", kind: "tool", text: "Edited", toolName: "edit", argSummary: "a.swift", output: "Edited",
                       isError: false, edits: [edit])
        log.recordItem("c", kind: "assistant", text: "Done.", toolName: nil, argSummary: nil, output: nil, isError: false)
        let stats = GenerationStats(outputTokens: 120, tokensReported: true, tokensPerSecond: 40,
                                    timeToFirstToken: 0.5, duration: 9)
        log.updateLast("c", kind: "assistant") { $0.stats = stats }
        log.flush(wait: true)

        let reopened = ConversationLog(dir: dir)
        let rows = reopened.loadItems("c")
        XCTAssertEqual(rows.first { $0.kind == "tool" }?.edits, [edit])
        XCTAssertEqual(rows.first { $0.kind == "assistant" }?.stats, stats)
        XCTAssertNotNil(TranscriptStamp.known(rows.first?.at))

        // A turn with no answer of its own leaves the earlier turn's footer alone.
        reopened.writeDelay = 0
        reopened.recordItem("c", kind: "user", text: "again", toolName: nil, argSummary: nil, output: nil, isError: false)
        let other = GenerationStats(outputTokens: 7, tokensReported: true, tokensPerSecond: nil, timeToFirstToken: nil,
                                    duration: 1)
        reopened.updateLast("c", kind: "assistant") { $0.stats = other }
        XCTAssertEqual(reopened.loadItems("c").first { $0.kind == "assistant" }?.stats, stats)
    }

    func testLogRowsCarryFootersAndEdits() {
        let edit = FileEdit(path: "/r/x", operation: .created, added: 1, removed: 0)
        let stats = GenerationStats(outputTokens: 1, tokensReported: true, tokensPerSecond: nil, timeToFirstToken: nil, duration: 1)
        let entries = [
            ChatEntry(kind: .message(.init(role: .user, text: "hi"))),
            ChatEntry(kind: .tool(.init(name: "write_file", preview: "x", isOk: true, edits: [edit]))),
            ChatEntry(kind: .message(.init(role: .assistant, text: "ok", stats: stats))),
        ]
        let rows = AppTransport.logRows(for: entries, sessionID: "s")
        XCTAssertEqual(rows[1].edits, [edit])
        XCTAssertNil(rows[0].edits)
        XCTAssertEqual(rows[2].stats, stats)
    }

    // MARK: The session's file edits

    func testFinishedFileToolsFeedThePanelPerPrompt() {
        let vm = SessionVM(id: "s", title: "t", cwd: "/repo")
        vm.appendMessage(.user, "first")
        let firstPrompt = vm.latestPromptID
        vm.noteToolCalls([ToolCall(id: "c1", name: "write_file", arguments: #"{"file_path":"a.txt","content":"1\n2\n"}"#),
                          ToolCall(id: "c2", name: "read_file", arguments: #"{"file_path":"a.txt"}"#)])
        vm.startTool(id: "c1", name: "write_file", preview: "a.txt")
        vm.noteFileChanges([FileChange(URL(fileURLWithPath: "/repo/a.txt"), .created)])
        vm.finishTool(id: "c1", ok: true, summary: "Wrote", output: "Wrote")
        let edits = vm.finishFileEdits(toolID: "c1", name: "write_file", ok: true, output: "Wrote")
        XCTAssertEqual(edits, [FileEdit(path: "/repo/a.txt", operation: .created, added: 2, removed: 0)])
        XCTAssertEqual(vm.entries.last?.tool?.edits, edits)
        // A read touches nothing.
        vm.startTool(id: "c2", name: "read_file", preview: "a.txt")
        XCTAssertTrue(vm.finishFileEdits(toolID: "c2", name: "read_file", ok: true, output: "1 | 1").isEmpty)

        vm.appendMessage(.user, "second")
        vm.noteToolCalls([ToolCall(id: "c3", name: "run_shell_command", arguments: #"{"command":"rm b.txt"}"#)])
        vm.startTool(id: "c3", name: "run_shell_command", preview: "rm b.txt")
        vm.finishFileEdits(toolID: "c3", name: "run_shell_command", ok: true, output: "")
        // A failed call changes nothing.
        vm.noteToolCalls([ToolCall(id: "c4", name: "run_shell_command", arguments: #"{"command":"rm c.txt"}"#)])
        vm.startTool(id: "c4", name: "run_shell_command", preview: "rm c.txt")
        vm.finishFileEdits(toolID: "c4", name: "run_shell_command", ok: false, output: "Error: no")

        XCTAssertEqual(ChangedFilesPanel.rows(for: vm, scope: .latest).map(\.path), ["/repo/b.txt"])
        XCTAssertEqual(Set(ChangedFilesPanel.rows(for: vm, scope: .whole).map(\.path)), ["/repo/a.txt", "/repo/b.txt"])
        XCTAssertEqual(vm.fileEdits.first?.promptID, firstPrompt)
        XCTAssertEqual(ChangedFilesPanel.totals(ChangedFilesPanel.rows(for: vm, scope: .whole)), "2 files · +2 −0")
    }

    func testAFailedCallStillCountsWhatItReportsItself() {
        // A subagent that was stopped half way: the call failed, and what it had written by then is there.
        let vm = SessionVM(id: "s", title: "t", cwd: "/repo")
        vm.appendMessage(.user, "go")
        vm.startTool(id: "c1", name: "agent", preview: "look")
        vm.noteFileChanges([FileChange(URL(fileURLWithPath: "/repo/a.txt"), .created)])
        vm.finishTool(id: "c1", ok: false, summary: "Error", output: "Error: cancelled by user.")
        let edits = vm.finishFileEdits(toolID: "c1", name: "agent", ok: false, output: "Error: cancelled by user.")
        XCTAssertEqual(edits, [FileEdit(path: "/repo/a.txt", operation: .created)])
        // Kept on its row, so it is still counted when the timeline is read back.
        vm.rebuildFileEdits()
        XCTAssertEqual(vm.fileEdits.map(\.edit), edits)
    }

    func testAChatWithoutAProjectResolvesPathsInTheFolderItIsGiven() {
        let vm = SessionVM(id: "s", title: "t", cwd: nil)
        vm.appendMessage(.user, "go")
        vm.noteToolCalls([ToolCall(id: "c1", name: "run_shell_command", arguments: #"{"command":"touch a.txt"}"#)])
        vm.startTool(id: "c1", name: "run_shell_command", preview: "touch a.txt")
        let edits = vm.finishFileEdits(toolID: "c1", name: "run_shell_command", ok: true, output: "", base: "/scratch")
        XCTAssertEqual(edits, [FileEdit(path: "/scratch/a.txt", operation: .created)])
    }

    func testRebuildingFromALoadedTimelineKeepsPromptsApart() {
        let vm = SessionVM(id: "s", title: "t", cwd: "/repo")
        vm.appendMessage(.user, "one")
        vm.addFinishedTool(id: "log-1", name: "edit", preview: "a.swift", summary: "Edited", output: "Edited", ok: true,
                           at: .now, edits: [FileEdit(path: "/repo/a.swift", operation: .modified, added: 1, removed: 1)])
        vm.appendMessage(.user, "two")
        // A row from before edits were kept: its preview still says which file.
        vm.addFinishedTool(id: "log-3", name: "write_file", preview: "b.swift", summary: "Wrote", output: "Wrote", ok: true, at: .now)
        vm.addFinishedTool(id: "log-4", name: "edit", preview: "c.swift", summary: "Error", output: "Error: x", ok: false, at: .now)
        vm.fileEdits = []
        vm.rebuildFileEdits()
        XCTAssertEqual(vm.fileEdits.count, 2)
        XCTAssertEqual(ChangedFilesPanel.rows(for: vm, scope: .latest).map(\.path), ["/repo/b.swift"])
        XCTAssertEqual(ChangedFilesPanel.rows(for: vm, scope: .whole).count, 2)
    }

    func testAMessageSentMidTurnStaysPartOfThatTurnAfterARelaunch() throws {
        let dir = root.appendingPathComponent("conversations")
        let log = ConversationLog(dir: dir)
        log.writeDelay = 0
        log.upsert(id: "c", cwd: "/repo", title: "Work", preset: nil)
        log.recordItem("c", kind: "user", text: "go", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.recordItem("c", kind: "tool", text: "Edited", toolName: "edit", argSummary: "a.swift", output: "Edited",
                       isError: false, edits: [FileEdit(path: "/repo/a.swift", operation: .modified, added: 1, removed: 1)])
        log.recordItem("c", kind: "user", text: "also b", toolName: nil, argSummary: nil, output: nil, isError: false,
                       steered: true)
        log.flush(wait: true)
        let raw = try String(contentsOf: dir.appendingPathComponent("c.json"), encoding: .utf8)
        XCTAssertEqual(raw.components(separatedBy: "\"steered\"").count - 1, 1, "only the mid-turn message is marked")

        let rows = ConversationLog(dir: dir).loadItems("c")
        XCTAssertEqual(rows.map(\.steered), [false, false, true])

        // Replayed, it reads as read mid-turn and the turn's edits stay under the prompt that started it.
        let vm = SessionVM(id: "c", title: "Work", cwd: "/repo")
        vm.appendMessage(.user, "go")
        vm.addFinishedTool(id: "log-1", name: "edit", preview: "a.swift", summary: "Edited", output: "Edited", ok: true,
                           at: .now, edits: rows[1].edits ?? [])
        vm.appendReadSteer("also b", at: .now)
        vm.rebuildFileEdits()
        XCTAssertEqual(ChangedFilesPanel.rows(for: vm, scope: .latest).map(\.path), ["/repo/a.swift"])
        XCTAssertEqual(AppTransport.logRows(for: vm.entries, sessionID: "c").map(\.steered), [false, false, true])
    }

    func testStatsLandOnTheAnswer() {
        let vm = SessionVM(id: "s", title: "t", cwd: nil)
        vm.appendMessage(.user, "q")
        let answer = vm.appendMessage(.assistant, "a")
        let stats = GenerationStats(outputTokens: 3, tokensReported: true, tokensPerSecond: 12, timeToFirstToken: 0.2, duration: 1)
        vm.setStats(stats, on: answer)
        XCTAssertEqual(vm.entries.last?.message?.stats, stats)
        XCTAssertEqual(vm.currentAnswerID, answer)
    }

    // MARK: Diffs

    func testTheDiffPopoverReadsWhatGitSays() async {
        let file = root.appendingPathComponent("a.txt").path
        FileManager.default.createFile(atPath: file, contents: Data("x\n".utf8))
        let top = root.path
        let result = await ChangedFileDiff.load(file) { _, args, _ in
            switch args.first {
            case "rev-parse": return (0, top)
            case "diff": return (0, "diff --git a/a.txt b/a.txt\n@@ -1 +1 @@\n-old\n+x\n")
            default: return (0, "")
            }
        }
        XCTAssertEqual(result, .lines(["diff --git a/a.txt b/a.txt", "@@ -1 +1 @@", "-old", "+x"]))

        let outside = await ChangedFileDiff.load(file) { _, _, _ in (128, "fatal: not a git repository") }
        if case .message = outside {} else { XCTFail("expected a message outside a repository") }
    }
}
