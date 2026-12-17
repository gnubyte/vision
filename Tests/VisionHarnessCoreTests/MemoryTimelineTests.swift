import XCTest
@testable import VisionHarnessCore

final class MemoryTimelineTests: XCTestCase {
    private var dir: URL!
    private var memory: HarnessMemory!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mem-tl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        memory = HarnessMemory(appSupport: dir)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    func testSavedMemoriesComeNewestFirstWithTheirTimeAndChat() throws {
        try memory.setUp()
        memory.append("Prefers tabs.", durable: true, at: date("2026-12-14T09:00:00Z"),
                      source: MemorySource(chatID: "chat-a", chatTitle: "Editor setup"))
        memory.append("Working on the parser.", durable: false, at: date("2026-12-15T10:30:00Z"),
                      source: MemorySource(chatID: "chat-b", chatTitle: "Parser"))
        memory.append("Deploys on Fridays.", durable: true, at: date("2026-12-15T11:00:00Z"))

        let entries = memory.timeline()
        XCTAssertEqual(entries.map(\.text), ["Deploys on Fridays.", "Working on the parser.", "Prefers tabs."])
        XCTAssertTrue(entries.allSatisfy(\.exactTime))
        XCTAssertEqual(entries[0].at, date("2026-12-15T11:00:00Z"))
        XCTAssertNil(entries[0].source)
        XCTAssertEqual(entries[1].source?.chatTitle, "Parser")
        XCTAssertFalse(entries[1].durable)
        XCTAssertEqual(entries[2].source?.chatID, "chat-a")
        XCTAssertTrue(entries[2].durable)
    }

    func testOlderLinesWithoutRecordsStillShow() throws {
        try FileManager.default.createDirectory(at: memory.memoryDirectory, withIntermediateDirectories: true)
        try """
        # Harness memory

        What the harness knows, one line per fact.

        -
        - [2026-01-31] Old dated fact.
        - Hand-written fact with no stamp.
        - [imported 2026-02-01] Brought over from OpenClaw.
        """.write(to: memory.memoryFile, atomically: true, encoding: .utf8)
        try "# 2026-03-05\n\n- \n- A log line with no stamp.\n".write(
            to: memory.memoryDirectory.appendingPathComponent("2026-03-05.md"), atomically: true, encoding: .utf8)

        let entries = memory.timeline()
        XCTAssertEqual(entries.map(\.text), ["A log line with no stamp.", "Brought over from OpenClaw.",
                                             "Old dated fact.", "Hand-written fact with no stamp."])
        XCTAssertEqual(entries[0].day, "2026-03-05", "a daily log's lines take its day")
        XCTAssertTrue(entries[1].imported)
        XCTAssertFalse(entries[2].exactTime)
        XCTAssertNil(entries[3].at, "undated lines come last")
        XCTAssertNil(entries[3].day)
    }

    func testEditKeepsTheStampAndDeleteRemovesTheLine() throws {
        try memory.setUp()
        memory.append("Uses zsh.", durable: true, at: date("2026-12-15T08:00:00Z"),
                      source: MemorySource(chatID: "c", chatTitle: "Shell"))
        memory.append("Likes dark mode.", durable: true, at: date("2026-12-15T09:00:00Z"))

        var entry = try XCTUnwrap(memory.timeline().first { $0.text == "Uses zsh." })
        XCTAssertTrue(memory.editMemory(entry, to: "Uses fish,\nnot zsh."))
        let durable = memory.durable()
        XCTAssertTrue(durable.contains("- [\(HarnessMemory.dayStamp(date("2026-12-15T08:00:00Z")))] Uses fish, not zsh."))
        XCTAssertFalse(durable.contains("Uses zsh."))
        entry = try XCTUnwrap(memory.timeline().first { $0.text == "Uses fish, not zsh." })
        XCTAssertEqual(entry.source?.chatTitle, "Shell", "the edit keeps its time and chat")
        XCTAssertTrue(entry.exactTime)

        XCTAssertTrue(memory.deleteMemory(entry))
        XCTAssertFalse(memory.durable().contains("Uses fish"))
        XCTAssertEqual(memory.timeline().map(\.text), ["Likes dark mode."])
        XCTAssertFalse(memory.deleteMemory(entry), "a line that's gone can't be deleted twice")
    }

    func testTheModelStillReadsTheSameText() throws {
        try memory.setUp()
        memory.append("A fact.", durable: true, source: MemorySource(chatID: "c"))
        let block = memory.promptBlock()
        XCTAssertTrue(block.contains("- [\(HarnessMemory.dayStamp())] A fact."))
        XCTAssertFalse(block.contains("chatID"), "the timeline's records never reach the prompt")
    }

    func testSearchMatchesTextAndChatTitle() {
        let entry = MemoryEntry(text: "Deploy with bundle.sh", rawLine: "", prefix: "", fileName: "MEMORY.md", lineIndex: 0,
                                durable: true, at: nil, exactTime: false, day: "2026-12-15", imported: false,
                                source: MemorySource(chatID: "c", chatTitle: "Release work"))
        XCTAssertTrue(entry.matches(""))
        XCTAssertTrue(entry.matches("BUNDLE"))
        XCTAssertTrue(entry.matches("release"))
        XCTAssertTrue(entry.matches("2026-12"))
        XCTAssertFalse(entry.matches("kubernetes"))
    }

    func testAnUnreadableTimelineIsSetAsideNotWrittenOver() throws {
        try memory.setUp()
        try FileManager.default.createDirectory(at: memory.memoryDirectory, withIntermediateDirectories: true)
        let damaged = Data("{ not the timeline".utf8)
        try damaged.write(to: memory.timelineFile)
        memory.append("Prefers tabs.", durable: true, at: date("2026-12-14T09:00:00Z"))

        let names = try FileManager.default.contentsOfDirectory(atPath: memory.memoryDirectory.path)
        let aside = try XCTUnwrap(names.first { $0.hasPrefix("timeline.unreadable-") && $0.hasSuffix(".json") },
                                  "the old file is kept beside the new one")
        XCTAssertEqual(try Data(contentsOf: memory.memoryDirectory.appendingPathComponent(aside)), damaged)
        XCTAssertEqual(memory.timeline().first?.text, "Prefers tabs.")
        XCTAssertTrue(memory.timeline().first?.exactTime ?? false, "and the new line has its record")
    }

    func testAMemoryFileThatIsNotTextIsSetAsideBeforeALineIsAdded() throws {
        try memory.setUp()
        try Data([0xFF, 0xFE, 0x00, 0xD8]).write(to: memory.memoryFile)
        memory.append("Kept apart.", durable: true)
        let names = try FileManager.default.contentsOfDirectory(at: memory.memoryFile.deletingLastPathComponent(),
                                                                includingPropertiesForKeys: nil).map(\.lastPathComponent)
        XCTAssertTrue(names.contains { $0.hasPrefix("MEMORY.unreadable-") && $0.hasSuffix(".md") }, "\(names)")
        XCTAssertTrue(try String(contentsOf: memory.memoryFile, encoding: .utf8).contains("Kept apart."))
    }
}
