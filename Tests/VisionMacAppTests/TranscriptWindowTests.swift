import XCTest
import SwiftUI
import AppKit
import VisionHarnessCore
@testable import VisionMacApp

/// The transcript shows a chat's newest page, brings earlier pages in as the person scrolls up, and lets them go
/// again once the end is followed.
@MainActor
final class TranscriptWindowTests: XCTestCase {
    typealias Window = TranscriptWindow

    // MARK: Building chats

    private func message(_ id: String, _ role: MessageBody.Role = .assistant,
                         steer: MessageBody.Steer? = nil) -> ChatEntry {
        ChatEntry(id: id, kind: .message(.init(role: role, text: "text \(id)", steer: steer)))
    }

    /// A finished tool call that folds into a run.
    private func tool(_ id: String) -> ChatEntry {
        ChatEntry(id: id, kind: .tool(.init(name: "read_file", preview: "a.swift", isOk: true)))
    }

    private func messages(_ count: Int, prefix: String = "m") -> [ChatEntry] {
        (0..<count).map { message("\(prefix)\($0)", $0 % 2 == 0 ? .user : .assistant) }
    }

    /// Turns of a user message, `tools` finished tool calls and an answer, `turns` times.
    private func toolTurns(_ turns: Int, tools: Int) -> [ChatEntry] {
        var entries: [ChatEntry] = []
        for turn in 0..<turns {
            entries.append(message("u\(turn)", .user))
            for call in 0..<tools { entries.append(tool("t\(turn)-\(call)")) }
            entries.append(message("a\(turn)"))
        }
        return entries
    }

    /// The window's rows are exactly the last rows of the whole chat's layout: no run of tool calls cut in two, and
    /// every row keeps its identity.
    private func assertWindowIsASuffixOfTheWholeLayout(_ entries: [ChatEntry], start: Int,
                                                       file: StaticString = #filePath, line: UInt = #line) {
        let whole = TranscriptLayout.items(entries).map(\.id)
        let shown = TranscriptLayout.items(entries[start...]).map(\.id)
        XCTAssertEqual(Array(whole.suffix(shown.count)), shown, file: file, line: line)
    }

    // MARK: The newest page

    func testAShortChatIsShownWhole() {
        var window = Window()
        let entries = messages(Window.pageEntries - 10)
        window.showLatest(in: entries)
        XCTAssertNil(window.startID)
        XCTAssertEqual(window.start(in: entries), 0)
        XCTAssertEqual(window.start(in: []), 0)
    }

    func testALongChatShowsItsNewestPage() {
        var window = Window()
        let entries = messages(1_000)
        window.showLatest(in: entries)
        XCTAssertEqual(window.start(in: entries), 1_000 - Window.pageEntries)
        XCTAssertEqual(window.hiddenCount(in: entries), 1_000 - Window.pageEntries)
        assertWindowIsASuffixOfTheWholeLayout(entries, start: window.start(in: entries))
    }

    func testAPageOfFoldedToolCallsStillCoversAScreenful() {
        // 30 calls a turn fold into one line: 150 entries would be about fifteen rows.
        let entries = toolTurns(60, tools: 30)
        var window = Window()
        window.showLatest(in: entries)
        let start = window.start(in: entries)
        let shown = entries.count - start
        let rows = TranscriptLayout.items(entries[start...]).count
        XCTAssertGreaterThanOrEqual(rows, Window.pageRows, "enough rows for a tall screen")
        XCTAssertLessThanOrEqual(shown, Window.maxPageEntries + Window.boundarySlack)
        assertWindowIsASuffixOfTheWholeLayout(entries, start: start)
    }

    func testAPageNeverGrowsPastItsCapHoweverFewRowsItMakes() {
        // One endless run of tool calls: a single folded line, thousands of calls long.
        let entries = [message("u", .user)] + (0..<5_000).map { tool("t\($0)") }
        var window = Window()
        window.showLatest(in: entries)
        let shown = entries.count - window.start(in: entries)
        XCTAssertLessThanOrEqual(shown, Window.maxPageEntries + Window.boundarySlack)
        XCTAssertGreaterThanOrEqual(shown, Window.maxPageEntries)
    }

    func testTheWindowStartsWhereARunOfToolCallsStarts() {
        // 150 back from the end lands in the middle of a run of 40 calls.
        let entries = messages(400, prefix: "a") + (0..<40).map { tool("run\($0)") } + messages(130, prefix: "b")
        XCTAssertTrue(TranscriptLayout.foldable(entries[entries.count - Window.pageEntries]), "the plain cut is mid-run")
        var window = Window()
        window.showLatest(in: entries)
        let start = window.start(in: entries)
        XCTAssertEqual(entries[start].id, "run0", "the run comes in whole, as one line known by its first call")
        assertWindowIsASuffixOfTheWholeLayout(entries, start: start)
        XCTAssertEqual(TranscriptLayout.items(entries[start...]).first?.id, "tools-run0")
    }

