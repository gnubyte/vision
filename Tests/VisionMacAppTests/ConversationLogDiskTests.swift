import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// What the conversation log, the prompt ledger and the task queue cost the disk while many chats run for hours: how
/// much is written, what is coalesced, and what still reads back (older files, missing pieces).
@MainActor
final class ConversationLogDiskTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        PromptHistoryStore.waitForWrites()  // a prompt-history write still queued would put the folder back
        AppTransport.waitForQueueWrites()
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLog(_ name: String = "conversations") -> ConversationLog {
        let log = ConversationLog(dir: root.appendingPathComponent(name, isDirectory: true))
        log.writeDelay = 0
        return log
    }

    /// Tool output that differs per call (so each is its own blob).
    private static func output(_ index: Int, bytes: Int = 20_000) -> String {
        let line = "line \(index): " + String(repeating: "x", count: 70) + "\n"
        return String(repeating: line, count: bytes / line.utf8.count + 1)
    }

    private func recordTurn(_ log: ConversationLog, _ id: String, _ index: Int) {
        log.recordItem(id, kind: "user", text: "do step \(index)", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.recordItem(id, kind: "tool", text: "ran it", toolName: "run_shell_command", argSummary: "make \(index)",
                       output: Self.output(index), isError: false)
        log.recordItem(id, kind: "assistant", text: String(repeating: "done. ", count: 50), toolName: nil, argSummary: nil,
                       output: nil, isError: false)
    }

    // MARK: Bytes written

    func testBytesWrittenPerTurnStayRoughlyConstantAsTheChatGrows() {
        let log = makeLog()
        log.upsert(id: "c", cwd: nil, title: "Long", preset: nil)
        var perTurn: [Int] = []
        for index in 0..<60 {
            let before = log.bytesWritten
            recordTurn(log, "c", index)
            log.flush(wait: true)
            perTurn.append(log.bytesWritten - before)
        }
        let early = perTurn[5..<10].reduce(0, +) / 5
        let late = perTurn[55..<60].reduce(0, +) / 5
        // 60 turns hold 1.2 MB of output; a whole-file rewrite would write all of it every turn by the end.
        XCTAssertLessThan(late, 80_000, "a turn writes its own output and a small file, not every earlier output")
        XCTAssertLessThan(Double(late), Double(early) * 3, "early \(early) bytes a turn, late \(late)")
        let file = log.storedFile("c")
        let main = (try? FileManager.default.attributesOfItem(atPath: file.url.path))?[.size] as? Int ?? 0
        XCTAssertLessThan(main, 100_000, "the chat file itself stays small")
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("c").filter { $0.kind == "tool" }.map(\.output),
                       (0..<60).map { Self.output($0) }, "every output reads back")
    }

    /// Output already written is not hashed again on every later write of the chat: a multi-hour chat holds tens of
    /// megabytes of it, and each write would otherwise run SHA-256 over all of it.
    func testOutputAlreadyWrittenIsNotHashedAgain() {
        let log = makeLog()
        log.upsert(id: "h", cwd: nil, title: "H", preset: nil)
        for index in 0..<20 { recordTurn(log, "h", index) }
        log.flush(wait: true)
        let before = log.hashedBytes
        log.recordItem("h", kind: "notice", text: "one more", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        XCTAssertEqual(log.hashedBytes - before, 0, "nothing new to hash")
        log.recordItem("h", kind: "tool", text: nil, toolName: "run", argSummary: nil, output: Self.output(99), isError: false)
        log.flush(wait: true)
        XCTAssertEqual(log.hashedBytes - before, Self.output(99).utf8.count, "only the new output")
        // Released and read back: the strings are new, so they are hashed once more (and the cache let go of).
        log.release("h")
        log.recordItem("h", kind: "notice", text: "after release", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("h").filter { $0.kind == "tool" }.count, 21)
    }

    func testShortOutputStaysInTheRow() throws {
        let log = makeLog()
        log.upsert(id: "s", cwd: nil, title: "Short", preset: nil)
        log.recordItem("s", kind: "tool", text: nil, toolName: "read_file", argSummary: "a", output: "small", isError: false)
        log.flush(wait: true)
        let json = try String(contentsOf: log.directory.appendingPathComponent("s.json"), encoding: .utf8)
        XCTAssertTrue(json.contains("\"small\""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.directory.appendingPathComponent("s.blobs").path))
    }

    // MARK: Older files, missing pieces

    func testAnOldLogWithInlineOutputStillLoadsAndMovesItsOutputOutOnTheNextWrite() throws {
        let dir = root.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let big = Self.output(1)
        let items: [[String: Any]] = [
            ["seq": 0, "kind": "user", "text": "hi", "isError": false, "at": 900],
            ["seq": 1, "kind": "tool", "toolName": "run", "output": big, "isError": false, "at": 901],
        ]
        let file: [String: Any] = ["session": ["id": "o", "title": "Old", "updatedAt": 1000], "items": items]
        try JSONSerialization.data(withJSONObject: file).write(to: dir.appendingPathComponent("o.json"))

        let log = ConversationLog(dir: dir)
        log.writeDelay = 0
        XCTAssertEqual(log.session("o")?.title, "Old")
        XCTAssertEqual(log.loadItems("o").last?.output, big, "inline output reads as before")
        log.recordItem("o", kind: "notice", text: "later", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        let json = try String(contentsOf: dir.appendingPathComponent("o.json"), encoding: .utf8)
        XCTAssertFalse(json.contains(String(big.prefix(200))), "rewritten with the output beside it")
        XCTAssertEqual(ConversationLog(dir: dir).loadItems("o").map(\.output), [nil, big, nil])
    }

    func testAMissingBlobLeavesANoteNotAFailure() throws {
        let log = makeLog()
        log.upsert(id: "m", cwd: nil, title: "M", preset: nil)
        log.recordItem("m", kind: "tool", text: nil, toolName: "run", argSummary: nil, output: Self.output(2), isError: false)
        log.recordItem("m", kind: "assistant", text: "ok", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        try FileManager.default.removeItem(at: log.directory.appendingPathComponent("m.blobs"))
        let rows = try XCTUnwrap(ConversationLog.readRows(at: log.storedFile("m").url, sessionID: "m"))
        XCTAssertTrue(rows.first?.output?.hasPrefix(ChatBlobs.unavailableNote) ?? false, "\(rows.map(\.output))")
        XCTAssertNil(rows.last?.output)
        XCTAssertEqual(rows.last?.text, "ok", "the rest of the chat is there")
    }

    /// A blob that couldn't be read for a moment (out of file descriptors, a permission glitch) shows the note, but
    /// the chat keeps pointing at it: rewriting the chat, even after a compaction's resync, neither stores the note in
    /// its place nor sweeps the blob away, so the output is back at the next load.
    func testABlobThatCouldNotBeReadForAMomentIsNotLost() throws {
        let log = makeLog()
        log.upsert(id: "t", cwd: nil, title: "T", preset: nil)
        log.recordItem("t", kind: "tool", text: nil, toolName: "run", argSummary: nil, output: Self.output(5), isError: false)
        log.flush(wait: true)
        let blobs = log.directory.appendingPathComponent("t.blobs")
        let blob = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blob.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blob.path) }

        // Read back while the blob can't be opened, then rewritten the way a finished turn does it.
        let reopened = ConversationLog(dir: log.directory)
        reopened.writeDelay = 0
        let rows = reopened.loadItems("t")
        XCTAssertTrue(rows.first?.output?.hasPrefix(ChatBlobs.unavailableNote) ?? false)
        let replayed = rows.map { row -> LogItemRow in
            // A resync rebuilds the rows from the model's transcript: only the text survives, not the row itself.
            LogItemRow(sessionID: "t", seq: row.seq, kind: row.kind, text: row.text, toolName: row.toolName,
                       argSummary: row.argSummary, output: row.output.map { String($0) }, isError: row.isError, at: row.at)
        }
        reopened.resync("t", rows: replayed)
        reopened.recordItem("t", kind: "notice", text: "later", toolName: nil, argSummary: nil, output: nil, isError: false)
        reopened.flush(wait: true)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blob.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path), "not swept")
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("t").first?.output, Self.output(5))
    }

    func testAnUnreadableFileIsSetAsideNotWrittenOver() async throws {
        let log = makeLog()
        log.upsert(id: "u", cwd: nil, title: "U", preset: nil)
        log.recordItem("u", kind: "user", text: "first", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        log.release("u")
        try await Task.sleep(nanoseconds: 50_000_000)   // (the finished write reaches the log: the file is what's read)
        let url = log.storedFile("u").url
        try Data("not json".utf8).write(to: url)
        log.recordItem("u", kind: "user", text: "second", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        let aside = try FileManager.default.contentsOfDirectory(atPath: log.directory.path).filter { $0.hasPrefix("u.json.unreadable-") }
        XCTAssertEqual(aside.count, 1)
        let kept = try XCTUnwrap(aside.first)
        XCTAssertEqual(try String(contentsOf: log.directory.appendingPathComponent(kept), encoding: .utf8), "not json")
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("u").map(\.text), ["second"])
    }

    /// Set aside twice within the same second: the second copy gets a name of its own rather than failing the move
    /// (which would have let the write after it go over the file).
    func testASecondUnreadableFileInTheSameSecondIsSetAsideToo() async throws {
        let log = makeLog()
        log.upsert(id: "v", cwd: nil, title: "V", preset: nil)
        let url = log.storedFile("v").url
        for round in 0..<2 {
            log.recordItem("v", kind: "user", text: "round \(round)", toolName: nil, argSummary: nil, output: nil, isError: false)
            log.flush(wait: true)
            log.release("v")
            log.waitForQueuedWrites()
            try await Task.sleep(nanoseconds: 50_000_000)   // (the finished write reaches the log: the file is what's read)
            try Data("broken \(round)".utf8).write(to: url)
            _ = log.loadItems("v")
        }
        log.recordItem("v", kind: "user", text: "last", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        let aside = try FileManager.default.contentsOfDirectory(atPath: log.directory.path).filter { $0.hasPrefix("v.json.unreadable-") }
        let kept = try aside.map { try String(contentsOf: log.directory.appendingPathComponent($0), encoding: .utf8) }
        XCTAssertEqual(Set(kept), ["broken 0", "broken 1"])
    }

    // MARK: Coalescing

    func testWritesWaitingForTheDiskKeepOnlyTheNewestSnapshot() throws {
        let log = makeLog()
        log.upsert(id: "a", cwd: nil, title: "A", preset: nil)
        log.flush(wait: true)
        let before = log.encodeCount
        let release = log.holdWrites()
        for index in 0..<25 {
            log.recordItem("a", kind: "user", text: "message \(index)", toolName: nil, argSummary: nil, output: nil, isError: false)
            log.flush()
        }
        XCTAssertEqual(log.itemsInMemory("a")?.count, 25)
        release()
        log.flush(wait: true)
        XCTAssertEqual(log.encodeCount - before, 1, "one write for 25 saves made while the disk was busy")
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("a").last?.text, "message 24")
    }

    func testDetailsChangedWhileRowsWaitKeepTheRows() {
        let log = makeLog()
        log.upsert(id: "d", cwd: nil, title: "D", preset: nil)
        log.flush(wait: true)
        let release = log.holdWrites()
        log.recordItem("d", kind: "user", text: "kept", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.release("d")   // rows handed to the writer, dropped from memory
        log.touch("d", title: "Renamed")
        log.flush()
        release()
        log.flush(wait: true)
        let again = ConversationLog(dir: log.directory)
        XCTAssertEqual(again.session("d")?.title, "Renamed")
        XCTAssertEqual(again.loadItems("d").map(\.text), ["kept"])
    }

    func testARunningTurnGathersChangesLongerAndItsEndWritesThem() async throws {
        let log = makeLog()
        log.writeDelay = 0.05
        log.upsert(id: "r", cwd: nil, title: "R", preset: nil)
        // About 600 KB of rows in the file itself (text stays in the rows, and 60 rows are too few to seal any): the
        // turn's writes wait over a second.
        for index in 0..<60 {
            log.recordItem("r", kind: "assistant", text: "\(index) " + String(repeating: "y", count: 10_000),
                           toolName: nil, argSummary: nil, output: nil, isError: false)
        }
        log.flush(wait: true)
        try await Task.sleep(nanoseconds: 50_000_000)   // (the write's size reaches the log)
        log.beginTurn("r")
        let before = log.encodeCount
        log.recordItem("r", kind: "user", text: "during", toolName: nil, argSummary: nil, output: nil, isError: false)
        try await Task.sleep(nanoseconds: 400_000_000)
        log.waitForQueuedWrites()
        XCTAssertEqual(log.encodeCount - before, 0, "still gathering")
        log.endTurn("r")
        log.waitForQueuedWrites()
        XCTAssertEqual(log.encodeCount - before, 1, "the turn's end writes at once")
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("r").last?.text, "during")
    }

    func testAChatNotRunningKeepsTheShortDelay() async throws {
        let log = makeLog()
        log.writeDelay = 0.05
        log.upsert(id: "n", cwd: nil, title: "N", preset: nil)
        for index in 0..<60 {
            log.recordItem("n", kind: "assistant", text: "\(index) " + String(repeating: "y", count: 10_000),
                           toolName: nil, argSummary: nil, output: nil, isError: false)
        }
        log.flush(wait: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        let before = log.encodeCount
        log.recordItem("n", kind: "user", text: "idle", toolName: nil, argSummary: nil, output: nil, isError: false)
        try await Task.sleep(nanoseconds: 400_000_000)
        log.waitForQueuedWrites()
        XCTAssertEqual(log.encodeCount - before, 1)
    }

    // MARK: Quitting

    func testTheQuitFlushWritesEveryChatAndTheLedger() throws {
        let log = makeLog()
        log.writeDelay = 600
        for id in ["q1", "q2", "q3"] {
            log.upsert(id: id, cwd: nil, title: id, preset: nil)
            recordTurn(log, id, 7)
        }
        let ledgerFile = root.appendingPathComponent("prompt-history.json")
        let ledger = PromptHistoryStore(fileURL: ledgerFile, writeDelay: 600)
        ledger.add(.init(chatID: "q1", chatTitle: "q1", mode: .chat, text: "do step 7"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.directory.appendingPathComponent("q1.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerFile.path))

        log.flush(wait: true)
        PromptHistoryStore.waitForWrites()

        let again = ConversationLog(dir: log.directory)
        for id in ["q1", "q2", "q3"] {
            XCTAssertEqual(again.loadItems(id).map(\.kind), ["user", "tool", "assistant"])
            XCTAssertEqual(again.loadItems(id)[1].output, Self.output(7))
        }
        XCTAssertEqual(PromptHistoryStore(fileURL: ledgerFile).count, 1)
    }

    // MARK: The ledger

    func testLedgerChangesAreGatheredAndTheNewestWins() throws {
        let file = root.appendingPathComponent("ledger/prompt-history.json")
        let ledger = PromptHistoryStore(fileURL: file, writeDelay: 0.2)
        for index in 0..<30 {
            ledger.add(.init(chatID: "c", chatTitle: "T", mode: .chat, text: "p\(index)", turnID: "t\(index)"))
        }
        ledger.finish(turnID: "t29", outcome: .stopped, duration: 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing written on the spot")
        ledger.flush()
        let reloaded = PromptHistoryStore(fileURL: file)
        XCTAssertEqual(reloaded.count, 30)
        XCTAssertEqual(reloaded.all.last?.duration, 4)
    }

    /// Each write is the whole ledger: a big one gathers longer, so twenty busy chats don't rewrite megabytes every
    /// second and a half.
    func testABigLedgerGathersChangesLonger() throws {
        let file = root.appendingPathComponent("prompt-history.json")
        let ledger = PromptHistoryStore(fileURL: file, writeDelay: 1.5)
        XCTAssertEqual(ledger.currentGatherDelay, 1.5)
        for index in 0..<3_000 {
            ledger.add(.init(chatID: "c\(index % 20)", chatTitle: "Chat \(index % 20)", mode: .chat,
                             text: "prompt \(index): " + String(repeating: "w", count: 200), turnID: "t\(index)"))
        }
        ledger.flush()
        let size = (try FileManager.default.attributesOfItem(atPath: file.path))[.size] as? Int ?? 0
        XCTAssertGreaterThan(size, 600_000)
        XCTAssertGreaterThan(ledger.currentGatherDelay, 5, "a ledger of \(size) bytes waits longer between writes")
        XCTAssertLessThanOrEqual(ledger.currentGatherDelay, PromptHistoryStore.maxGatherDelay)
        // Read back at the next launch, it starts out gathering longer too.
        XCTAssertGreaterThan(PromptHistoryStore(fileURL: file, writeDelay: 1.5).currentGatherDelay, 5)
        XCTAssertEqual(PromptHistoryStore(fileURL: file, writeDelay: 0).currentGatherDelay, 0, "tests that write at once")
    }

    func testAnUnreadableLedgerIsSetAside() throws {
        let file = root.appendingPathComponent("prompt-history.json")
        try Data("{broken".utf8).write(to: file)
        let ledger = PromptHistoryStore(fileURL: file, writeDelay: 0)
        XCTAssertEqual(ledger.count, 0)
        ledger.add(.init(chatID: "c", chatTitle: "T", mode: .chat, text: "new"))
        ledger.flush()
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("prompt-history.unreadable-") }, "\(names)")
    }

    func testALedgerThatCantBeWrittenSaysSo() throws {
        // A file where the folder should be: the write fails.
        let blocker = root.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let ledger = PromptHistoryStore(fileURL: blocker.appendingPathComponent("prompt-history.json"), writeDelay: 0)
        let reported = expectation(description: "reported")
        ledger.onWriteError = { _ in reported.fulfill() }
        ledger.add(.init(chatID: "c", chatTitle: "T", mode: .chat, text: "x"))
        ledger.flush()
        wait(for: [reported], timeout: 2)
    }

    // MARK: Deleting, archiving

    func testDeletingAChatTakesItsBlobsAndSidecar() throws {
        let log = makeLog()
        log.upsert(id: "x", cwd: nil, title: "X", preset: nil)
        recordTurn(log, "x", 1)
        log.flush(wait: true)
        let blobs = log.directory.appendingPathComponent("x.blobs")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blobs.path))
        log.delete("x")
        log.flush(wait: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: log.directory.path), [])
    }

    func testARowRecordedAfterDeleteKeepsNothing() {
        let log = makeLog()
        log.upsert(id: "g", cwd: nil, title: "G", preset: nil)
        log.delete("g")
        log.recordItem("g", kind: "notice", text: "Stopped.", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.updateLast("g", kind: "notice") { $0.text = "x" }
        XCTAssertNil(log.itemsInMemory("g"))
    }

    func testCompactionSweepsOutputNoRowNamesAnyMore() throws {
        let log = makeLog()
        log.upsert(id: "w", cwd: nil, title: "W", preset: nil)
        recordTurn(log, "w", 1)
        recordTurn(log, "w", 2)
        log.flush(wait: true)
        let blobs = log.directory.appendingPathComponent("w.blobs")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count, 2)
        let kept = Array(log.loadItems("w").suffix(3)).enumerated().map { index, row -> LogItemRow in
            var row = row
            row.seq = index
            return row
        }
        log.resync("w", rows: kept)
        log.flush(wait: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count, 1)
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("w")[1].output, Self.output(2))
    }

    // MARK: Sealed runs

    /// A chat's own answers and short tool output stay in its rows, so with output in blobs alone a long chat's file
    /// still grew with every row, and each save of a multi-hour chat rewrote all of it (the soak test measured the
    /// bytes written per turn rising in a straight line). Older rows are sealed in write-once runs instead.
    private func recordShortTurns(_ log: ConversationLog, _ id: String, _ range: Range<Int>) {
        for index in range {
            log.recordItem(id, kind: "user", text: "prompt \(index)", toolName: nil, argSummary: nil, output: nil, isError: false)
            log.recordItem(id, kind: "assistant", text: String(repeating: "answer \(index). ", count: 60), toolName: nil,
                           argSummary: nil, output: nil, isError: false)
        }
    }

    func testOlderRowsAreSealedSoAWriteStaysSmallHoweverLongTheChat() throws {
        let log = makeLog()
        log.upsert(id: "s", cwd: nil, title: "Sealed", preset: nil)
        recordShortTurns(log, "s", 0..<1_000)   // 2,000 rows, ~1.7 MB of text
        log.flush(wait: true)
        let url = log.storedURL("s")
        let size = { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0 }
        XCTAssertLessThan(size(), 300_000, "only the newest rows are in the file itself")
        let before = log.bytesWritten
        let encodesBefore = log.encodeCount
        log.recordItem("s", kind: "notice", text: "one more", toolName: nil, argSummary: nil, output: nil, isError: false)
        log.flush(wait: true)
        XCTAssertLessThan(log.bytesWritten - before, 300_000, "one more row doesn't rewrite the chat's history")
        XCTAssertEqual(log.encodeCount - encodesBefore, 1)
        let reread = ConversationLog(dir: log.directory).loadItems("s")
        XCTAssertEqual(reread.count, 2_001)
        XCTAssertEqual(reread.map(\.seq), Array(0..<2_001))
        XCTAssertEqual(reread[0].text, "prompt 0")
        XCTAssertEqual(reread[1_999].text, String(repeating: "answer 999. ", count: 60))
        XCTAssertEqual(reread.last?.text, "one more")
    }

    func testASealedRunIsWrittenOnceAndTheNewestRowsStillChange() throws {
        let log = makeLog()
        log.upsert(id: "u", cwd: nil, title: "U", preset: nil)
        recordShortTurns(log, "u", 0..<200)
        log.flush(wait: true)
        let blobs = log.directory.appendingPathComponent("u.blobs")
        let runs = try FileManager.default.contentsOfDirectory(atPath: blobs.path).count
        XCTAssertEqual(runs, ConversationLog.sealableRuns(400))
        // The answer getting its footer is in the newest rows, never in a run.
        log.updateLast("u", kind: "assistant") { $0.text = "edited" }
        log.flush(wait: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count, runs, "no run rewritten")
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("u").last?.text, "edited")
        // Details only (the timeline released): the runs stay named.
        log.release("u")
        log.touch("u", title: "Renamed")
        log.flush(wait: true)
        XCTAssertEqual(ConversationLog(dir: log.directory).loadItems("u").count, 400)
    }

    func testCompactionReplacesTheRunsAndSweepsTheOldOnes() throws {
        let log = makeLog()
        log.upsert(id: "r", cwd: nil, title: "R", preset: nil)
        recordShortTurns(log, "r", 0..<400)
        log.flush(wait: true)
        let kept = Array(log.loadItems("r").suffix(500)).enumerated().map { index, row -> LogItemRow in
            var row = row
            row.seq = index
            return row
        }
        log.resync("r", rows: kept)
        log.flush(wait: true)
        let blobs = log.directory.appendingPathComponent("r.blobs")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count,
                       ConversationLog.sealableRuns(500), "the runs of the old rows are gone")
        let reread = ConversationLog(dir: log.directory).loadItems("r")
        XCTAssertEqual(reread.map(\.text), kept.map(\.text))
    }

    func testAMissingSealedRunMakesTheChatUnreadableNotShorter() async throws {
        let log = makeLog()
        log.upsert(id: "m", cwd: nil, title: "M", preset: nil)
        recordShortTurns(log, "m", 0..<300)
        log.flush(wait: true)
        let blobs = log.directory.appendingPathComponent("m.blobs")
        let first = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: blobs.path).first)
        try FileManager.default.removeItem(at: blobs.appendingPathComponent(first))
        XCTAssertNil(ConversationLog.readRows(at: log.storedURL("m"), sessionID: "m"),
                     "a chat with a gap isn't shown as if it were whole")
    }

    func testArchiveAndChatSearchReadSealedRows() async throws {
        let log = makeLog()
        let archive = ChatArchive(directory: root.appendingPathComponent("archive"))
        log.upsert(id: "q", cwd: nil, title: "Q", preset: nil)
        log.recordItem("q", kind: "user", text: "remember the wombat-quasar", toolName: nil, argSummary: nil,
                       output: nil, isError: false)
        recordShortTurns(log, "q", 0..<300)
        log.flush(wait: true)
        let search = await SearchChatsTool(directory: log.directory)
            .execute(args: #"{"query":"wombat-quasar"}"#, in: ToolContext(
                workspace: root, policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root),
                client: OpenAIClient(profile: ProviderProfile(kind: .openAICompat, name: "none",
                                                              baseURL: "http://127.0.0.1:9/v1", model: "none")),
                registry: ToolRegistry.standard()))
        XCTAssertTrue(search.output.contains("wombat-quasar"), search.output)
        archive.archive("q", from: log, reason: "done")
        await archive.pendingWrite?.value
        let chat = try XCTUnwrap(archive.chats.first { $0.id == "q" })
        XCTAssertTrue(ChatArchive.transcript(of: chat).contains("wombat-quasar"), "the archive's copy has the oldest rows")
        XCTAssertEqual(ChatArchive.search("wombat-quasar", in: archive.chats).map(\.id), ["q"])
        XCTAssertNotNil(archive.restore("q", into: log))
        XCTAssertEqual(log.loadItems("q").count, 601, "a restored chat keeps its runs")
        log.flush(wait: true)
    }

    func testArchivingAndRestoringCarryTheOutput() async throws {
        let log = makeLog()
        let archive = ChatArchive(directory: root.appendingPathComponent("archive"))
        log.upsert(id: "z", cwd: nil, title: "Z", preset: nil)
        recordTurn(log, "z", 3)
        archive.archive("z", from: log, reason: "done")   // not written yet: the archive writes it first
        await archive.pendingWrite?.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.directory.appendingPathComponent("z.blobs").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.directory.appendingPathComponent("z.blobs").path))
        XCTAssertNotNil(archive.restore("z", into: log))
        XCTAssertEqual(log.loadItems("z")[1].output, Self.output(3))
        log.flush(wait: true)
    }

    func testArchiveThenDeleteForeverAtOnceLeavesNothing() async throws {
        let log = makeLog()
        let archive = ChatArchive(directory: root.appendingPathComponent("archive"))
        log.upsert(id: "f", cwd: nil, title: "F", preset: nil)
        recordTurn(log, "f", 4)
        archive.archive("f", from: log, reason: "done")
        archive.deleteForever("f")
        await archive.pendingWrite?.value
        log.flush(wait: true)
        let left = try FileManager.default.contentsOfDirectory(atPath: archive.directory.path)
        XCTAssertEqual(left, [], "the move waited for, then removed")
    }

    func testAMoveThatFailsLeavesTheChatWithTheLiveOnes() async throws {
        let log = makeLog()
        let folder = root.appendingPathComponent("archive")
        let archive = ChatArchive(directory: folder)
        // The archive folder replaced by a file: the move can't land.
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        log.upsert(id: "k", cwd: nil, title: "K", preset: nil)
        recordTurn(log, "k", 6)
        archive.archive("k", from: log, reason: "done")
        XCTAssertNil(log.session("k"), "forgotten at once")
        await archive.pendingWrite?.value
        XCTAssertEqual(log.session("k")?.title, "K", "taken back")
        XCTAssertFalse(archive.chats.contains { $0.id == "k" })
        XCTAssertEqual(log.loadItems("k")[1].output, Self.output(6))
        log.flush(wait: true)
    }

    // MARK: Launch

    func testLaunchListsChatsFromTheirSidecarUntilTheFileChanges() throws {
        let log = makeLog()
        log.upsert(id: "l", cwd: nil, title: "Listed", preset: nil)
        log.flush(wait: true)
        let meta = log.directory.appendingPathComponent("l.meta")
        XCTAssertTrue(FileManager.default.fileExists(atPath: meta.path))
        // The sidecar is what's read: a title changed only there shows.
        let edited = try String(contentsOf: meta, encoding: .utf8).replacingOccurrences(of: "Listed", with: "Sidecar")
        try edited.write(to: meta, atomically: true, encoding: .utf8)
        XCTAssertEqual(ConversationLog(dir: log.directory).session("l")?.title, "Sidecar")
        // The chat file changed since (another build, a crash between the two writes): the file wins.
        try #"{"session":{"id":"l","title":"From the file","updatedAt":1000},"items":[]}"#
            .write(to: log.directory.appendingPathComponent("l.json"), atomically: true, encoding: .utf8)
        let reopened = ConversationLog(dir: log.directory)
        XCTAssertEqual(reopened.session("l")?.title, "From the file")
        reopened.flush(wait: true)   // (its sidecar is written again on the I/O queue)
        XCTAssertEqual(ConversationLog(dir: log.directory).session("l")?.title, "From the file")
    }

    // MARK: The task queue

    private func transport() throws -> AppTransport {
        let dir = root.appendingPathComponent("log", isDirectory: true)
        let config = AppConfig(defaults: throwawayDefaults("disk").defaults, secrets: MemorySecretStore())
        return AppTransport(config: config, log: ConversationLog(dir: dir),
                            queueFile: root.appendingPathComponent("task-queue.json"),
                            skillLocations: SkillLocations(home: root, appSupport: root.appendingPathComponent("support")),
                            vault: CredentialVault(directory: root.appendingPathComponent("vault"), store: MemoryBlobStore()))
    }

    func testQueueAttachmentsAreWrittenAsReferencesAndReadBack() throws {
        let picture = Data((0..<60_000).map { UInt8($0 % 251) })
        let first = try transport()
        first.queueAdd("with a picture", attachments: [MessageAttachment(kind: .image, name: "shot.png", data: picture)])
        first.flushQueue(wait: true)
        let onDisk = try Data(contentsOf: root.appendingPathComponent("task-queue.json"))
        XCTAssertLessThan(onDisk.count, 10_000, "no base64 copy of the picture in the queue file")
        let second = try transport()
        XCTAssertEqual(second.queue.tasks.first?.attachments?.first?.data, picture)
        XCTAssertEqual(second.queue.tasks.first?.attachments?.first?.name, "shot.png")

        // Its kept copy gone: left out, with a note, never sent as a marker.
        try FileManager.default.removeItem(at: root.appendingPathComponent("support/attachments"))
        let third = try transport()
        XCTAssertNil(third.queue.tasks.first?.attachments)
        XCTAssertTrue(third.queue.tasks.first?.log.last?.text.contains("shot.png") ?? false)
    }

    /// The kept copy removed while the app runs (the attachments folder cleared by hand): the next write of the queue
    /// keeps it again rather than pointing at a file that is gone.
    func testAKeptAttachmentRemovedWhileRunningIsKeptAgainOnTheNextWrite() throws {
        let picture = Data((0..<50_000).map { UInt8(($0 * 7) % 251) })
        let first = try transport()
        first.queueAdd("with a picture", attachments: [MessageAttachment(kind: .image, name: "again.png", data: picture)])
        first.flushQueue(wait: true)
        try FileManager.default.removeItem(at: root.appendingPathComponent("support/attachments"))
        first.queueAdd("another task")
        first.flushQueue(wait: true)
        let second = try transport()
        XCTAssertEqual(second.queue.tasks.first?.attachments?.first?.data, picture)
    }

    func testFinishedTasksBeyondTheNewestTwoHundredMoveToTheHistoryFile() throws {
        let transport = try transport()
        var queue = TaskQueue()
        for index in 0..<205 {
            var task = QueueTask(title: "task \(index)", status: .complete)
            task.finishedAt = Date(timeIntervalSince1970: 1_000 + Double(index))
            queue.appendTask(task)
        }
        queue.appendTask(QueueTask(title: "still queued"))
        transport.queue = queue
        transport.flushQueue(wait: true)
        XCTAssertEqual(transport.queue.tasks.count, 201)
        XCTAssertEqual(transport.queue.tasks.first?.title, "task 5", "the oldest went")
        let history = try String(contentsOf: root.appendingPathComponent("task-queue.history.jsonl"), encoding: .utf8)
        let lines = history.split(separator: "\n")
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(try JSONDecoder().decode(QueueTask.self, from: Data(lines[0].utf8)).title, "task 0")
        let onDisk = try JSONDecoder().decode(TaskQueue.self, from: Data(contentsOf: root.appendingPathComponent("task-queue.json")))
        XCTAssertEqual(onDisk.tasks.count, 201)
    }

    // MARK: Loading a released chat for a turn

    func testAnAwaitedLoadReadsALongChatOffTheMainThread() async throws {
        let transport = try transport()
        let vm = transport.newSession(cwd: nil, select: false)
        for index in 0..<40 { recordTurn(transport.log, vm.id, index) }
        transport.log.flush(wait: true)
        transport.log.release(vm.id)
        vm.entries = []
        vm.loaded = false
        XCTAssertGreaterThan(transport.log.storedFile(vm.id).size, AppTransport.backgroundReadThreshold,
                             "the kept output counts toward the size")
        await transport.hydrateAwaited(vm)
        XCTAssertTrue(vm.loaded)
        XCTAssertEqual(vm.entries.filter { $0.tool != nil }.count, 40)
    }
}
