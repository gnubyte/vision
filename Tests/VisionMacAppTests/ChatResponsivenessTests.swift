import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The pieces that keep the chat smooth while agents run: how the transcript folds its rows, how often a streaming
/// reply re-parses, how much of a huge tool result opens at once, and the small caches the rows draw from. (Following
/// the bottom of the transcript is `TranscriptFollowTests`.)
@MainActor
final class ChatResponsivenessTests: XCTestCase {

    // MARK: Transcript layout

    private func tool(_ id: String, _ name: String = "read_file", ok: Bool? = true, images: [Data] = []) -> ChatEntry {
        ChatEntry(id: id, kind: .tool(ToolActivity(name: name, preview: "x", isOk: ok, images: images)))
    }

    private func message(_ id: String, _ role: MessageBody.Role = .assistant, _ text: String = "hi") -> ChatEntry {
        ChatEntry(id: id, kind: .message(MessageBody(role: role, text: text)))
    }

    func testEveryRunOfFinishedToolsFoldsIntoOneLine() {
        let entries = [message("m1", .user), tool("t1"), tool("t2", "grep"), tool("t3"), message("m2"), tool("t4")]
        let items = TranscriptLayout.items(entries)
        XCTAssertEqual(items.map(\.id), ["m1", "tools-t1", "m2", "tools-t4"], "even a single call is a line, not a card")
        guard case .tools(let group) = items[1].kind else { return XCTFail("expected a group") }
        XCTAssertEqual(group.map(\.id), ["t1", "t2", "t3"])
    }

    func testFailedCallsFoldRunningOnesHideAndSkillsAndPicturesStandAlone() {
        let mixed = TranscriptLayout.items([
            tool("a"), tool("bad", ok: false), tool("live", ok: nil), tool("c"),
            tool("s", UseSkillTool.name), tool("pic", images: [Data([1])]), tool("d"),
        ])
        XCTAssertEqual(mixed.map(\.id), ["tools-a", "s", "pic", "tools-d"])
        guard case .tools(let group) = mixed[0].kind else { return XCTFail("expected a group") }
        XCTAssertEqual(group.map(\.id), ["a", "bad", "c"], "a call still running doesn't break the line it sits in")
    }

    func testACardTheUserOpenedStaysOutOfTheRunThatFolds() {
        let entries = [message("m"), tool("a"), tool("b"), tool("c")]
        XCTAssertEqual(TranscriptLayout.items(entries, keepOut: ["b"]).map(\.id), ["m", "tools-a", "b", "tools-c"])
        XCTAssertEqual(TranscriptLayout.items(entries).map(\.id), ["m", "tools-a"])
    }

    func testAGroupKeepsItsIdentityAsCallsJoinIt() {
        let one = TranscriptLayout.items([message("m"), tool("t1"), tool("t2", ok: nil)])
        let two = TranscriptLayout.items([message("m"), tool("t1"), tool("t2")])
        XCTAssertEqual(one.last?.id, "tools-t1")
        XCTAssertEqual(two.last?.id, "tools-t1")
    }

    func testToolRowsOfOneRunSitCloserThanConversationTurns() {
        let items = TranscriptLayout.items([message("m1", .user), tool("t1"), tool("s", UseSkillTool.name), message("m2")])
        XCTAssertEqual(items.map(\.gap), [0, Theme.rowSpacing, TranscriptLayout.toolGap, Theme.rowSpacing])
    }

    func testTheGroupSummaryReadsAsASentence() {
        let entries = [tool("1", "run_shell_command"), tool("2", "read_file"), tool("3", "run_shell_command", ok: false)]
        XCTAssertEqual(TranscriptLayout.summary(of: entries), "Ran 2 commands, read a file, 1 failed")
        XCTAssertEqual(TranscriptLayout.summary(of: [tool("1")]), "Read a file")
    }

    func testTheRunningToolIsFoundAmongTheNewestRowsOnly() {
        var entries = [tool("old", ok: nil)]
        entries += (0..<30).map { message("m\($0)") }
        XCTAssertNil(TranscriptLayout.runningTool(in: entries), "a call far back isn't searched for")
        entries.append(tool("live", "grep", ok: nil))
        entries.append(message("after", .user))
        XCTAssertEqual(TranscriptLayout.runningTool(in: entries)?.name, "grep")
        XCTAssertNil(TranscriptLayout.runningTool(in: [message("a"), tool("done")]))
    }

    // MARK: Streaming markdown

    func testAStreamingReplyParsesAtMostEveryInterval() {
        let pacer = MarkdownParsePacer()
        let now = Date(timeIntervalSinceReferenceDate: 500)
        XCTAssertEqual(pacer.delay(now: now), 0, "nothing parsed yet: at once")
        pacer.lastParsedAt = now
        XCTAssertEqual(pacer.delay(now: now.addingTimeInterval(0.1)), MarkdownParsePacer.interval - 0.1, accuracy: 0.0001)
        XCTAssertEqual(pacer.delay(now: now.addingTimeInterval(1)), 0)
        pacer.pending = true
        let generation = pacer.generation
        pacer.cancel()
        XCTAssertFalse(pacer.pending)
        XCTAssertNotEqual(pacer.generation, generation, "a parse still in flight is dropped")
    }