    func testTheWindowNeverStartsAtAnEntryThatMoves() {
        var entries = messages(400)
        let cut = entries.count - Window.pageEntries
        entries[cut] = ChatEntry(id: "todos", kind: .todos([TodoItem(id: "1", content: "x")]))
        entries[cut - 1] = message("waiting", .user, steer: .waiting)
        XCTAssertFalse(Window.canStart(entries, at: cut))
        XCTAssertFalse(Window.canStart(entries, at: cut - 1))
        var window = Window()
        window.showLatest(in: entries)
        XCTAssertEqual(window.start(in: entries), cut - 2)
    }

    // MARK: Earlier pages

    func testEarlierPagesComeInAPageAtATimeUntilTheFirstEntry() {
        let entries = messages(500)
        var window = Window()
        window.showLatest(in: entries)
        XCTAssertEqual(window.start(in: entries), 350)
        XCTAssertTrue(window.showEarlier(in: entries))
        XCTAssertEqual(window.start(in: entries), 200)
        XCTAssertTrue(window.showEarlier(in: entries))
        XCTAssertEqual(window.start(in: entries), 50)
        XCTAssertTrue(window.showEarlier(in: entries))
        XCTAssertEqual(window.start(in: entries), 0)
        XCTAssertNil(window.startID, "from the first entry")
        XCTAssertFalse(window.showEarlier(in: entries), "nothing above")
    }

    func testAnEarlierPageStartsAtARunBoundaryToo() {
        let entries = toolTurns(40, tools: 25)
        var window = Window()
        window.showLatest(in: entries)
        while window.showEarlier(in: entries) {
            assertWindowIsASuffixOfTheWholeLayout(entries, start: window.start(in: entries))
        }
        XCTAssertEqual(window.start(in: entries), 0)
    }

    // MARK: Entries coming and going

    func testEntriesAddedAtTheEndLeaveTheWindowWhereItIs() {
        var entries = messages(500)
        var window = Window()
        window.showLatest(in: entries)
        let firstID = entries[window.start(in: entries)].id
        entries += messages(80, prefix: "new")
        // And tool calls go in above messages still waiting, at the end too.
        entries.insert(tool("late"), at: entries.count - 1)
        XCTAssertEqual(entries[window.start(in: entries)].id, firstID)
        XCTAssertEqual(window.start(in: entries), 350)
    }

    func testAnEntryRemovedAboveTheWindowIsFollowed() {
        var entries = messages(500)
        var window = Window()
        window.showLatest(in: entries)
        let firstID = entries[350].id
        entries.remove(at: 10)
        XCTAssertEqual(entries[window.start(in: entries)].id, firstID, "found again by its id")
        window.repair(in: entries)
        XCTAssertEqual(window.startHint, 349, "and found in one step from now on")
        XCTAssertEqual(window.startID, firstID)
    }

    func testARepeatedIDIsFoundWhereTheWindowWasNotAtTheEnd() {
        // Some providers number their tool calls afresh each turn ("call-0", "xml-0"), so a tool call's id repeats
        // all down the chat. A todo list going from above the window shifts every row by one: the window's first
        // entry is the one next to where it was, not the newest call with the same id.
        var entries: [ChatEntry] = [ChatEntry(id: "todos", kind: .todos([TodoItem(id: "1", content: "x")]))]
        for turn in 0..<100 {
            entries.append(message("u\(turn)", .user))
            entries.append(ChatEntry(id: "call-0", kind: .tool(.init(name: "read_file", preview: "a", isOk: true))))
            entries.append(message("a\(turn)"))
        }
        entries.append(message("end"))
        var window = Window()
        window.showLatest(in: entries)
        let windowStart = window.start(in: entries)
        XCTAssertEqual(entries[windowStart].id, "call-0", "the page starts at a repeated id")
        let firstID = entries[windowStart].id
        let neighbour = entries[windowStart + 1].id
        entries.remove(at: 0)
        XCTAssertEqual(window.start(in: entries), windowStart - 1)
        XCTAssertEqual(entries[window.start(in: entries)].id, firstID)
        XCTAssertEqual(entries[window.start(in: entries) + 1].id, neighbour)
        window.repair(in: entries)
        XCTAssertEqual(window.start(in: entries), windowStart - 1)
    }

    func testTheWindowsFirstEntryGoingLeavesItStartingNearby() {
        var entries = messages(500)
        var window = Window()
        window.showLatest(in: entries)
        entries.remove(at: 350)
        let start = window.start(in: entries)
        XCTAssertEqual(start, 350, "where it was")
        window.repair(in: entries)
        XCTAssertEqual(window.startID, entries[350].id)
        // Every entry going (the timeline let go while the chat isn't shown) is the whole of nothing.
        XCTAssertEqual(window.start(in: []), 0)
        window.repair(in: [])
        XCTAssertNil(window.startID)
    }

    func testAGoneFirstEntryInsideARunMovesBackToTheRunsStart() {
        var entries = messages(300, prefix: "a") + (0..<20).map { tool("run\($0)") } + messages(140, prefix: "b")
        var window = Window()
        window.showLatest(in: entries)
        XCTAssertEqual(entries[window.start(in: entries)].id, "run0")
        // The window's first call is gone, and calls came in just above where it was: that place is now mid-run.
        entries.remove(at: window.start(in: entries))
        for name in ["x", "y", "z"] { entries.insert(tool("run-\(name)"), at: 298) }
        XCTAssertFalse(Window.canStart(entries, at: 300))
        let start = window.start(in: entries)
        XCTAssertEqual(start, 298, "back to where that run starts")
        assertWindowIsASuffixOfTheWholeLayout(entries, start: start)
    }

    // MARK: Following the end

    func testFollowingTheEndLetsEarlierPagesGoOnceTheWindowPassesTwoPages() {
        var entries = messages(1_000)
        var window = Window()
        window.showLatest(in: entries)
        XCTAssertFalse(window.boundWhileFollowing(in: entries), "the newest page stays")
        window.showEarlier(in: entries)
        XCTAssertFalse(window.boundWhileFollowing(in: entries), "two pages is still within bounds")
        window.showEarlier(in: entries)
        XCTAssertEqual(window.start(in: entries), 550)
        XCTAssertTrue(window.boundWhileFollowing(in: entries))
        XCTAssertEqual(window.start(in: entries), 850)

        // A long turn adds rows while followed: the window grows to two pages, then goes back to one.
        var trimmed = false
        for index in 0..<400 {
            entries.append(message("new\(index)"))
            let shown = entries.count - window.start(in: entries)
            if window.boundWhileFollowing(in: entries) {
                trimmed = true
                XCTAssertEqual(shown, 2 * Window.pageEntries + 1)
                XCTAssertEqual(entries.count - window.start(in: entries), Window.pageEntries)
            }
            XCTAssertLessThanOrEqual(entries.count - window.start(in: entries), 2 * Window.pageEntries)
        }
        XCTAssertTrue(trimmed)
    }

    func testAShortChatIsNeverTrimmed() {
        let entries = messages(120)
        var window = Window()
        window.showLatest(in: entries)
        XCTAssertFalse(window.boundWhileFollowing(in: entries))
        XCTAssertNil(window.startID)
    }

    // MARK: The window on the chat

    func testTheChatKeepsItsWindowAndStoresOnlyChanges() {
        let vm = SessionVM(id: "w", title: "T", cwd: nil)
        vm.entries = messages(600)
        vm.showLatestTranscriptPage()
        XCTAssertEqual(vm.transcriptWindow.start(in: vm.entries), 450)
        XCTAssertTrue(vm.hasEarlierTranscriptPage)

        // Asking for what it already shows changes nothing, so the transcript isn't told to redraw.
        let redrawn = Flag()
        withObservationTracking { _ = vm.transcriptWindow } onChange: { redrawn.set() }
        vm.showLatestTranscriptPage()
        vm.boundTranscriptWindowWhileFollowing()
        vm.repairTranscriptWindow()
        XCTAssertFalse(redrawn.value)

        XCTAssertTrue(vm.showEarlierTranscriptPage())
        XCTAssertTrue(redrawn.value)
        XCTAssertEqual(vm.transcriptWindow.start(in: vm.entries), 300)
        while vm.showEarlierTranscriptPage() {}
        XCTAssertFalse(vm.hasEarlierTranscriptPage)
        XCTAssertFalse(vm.showEarlierTranscriptPage())
    }

    // MARK: Keeping what's on screen in place

    func testTheVisibleTopMovesDownByWhatCameInAbove() {
        XCTAssertEqual(TranscriptAnchor.restoredOffset(offsetFromTop: 120, heightBefore: 4_000, heightAfter: 7_000),
                       3_120)
        // The "Load earlier" row going away above (the first entry reached) is part of the change.
        XCTAssertEqual(TranscriptAnchor.restoredOffset(offsetFromTop: 120, heightBefore: 4_000, heightAfter: 3_970),
                       90)
        XCTAssertEqual(TranscriptAnchor.restoredOffset(offsetFromTop: 10, heightBefore: 4_000, heightAfter: 3_900), 0,
                       "never above the top")
    }