    func testMarkdownBlocksCompareByContent() {
        // The transcript skips a reply's blocks when they are equal: a re-parse of the same text must be.
        XCTAssertEqual(Markdown.parse("# Title\n\nSome *text*\n\n- a\n- b"), Markdown.parse("# Title\n\nSome *text*\n\n- a\n- b"))
        XCTAssertNotEqual(Markdown.parse("one"), Markdown.parse("two"))
    }

    // MARK: Tool output

    func testAShortResultOpensWhole() {
        let preview = ToolOutputPreview("a\nb\nc")
        XCTAssertFalse(preview.cut)
        XCTAssertEqual(preview.text, "a\nb\nc")
        XCTAssertEqual(preview.totalLines, 3)
    }

    func testAHugeResultOpensItsFirstLines() {
        let output = (1...5_000).map { "line \($0)" }.joined(separator: "\n")
        let preview = ToolOutputPreview(output, maxLines: 100, maxBytes: 1_000_000)
        XCTAssertTrue(preview.cut)
        XCTAssertEqual(preview.shownLines, 100)
        XCTAssertEqual(preview.totalLines, 5_000)
        XCTAssertTrue(preview.text.hasPrefix("line 1\n"))
        XCTAssertTrue(preview.text.hasSuffix("line 100"))
        let all = ToolOutputPreview(text: output, cut: false)
        XCTAssertEqual(all.text, output)
    }

    func testAResultCutByBytesNeverSplitsACharacter() {
        let output = String(repeating: "é", count: 100)   // two bytes each
        let preview = ToolOutputPreview(output, maxLines: 10, maxBytes: 51)
        XCTAssertTrue(preview.cut)
        XCTAssertTrue(output.hasPrefix(preview.text))
        XCTAssertTrue(preview.text.allSatisfy { $0 == "é" })
        XCTAssertLessThanOrEqual(preview.text.utf8.count, 51)
    }

    // MARK: Small caches and figures

    func testStampTextsMatchTheFormatterAndAreReused() {
        let date = Date(timeIntervalSince1970: 1_765_000_000)
        let texts = StampText.texts(for: date)
        XCTAssertEqual(texts.short, TranscriptStamp.short(date))
        XCTAssertEqual(texts.full, TranscriptStamp.full(date))
        XCTAssertEqual(StampText.texts(for: date), texts)
    }

    func testTheDraftAddsAboutATokenPerFourBytes() {
        XCTAssertEqual(ContextGauge.draftTokens(""), 0)
        XCTAssertEqual(ContextGauge.draftTokens("   \n\t "), 0, "blank space adds nothing")
        XCTAssertEqual(ContextGauge.draftTokens("hi"), 1)
        XCTAssertEqual(ContextGauge.draftTokens(String(repeating: "a", count: 400)), 100)
    }

    func testPhasesBehindTheCurrentOneAreDone() {
        XCTAssertTrue(PhaseCard.isDone(.planning, current: .execution))
        XCTAssertFalse(PhaseCard.isDone(.execution, current: .execution))
        XCTAssertTrue(PhaseCard.isDone(.execution, current: .validation))
        XCTAssertFalse(PhaseCard.isDone(.validation, current: .execution), "sent back from validation")
        XCTAssertTrue(PhaseCard.order.allSatisfy { PhaseCard.isDone($0, current: .results) })
    }

    func testThePlanPanelWidthStaysInItsRange() {
        XCTAssertEqual(PlanPanelColumn.clamped(100), PlanPanelColumn.widths.lowerBound)
        XCTAssertEqual(PlanPanelColumn.clamped(9_000), PlanPanelColumn.widths.upperBound)
        XCTAssertEqual(PlanPanelColumn.clamped(300), 300)
    }

    func testThumbnailKeysFollowTheBytes() {
        let a = Data(repeating: 1, count: 1_000)
        var b = a
        b[999] = 2
        XCTAssertEqual(ToolThumbnailCache.key(a), ToolThumbnailCache.key(Data(repeating: 1, count: 1_000)))
        XCTAssertNotEqual(ToolThumbnailCache.key(a), ToolThumbnailCache.key(b))
    }

    func testStreamedTextAppendsWhole() {
        let session = SessionVM(id: "s", title: "t", cwd: nil)
        session.appendDelta("Hello")
        session.appendDelta(", ")
        session.appendDelta("world")
        XCTAssertEqual(session.entries.count, 1)
        XCTAssertEqual(session.entries.first?.message?.text, "Hello, world")
        XCTAssertEqual(session.entries.first?.message?.role, .assistant)
    }

    func testSkillListsAreSharedPerProjectAndRevision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-skills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let locations = SkillLocations(home: dir, appSupport: dir)
        XCTAssertNil(SlashSkillCache.cached(project: nil, revision: 9_999, sources: .all))
        let loaded = await SlashSkillCache.load(project: nil, revision: 9_999, sources: .all, locations: locations)
        XCTAssertEqual(SlashSkillCache.cached(project: nil, revision: 9_999, sources: .all), loaded)
        XCTAssertNil(SlashSkillCache.cached(project: nil, revision: 10_000, sources: .all))
        // Skills added on disk outside the app don't move the revision: a list that old is read again.
        XCTAssertNil(SlashSkillCache.cached(project: nil, revision: 9_999, sources: .all,
                                            now: Date().addingTimeInterval(SlashSkillCache.lifetime + 1)))
    }
}