    func testTheOriginFollowsTheRowHeldInPlace() {
        // The row was 40 points below the visible top; the rows above it now laid out, it is 3,265 below. Flipped:
        // the origin moves down by the 3,225 it moved.
        XCTAssertEqual(TranscriptAnchor.originY(keepingRowAt: 40, rowNow: 3_265, originY: 100, flipped: true), 3_325)
        // Unflipped: y grows up, so the origin goes down by as much.
        XCTAssertEqual(TranscriptAnchor.originY(keepingRowAt: 40, rowNow: 3_265, originY: 9_000, flipped: false), 5_775)
        // A row above the visible top (under a tall row) is held the same way; one that hasn't moved, not at all.
        XCTAssertEqual(TranscriptAnchor.originY(keepingRowAt: -30, rowNow: 70, originY: 0, flipped: true), 100)
        XCTAssertEqual(TranscriptAnchor.originY(keepingRowAt: 12, rowNow: 12, originY: 500, flipped: true), 500)
    }

    func testTheOriginForAnOffsetInBothKindsOfDocument() {
        // Flipped (SwiftUI's): y grows down from the top.
        XCTAssertEqual(TranscriptAnchor.originY(offsetFromTop: 300, documentMinY: 0, documentMaxY: 5_000,
                                                visibleHeight: 400, flipped: true), 300)
        // Unflipped: y grows up from the bottom, so the visible top is the origin plus the visible height.
        XCTAssertEqual(TranscriptAnchor.originY(offsetFromTop: 300, documentMinY: 0, documentMaxY: 5_000,
                                                visibleHeight: 400, flipped: false), 4_300)
        // Round trip with the driver's reading of where the transcript is.
        let origin = TranscriptAnchor.originY(offsetFromTop: 300, documentMinY: 0, documentMaxY: 5_000,
                                              visibleHeight: 400, flipped: false)
        XCTAssertEqual(5_000 - (origin + 400), 300)
    }

    func testEarlierRowsNeverChangeWhetherTheTranscriptFollows() {
        typealias Position = TranscriptFollow.Position
        // Following: the end stays pinned, and following stays on.
        var follow = TranscriptFollow()
        XCTAssertTrue(follow.handle(.earlierRowsAdded))
        XCTAssertTrue(follow.following)

        // Away, reading: no pin, still away (not a re-follow, however near the top or end).
        follow.handle(.userScrollBegan(Position(offsetFromTop: 1_500, distanceFromBottom: 0)))
        follow.handle(.userScrollEnded(Position(offsetFromTop: 40, distanceFromBottom: 1_460)))
        XCTAssertFalse(follow.following)
        for _ in 0..<5 {
            XCTAssertFalse(follow.handle(.earlierRowsAdded))
            XCTAssertFalse(follow.following)
        }

        // Mid-gesture (the person is scrolling up into it): nothing pins, the gesture goes on as it was.
        follow.handle(.userScrollBegan(Position(offsetFromTop: 40, distanceFromBottom: 1_460)))
        let gesture = follow.gesture
        XCTAssertFalse(follow.handle(.earlierRowsAdded))
        XCTAssertEqual(follow.gesture, gesture)
        XCTAssertFalse(follow.following)

        // And the same mid-gesture while following.
        var following = TranscriptFollow()
        following.handle(.userScrollBegan(Position(offsetFromTop: 1_500, distanceFromBottom: 0)))
        XCTAssertFalse(following.handle(.earlierRowsAdded))
        XCTAssertTrue(following.following)
        XCTAssertTrue(following.isUserScrolling)
    }

    // MARK: In a real scroll view

    /// Where each laid-out row is, from the top of the visible area (not observed: written as rows are laid out).
    final class RowFrames { var top: [String: CGFloat] = [:]; var bottom: [String: CGFloat] = [:] }

    /// The transcript's windowing, without the rest of the chat: the window's rows under a "Load earlier" row.
    struct WindowedTranscript: View {
        let session: SessionVM
        let scroll: TranscriptScroll
        var uneven = false
        let frames: RowFrames

        var body: some View {
            let entries = session.entries
            let start = session.transcriptWindow.start(in: entries)
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if start > 0 {
                        Text("Load earlier (\(start) more)").frame(height: 30)
                    }
                    let marking = start > 0 || scroll.driver.isHoldingRows
                    ForEach(entries[start...]) { entry in
                        let index = Int(entry.id.dropFirst()) ?? 0
                        Text(entry.id).frame(height: uneven ? CGFloat(14 + (index * 37) % 120) : 20)
                            .background(alignment: .topLeading) {
                                if marking {
                                    TranscriptRowMarker(rowID: entry.id, driver: scroll.driver)
                                        .frame(width: 1, height: 1)
                                }
                            }
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("visible")) } action: { frame in
                                frames.top[entry.id] = frame.minY
                                frames.bottom[entry.id] = frame.maxY
                            }
                    }
                }
                .frame(maxWidth: .infinity)
                .background(alignment: .topLeading) {
                    TranscriptScrollProbe(driver: scroll.driver).frame(width: 1, height: 1)
                }
            }
            .coordinateSpace(name: "visible")
            .onChange(of: entries.count) { _, _ in scroll.rowsChanged() }
            .onAppear { scroll.driver.scrollRowToTop = { id in proxy.scrollTo(id, anchor: .top) } }
            }
        }
    }

    /// The row at the top of the visible area, and how far its top is from there.
    private func topRow(_ frames: RowFrames) -> (id: String, top: CGFloat)? {
        frames.bottom.filter { $0.value > 0.5 }.compactMap { id, _ in frames.top[id].map { (id, $0) } }
            .min { $0.1 < $1.1 }
            .map { (id: $0.0, top: $0.1) }
    }

    private func assertSameRowOnTop(_ before: (id: String, top: CGFloat)?, _ frames: RowFrames,
                                    file: StaticString = #filePath, line: UInt = #line) {
        guard let before, let now = frames.top[before.id] else {
            return XCTFail("the row on top is laid out", file: file, line: line)
        }
        XCTAssertEqual(now, before.top, accuracy: 1, "\(before.id) stays where it was on screen", file: file, line: line)
    }

    /// How far the laid-out row `id`'s top is below the visible top, read off its marker view (nil while the stack
    /// hasn't laid it out). Unlike the recorded frames, never stale.
    private func liveOffset(of id: String, in scrollView: NSScrollView) -> CGFloat? {
        let clip = scrollView.contentView
        var found: CGFloat?
        func walk(_ view: NSView) {
            if let marker = view as? TranscriptRowMarker.MarkerView, marker.rowID == id, marker.window != nil,
               !marker.isHiddenOrHasHiddenAncestor {
                let frame = marker.convert(marker.bounds, to: clip)
                found = clip.isFlipped ? frame.minY - clip.bounds.minY : clip.bounds.maxY - frame.maxY
            }
            view.subviews.forEach(walk)
        }
        scrollView.documentView.map(walk)
        return found
    }

    /// The first laid-out row whose top is on screen, by the marker views.
    private func firstLiveRow(in scrollView: NSScrollView) -> (id: String, offset: CGFloat)? {
        let clip = scrollView.contentView
        var best: (id: String, offset: CGFloat)?
        func walk(_ view: NSView) {
            if let marker = view as? TranscriptRowMarker.MarkerView, marker.window != nil,
               !marker.isHiddenOrHasHiddenAncestor {
                let frame = marker.convert(marker.bounds, to: clip)
                let offset = clip.isFlipped ? frame.minY - clip.bounds.minY : clip.bounds.maxY - frame.maxY
                if offset >= 0, offset < clip.bounds.height, offset < (best?.offset ?? .infinity) {
                    best = (marker.rowID, offset)
                }
            }
            view.subviews.forEach(walk)
        }
        scrollView.documentView.map(walk)
        return best
    }

    private func spin(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private var frames = RowFrames()

    private func hosted(_ count: Int, uneven: Bool = false) throws
        -> (SessionVM, TranscriptScroll, NSScrollView, NSWindow) {
        frames = RowFrames()
        let session = SessionVM(id: "w", title: "T", cwd: nil)
        session.entries = messages(count)
        let scroll = TranscriptScroll()
        scroll.show(session)
        scroll.chatSwitched()
        let host = NSHostingView(rootView: WindowedTranscript(session: session, scroll: scroll, uneven: uneven,
                                                                   frames: frames))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        spin()
        return (session, scroll, try XCTUnwrap(scroll.driver.scrollView), window)
    }

    /// The person scrolls (a trackpad's live scroll) to `offsetFromTop` below the top of the content.
    private func userScroll(_ scrollView: NSScrollView, toOffsetFromTop offset: CGFloat) {
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        let doc = scrollView.documentView!
        XCTAssertTrue(doc.isFlipped)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: doc.frame.minY + offset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
    }

    func testScrollingNearTheTopBringsThePageBeforeInWithoutMovingWhatIsOnScreen() throws {
        let (session, scroll, scrollView, window) = try hosted(1_000)
        defer { window.close() }
        let driver = scroll.driver
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 850)
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)

        // Up to 100 points below the top: within a screenful of it. (Looked at first with nothing coming in.)
        let nearTop = driver.onNearTop
        driver.onNearTop = nil
        userScroll(scrollView, toOffsetFromTop: 100)
        spin()
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 850)
        let onTop = topRow(frames)
        driver.onNearTop = nearTop
        userScroll(scrollView, toOffsetFromTop: 100)
        spin()
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 700, "the page before came in")
        XCTAssertFalse(scroll.following, "not a re-follow")
        XCTAssertFalse(driver.state.isUserScrolling)
        assertSameRowOnTop(onTop, frames)
        let after = try XCTUnwrap(driver.position())
        XCTAssertGreaterThan(after.offsetFromTop, 2_500, "the page went in above")

        // New output below leaves the reader where they are.
        session.entries += messages(5, prefix: "n")
        spin()
        XCTAssertFalse(scroll.following)
        XCTAssertEqual(try XCTUnwrap(driver.position()).offsetFromTop, after.offsetFromTop, accuracy: 1)
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 700, "not trimmed while reading")

        // Jump to the end: the newest page only, at the end, following.
        scroll.jumpToEnd()
        spin(0.8)
        XCTAssertTrue(scroll.following)
        XCTAssertEqual(session.entries.count - session.transcriptWindow.start(in: session.entries),
                       TranscriptWindow.pageEntries)
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)
    }

    func testTheLoadEarlierButtonAfterAClickIsNotTakenForOpeningSomething() throws {
        let (session, scroll, scrollView, window) = try hosted(1_000)
        defer { window.close() }
        let driver = scroll.driver
        driver.onNearTop = nil  // only the button
        userScroll(scrollView, toOffsetFromTop: 0)
        spin()
        XCTAssertFalse(scroll.following)
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 850)

        // The button is a click over the transcript; the page it brings in grows the content right after it.
        let point = scrollView.convert(NSPoint(x: scrollView.bounds.midX, y: scrollView.bounds.minY + 10), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                              clickCount: 1, pressure: 1) {
                NSApp.sendEvent(event)
            }
        }
        let onTop = topRow(frames)
        scroll.loadEarlier()
        spin()
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 700)
        XCTAssertFalse(scroll.following, "not opened-something-near-the-end, not a re-follow")
        assertSameRowOnTop(onTop, frames)
        XCTAssertGreaterThan(try XCTUnwrap(driver.position()).distanceFromBottom, 1_000)
    }

    func testRowsOfUnevenHeightComeInAboveWithoutMovingWhatIsOnScreen() throws {
        let (session, scroll, scrollView, window) = try hosted(1_000, uneven: true)
        defer { window.close() }
        let driver = scroll.driver
        driver.onNearTop = nil
        userScroll(scrollView, toOffsetFromTop: 150)
        spin()
        let doc = try XCTUnwrap(scrollView.documentView)
        let before = try XCTUnwrap(driver.position())
        let heightBefore = doc.frame.height
        let onTop = try XCTUnwrap(firstLiveRow(in: scrollView), "a row on screen has a marker")
        let heldID = onTop.id
        let heldBefore = onTop.offset
        scroll.loadEarlier()
        // On a slow machine the stack lays rows of uneven height out over a good part of a second: wait for the hold
        // to settle (it lets go once the row has stayed put), then look.
        let settle = Date().addingTimeInterval(TranscriptScrollDriver.topAnchorLimit + 0.5)
        spin()
        while driver.isHoldingRows, Date() < settle { spin(0.05) }
        spin(0.1)
        XCTAssertFalse(driver.isHoldingRows, "the hold lets go once what is on screen is steady")
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 700)
        XCTAssertFalse(scroll.following)
        // Whatever the stack made of the rows above (estimated or measured), what was on screen stays there: the
        // row is laid out (on screen) and exactly where it was.
        let heldAfter = try XCTUnwrap(liveOffset(of: heldID, in: scrollView), "\(heldID) is laid out on screen")
        XCTAssertEqual(heldAfter, heldBefore, accuracy: 1, "\(heldID) stays where it was on screen")
        XCTAssertGreaterThan(try XCTUnwrap(driver.position()).offsetFromTop, before.offsetFromTop + 1_000)
        XCTAssertGreaterThan(doc.frame.height, heightBefore)
    }

    func testWhileFollowingAnEarlierPageLeavesTheEndInView() throws {
        let (session, scroll, _, window) = try hosted(1_000)
        defer { window.close() }
        XCTAssertTrue(scroll.following)
        scroll.loadEarlier()
        spin()
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 700)
        XCTAssertTrue(scroll.following)
        XCTAssertLessThan(abs(try XCTUnwrap(scroll.driver.position()).distanceFromBottom), 1)

        // Following, a growing window goes back to the newest page as rows come in.
        session.entries += messages(10, prefix: "n")
        spin()
        XCTAssertTrue(scroll.following)
        XCTAssertEqual(session.entries.count - session.transcriptWindow.start(in: session.entries),
                       TranscriptWindow.pageEntries)
        XCTAssertLessThan(abs(try XCTUnwrap(scroll.driver.position()).distanceFromBottom), 1)
    }

    func testSendingAndSwitchingChatsGoBackToTheNewestPage() throws {
        let (session, scroll, scrollView, window) = try hosted(1_000)
        defer { window.close() }
        userScroll(scrollView, toOffsetFromTop: 50)
        spin()
        XCTAssertLessThan(session.transcriptWindow.start(in: session.entries), 850)
        scroll.userSent()
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 850)
        spin(0.8)
        XCTAssertTrue(scroll.following)

        session.showEarlierTranscriptPage()
        let other = SessionVM(id: "o", title: "O", cwd: nil)
        other.entries = messages(400)
        other.showLatestTranscriptPage()
        other.showEarlierTranscriptPage()
        XCTAssertEqual(other.transcriptWindow.start(in: other.entries), 100)
        scroll.show(other)
        scroll.chatSwitched()
        XCTAssertEqual(other.transcriptWindow.start(in: other.entries), 250)
    }

    // MARK: Review: holding rows in place against the app's own scrolls and the person's gesture

    func testJumpingToTheEndWhileAPageIsHeldInPlaceLandsAtTheEnd() throws {
        let (session, scroll, scrollView, window) = try hosted(1_000)
        defer { window.close() }
        scroll.driver.onNearTop = nil
        userScroll(scrollView, toOffsetFromTop: 300)
        spin()
        XCTAssertFalse(scroll.following)
        scroll.loadEarlier()
        // Straight away, while the page that came in is still being held in place: the jump must win.
        scroll.jumpToEnd()
        spin(0.8)
        XCTAssertTrue(scroll.following)
        XCTAssertEqual(session.entries.count - session.transcriptWindow.start(in: session.entries),
                       TranscriptWindow.pageEntries)
        XCTAssertLessThan(abs(try XCTUnwrap(scroll.driver.position()).distanceFromBottom), 1, "at the end")
    }

    func testSendingWhileAPageIsHeldInPlaceLandsAtTheEnd() throws {
        let (_, scroll, scrollView, window) = try hosted(1_000)
        defer { window.close() }
        scroll.driver.onNearTop = nil
        userScroll(scrollView, toOffsetFromTop: 300)
        spin()
        scroll.loadEarlier()
        scroll.userSent()
        spin(0.8)
        XCTAssertTrue(scroll.following)
        XCTAssertLessThan(abs(try XCTUnwrap(scroll.driver.position()).distanceFromBottom), 1, "at the end")
    }

    func testAPageArrivingMidScrollFromTheEndKeepsWhatIsOnScreenAndTheScrollCounts() throws {
        let (session, scroll, scrollView, window) = try hosted(1_000)
        defer { window.close() }
        let driver = scroll.driver
        driver.onNearTop = nil
        let doc = try XCTUnwrap(scrollView.documentView)
        let clip = scrollView.contentView
        func liveMove(by dy: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y + dy))
            scrollView.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        }
        XCTAssertTrue(scroll.following)
        XCTAssertTrue(doc.isFlipped)
        // A trackpad scroll starts at the end and nudges up a little: still following.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        liveMove(by: -10)
        XCTAssertTrue(driver.state.isUserScrolling)
        XCTAssertTrue(scroll.following)
        spin(0.05)
        let onTop = topRow(frames)

        // The page before comes in mid-gesture (a short window near its top): what's on screen stays put...
        scroll.loadEarlier()
        spin()
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 700)
        assertSameRowOnTop(onTop, frames)

        // ...and the rest of the scroll counts from there: well past the threshold up is reading, not a nudge that
        // springs back to the end.
        liveMove(by: -200)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        spin()
        XCTAssertFalse(scroll.following, "scrolled up 210 points: reading")
        XCTAssertGreaterThan(try XCTUnwrap(driver.position()).distanceFromBottom, 150, "left where they scrolled")
    }

    func testAnUnplacedWindowShowsTheNewestPage() {
        // A chat shown for the first time is drawn once before the transcript places its window: that drawing is of
        // the newest page too, not of the whole chat.
        let entries = messages(1_000)
        let window = Window()
        XCTAssertEqual(window.start(in: entries), 850)
        let vm = SessionVM(id: "u", title: "T", cwd: nil)
        vm.entries = entries
        XCTAssertTrue(vm.hasEarlierTranscriptPage)
        // Placing it fixes it where it is: rows coming in at the end no longer move its start.
        vm.repairTranscriptWindow()
        vm.showLatestTranscriptPage()
        vm.entries += messages(20, prefix: "n")
        XCTAssertEqual(vm.transcriptWindow.start(in: vm.entries), 850)
    }

    func testAWindowPlacedOnAChatStillLoadingShowsTheNewestPageOfWhatArrives() {
        // A long chat is shown (and its window reset) before its rows are read from disk.
        let vm = SessionVM(id: "l", title: "T", cwd: nil)
        vm.showLatestTranscriptPage()
        vm.entries = messages(1_000)
        XCTAssertEqual(vm.transcriptWindow.start(in: vm.entries), 850, "not the whole chat in one drawing")
        // A chat with rows is placed for good: from its first entry if that's all there is.
        let short = SessionVM(id: "s", title: "T", cwd: nil)
        short.entries = messages(3)
        short.showLatestTranscriptPage()
        short.entries += messages(500, prefix: "n")
        XCTAssertEqual(short.transcriptWindow.start(in: short.entries), 0)
    }

    func testAShiftForRowsAboveCarriesAScrollUnderWayAlong() {
        typealias Position = TranscriptFollow.Position
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(Position(offsetFromTop: 1_000, distanceFromBottom: 0)))
        // A page went in above, and the visible top was moved 3,000 points down the content with the rows.
        XCTAssertFalse(follow.handle(.earlierRowsShifted(3_000)))
        XCTAssertTrue(follow.following)
        XCTAssertEqual(follow.gesture?.start.offsetFromTop, 4_000)
        // Then 60 points up among the same rows: past the threshold, reading.
        follow.handle(.userScrolled(Position(offsetFromTop: 3_940, distanceFromBottom: 60)))
        XCTAssertFalse(follow.following)
        // With no scroll under way it changes nothing.
        var idle = TranscriptFollow()
        XCTAssertFalse(idle.handle(.earlierRowsShifted(500)))
        XCTAssertEqual(idle, TranscriptFollow())
    }

    func testAChatNoLongerShownLetsItsWindowGo() {
        let scroll = TranscriptScroll()
        let first = SessionVM(id: "a", title: "A", cwd: nil)
        first.entries = messages(1_000)
        scroll.show(first)
        scroll.chatSwitched()
        first.showEarlierTranscriptPage()
        first.showEarlierTranscriptPage()
        XCTAssertEqual(first.transcriptWindow.start(in: first.entries), 550)
        let second = SessionVM(id: "b", title: "B", cwd: nil)
        second.entries = messages(10)
        scroll.show(second)
        // Rows keep arriving in the chat left behind (an agent at work for hours): when it is shown again, its first
        // drawing is of its newest page, not of everything since the pages read long ago.
        first.entries += messages(2_000, prefix: "n")
        XCTAssertEqual(first.entries.count - first.transcriptWindow.start(in: first.entries),
                       TranscriptWindow.pageEntries)
    }

    func testComingBackDownToTheEndLetsEarlierPagesGoWhileAReplyStreams() throws {
        let (session, scroll, scrollView, window) = try hosted(1_000)
        defer { window.close() }
        scroll.driver.onNearTop = nil
        userScroll(scrollView, toOffsetFromTop: 300)
        spin()
        scroll.loadEarlier()
        spin()
        scroll.loadEarlier()
        spin()
        XCTAssertEqual(session.transcriptWindow.start(in: session.entries), 550)
        // Back down to the end by hand: following again.
        let doc = try XCTUnwrap(scrollView.documentView)
        userScroll(scrollView, toOffsetFromTop: doc.frame.height)
        spin()
        XCTAssertTrue(scroll.following)
        // A reply streams into its bubble (no new entry): the pages read earlier go.
        scroll.contentChanged()
        spin()
        XCTAssertEqual(session.entries.count - session.transcriptWindow.start(in: session.entries),
                       TranscriptWindow.pageEntries)
        XCTAssertTrue(scroll.following)
        XCTAssertLessThan(abs(try XCTUnwrap(scroll.driver.position()).distanceFromBottom), 1)
    }
}
