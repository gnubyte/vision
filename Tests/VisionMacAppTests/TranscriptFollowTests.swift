import XCTest
import SwiftUI
import AppKit
@testable import VisionMacApp

/// The transcript follows its newest output until the person scrolls away from the end, and only then.
@MainActor
final class TranscriptFollowTests: XCTestCase {
    typealias Position = TranscriptFollow.Position

    /// At the end of content `height` points tall, with `visible` points on screen, scrolled up `up` points.
    private func at(_ up: CGFloat, height: CGFloat = 2_000, visible: CGFloat = 500) -> Position {
        Position(offsetFromTop: height - visible - up, distanceFromBottom: up)
    }

    // MARK: The rules

    func testFollowingIsOnByDefaultAndContentGrowthPins() {
        var follow = TranscriptFollow()
        XCTAssertTrue(follow.following)
        XCTAssertTrue(follow.handle(.contentChanged))
        XCTAssertTrue(follow.following)
    }

    func testContentGrowingFasterThanAnyPinNeverBreaksAway() {
        var follow = TranscriptFollow()
        // However much the reply grows and however our own scrolls go, only the person's scrolling turns it off.
        for _ in 0..<1_000 {
            XCTAssertTrue(follow.handle(.contentChanged))
            XCTAssertFalse(follow.handle(.programmaticScroll))
        }
        XCTAssertTrue(follow.following)
    }

    func testOurOwnScrollsChangeNothing() {
        var follow = TranscriptFollow()
        XCTAssertFalse(follow.handle(.programmaticScroll))
        XCTAssertTrue(follow.following)
        follow.handle(.userScrolled(at(400)))
        XCTAssertFalse(follow.following)
        XCTAssertFalse(follow.handle(.programmaticScroll))
        XCTAssertFalse(follow.following, "a scroll of ours doesn't resume following either")
    }

    func testScrollingAwayPastTheThresholdBreaksAway() {
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(at(0)))
        follow.handle(.userScrolled(at(TranscriptFollow.threshold + 1)))
        XCTAssertFalse(follow.following)
        XCTAssertFalse(follow.handle(.userScrollEnded(at(300))), "no pin after scrolling away")
        XCTAssertFalse(follow.following)
        XCTAssertFalse(follow.handle(.contentChanged), "new output leaves the reader where they are")
        XCTAssertFalse(follow.following)
    }

    func testANudgeWithinTheThresholdKeepsFollowingAndSettlesBack() {
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(at(0)))
        follow.handle(.userScrolled(at(20)))
        XCTAssertTrue(follow.following)
        XCTAssertTrue(follow.handle(.userScrollEnded(at(TranscriptFollow.threshold))), "pinned back to the end")
        XCTAssertTrue(follow.following)
    }

    func testNothingPinsWhileThePersonIsScrolling() {
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(at(0)))
        XCTAssertTrue(follow.isUserScrolling)
        XCTAssertFalse(follow.handle(.contentChanged), "a pin mid-gesture would snatch the scroll back")
        XCTAssertTrue(follow.following)
        XCTAssertTrue(follow.handle(.userScrollEnded(at(5))))
        XCTAssertFalse(follow.isUserScrolling)
        XCTAssertTrue(follow.handle(.contentChanged))
    }

    func testContentGrowingDuringAShortNudgeIsNotABreakAway() {
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(at(0, height: 2_000)))
        // The person moved up 10 points while the reply grew 600 below them: 610 points from the real end.
        let grown = Position(offsetFromTop: 1_500 - 10, distanceFromBottom: 610)
        follow.handle(.userScrolled(grown))
        XCTAssertTrue(follow.following)
        XCTAssertTrue(follow.handle(.userScrollEnded(grown)), "it settles onto the new end")
        XCTAssertTrue(follow.following)
    }

    func testMovingUpFarEnoughBreaksAwayEvenWhileTheReplyGrows() {
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(at(0, height: 2_000)))
        follow.handle(.userScrolled(Position(offsetFromTop: 1_500 - 100, distanceFromBottom: 400)))
        XCTAssertFalse(follow.following)
    }

    func testScrollingBackNearTheEndResumes() {
        var follow = TranscriptFollow()
        follow.handle(.userScrolled(at(800)))
        XCTAssertFalse(follow.following)
        follow.handle(.userScrollBegan(at(800)))
        follow.handle(.userScrolled(at(200)))
        XCTAssertFalse(follow.following)
        follow.handle(.userScrolled(at(TranscriptFollow.threshold - 1)))
        XCTAssertTrue(follow.following)
        XCTAssertTrue(follow.handle(.userScrollEnded(at(TranscriptFollow.threshold - 1))))
        XCTAssertTrue(follow.handle(.contentChanged))
    }

    func testOnceAwayOnlyTheRealDistanceCountsForComingBack() {
        var follow = TranscriptFollow()
        follow.handle(.userScrolled(at(300)))
        follow.handle(.userScrollBegan(Position(offsetFromTop: 1_200, distanceFromBottom: 300)))
        // Moved down 280 points, but the reply grew meanwhile: still 220 from the real end.
        follow.handle(.userScrolled(Position(offsetFromTop: 1_480, distanceFromBottom: 220)))
        XCTAssertFalse(follow.following)
    }

    func testRubberBandingPastTheEndCountsAsAtTheEnd() {
        var follow = TranscriptFollow()
        follow.handle(.userScrolled(at(500)))
        follow.handle(.userScrolled(at(-30)))
        XCTAssertTrue(follow.following)
    }

    func testSendingJumpingSwitchingAndAppearingResumeAndPin() {
        let events: [TranscriptFollow.Event] = [.userSent, .jumpRequested, .chatSwitched, .appeared]
        for event in events {
            var follow = TranscriptFollow()
            follow.handle(.userScrolled(at(900)))
            XCTAssertFalse(follow.following)
            XCTAssertTrue(follow.handle(event), "\(event) pins")
            XCTAssertTrue(follow.following, "\(event) resumes following")
            XCTAssertTrue(follow.handle(.contentChanged))
        }
    }

    func testSendingMidGestureEndsTheGesture() {
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(at(0)))
        follow.handle(.userScrolled(at(400)))
        XCTAssertTrue(follow.handle(.userSent))
        XCTAssertFalse(follow.isUserScrolling)
        XCTAssertTrue(follow.handle(.contentChanged))
    }

    func testAGestureStartingWhileFollowingIsMeasuredFromTheEnd() {
        // A big row just landed (or an animated jump is still on its way) and the pin hasn't run yet: the transcript
        // is 300 points short of the end when the person touches the trackpad. That gap is ours, not theirs.
        var follow = TranscriptFollow()
        let stale = at(300)
        follow.handle(.userScrollBegan(stale))
        follow.handle(.userScrolled(stale))
        XCTAssertTrue(follow.following, "touching the trackpad mid-pin is not scrolling away")
        XCTAssertTrue(follow.handle(.userScrollEnded(stale)), "it settles onto the end")
        // From there, it is their own movement that counts.
        follow.handle(.userScrollBegan(at(300)))
        follow.handle(.userScrolled(at(300 + TranscriptFollow.threshold + 1)))
        XCTAssertFalse(follow.following)
    }

    func testNotchByNotchScrollingInOneGestureAddsUp() {
        var follow = TranscriptFollow()
        follow.handle(.userScrollBegan(at(0)))
        for notch in 1...6 { follow.handle(.userScrolled(at(CGFloat(notch) * 10))) }
        XCTAssertFalse(follow.following, "six 10pt notches in one scroll are past the threshold")
    }

    func testPromptsTheAppSendsByItselfAreNotThePersonSending() {
        XCTAssertTrue(TranscriptFollow.isAutomaticPrompt("↻ round 3: keep going"))
        XCTAssertTrue(TranscriptFollow.isAutomaticPrompt("↻ round 4: recover and keep going"))
        XCTAssertTrue(TranscriptFollow.isAutomaticPrompt("🤖 Background agents finished — continuing"))
        XCTAssertTrue(TranscriptFollow.isAutomaticPrompt("🚀 queue (resuming): ship it"))
        XCTAssertTrue(TranscriptFollow.isAutomaticPrompt(AppTransport.queueKickoffMarker + "ship it"))
        XCTAssertFalse(TranscriptFollow.isAutomaticPrompt("Fix the build"))
        XCTAssertFalse(TranscriptFollow.isAutomaticPrompt("🎯 /goal make the tests pass"))
        XCTAssertFalse(TranscriptFollow.isAutomaticPrompt("round 2 please"))
    }

    func testOpeningSomethingNearTheEndKeepsItInPlaceAndBreaksAway() {
        var follow = TranscriptFollow()
        // A click starts a gesture at the end; the tool card it opened pushes the end 600pt down.
        follow.handle(.userScrollBegan(at(0)))
        XCTAssertFalse(follow.handle(.userExpanded(at(600, height: 2_600))))
        XCTAssertFalse(follow.following)
        // The click's gesture ending where it is doesn't snap back to the end.
        XCTAssertFalse(follow.handle(.userScrollEnded(at(600, height: 2_600))))
        XCTAssertFalse(follow.following)
        // More output after that leaves the reader where they are.
        XCTAssertFalse(follow.handle(.contentChanged))
    }

    func testASmallExpansionNearTheEndKeepsFollowingWithoutAJump() {
        var follow = TranscriptFollow()
        XCTAssertFalse(follow.handle(.userExpanded(at(30))))
        XCTAssertTrue(follow.following)
        XCTAssertTrue(follow.handle(.contentChanged))
    }

    func testAStrayEndChangesNothing() {
        var follow = TranscriptFollow()
        XCTAssertFalse(follow.handle(.userScrollEnded(at(900))))
        XCTAssertTrue(follow.following)
    }

    // MARK: The scroll view behind SwiftUI's ScrollView

    @Observable @MainActor
    final class Rows { var count = 5 }

    struct Transcript: View {
        let rows: Rows
        let scroll: TranscriptScroll
        /// Rows of uneven height, so the lazy stack's estimates for rows not yet laid out are wrong (as a real chat's
        /// are: a one-line message, then a long reply, then a tool card).
        var uneven = false
        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<rows.count, id: \.self) { index in
                        Text("Row \(index)").frame(height: uneven ? CGFloat(12 + (index * 37) % 140) : 20)
                    }
                }
                .frame(maxWidth: .infinity)
                .background(alignment: .topLeading) {
                    TranscriptScrollProbe(driver: scroll.driver).frame(width: 1, height: 1)
                }
            }
            .onChange(of: rows.count) { _, _ in scroll.contentChanged() }
        }
    }

    private func spin(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    func testTheDriverFollowsGrowthAndLeavesSomeoneWhoScrolledAway() throws {
        let rows = Rows()
        let scroll = TranscriptScroll()
        let host = NSHostingView(rootView: Transcript(rows: rows, scroll: scroll))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        spin()
        let driver = scroll.driver
        XCTAssertTrue(driver.isAttached, "the probe finds the NSScrollView behind the ScrollView")
        let scrollView = try XCTUnwrap(driver.scrollView)

        // Growth while following: pinned to the end.
        rows.count = 300
        spin()
        let pinned = try XCTUnwrap(driver.position())
        XCTAssertLessThan(abs(pinned.distanceFromBottom), 1)
        XCTAssertGreaterThan(pinned.offsetFromTop, 1_000)

        // Growth during a gesture that barely moves is not a break-away; the end is caught up when it stops.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        rows.count = 400
        spin()
        XCTAssertTrue(scroll.following)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        spin()
        XCTAssertTrue(scroll.following)
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)

        // The person scrolls to the top: following stops, and new rows leave them there.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.documentView!.isFlipped
                                                  ? 0 : scrollView.documentView!.frame.maxY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        spin()
        XCTAssertFalse(scroll.following)
        let away = try XCTUnwrap(driver.position())
        rows.count = 500
        spin()
        XCTAssertFalse(scroll.following)
        XCTAssertEqual(try XCTUnwrap(driver.position()).offsetFromTop, away.offsetFromTop, accuracy: 1)

        // Jump to Latest: back at the end (animated), following again.
        scroll.jumpToEnd()
        XCTAssertTrue(scroll.following)
        spin(0.6)
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)
        rows.count = 600
        spin()
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)
    }

    /// Hosts the test transcript with `count` rows in a window, pinned to the end.
    private func hosted(_ count: Int, uneven: Bool = false) throws -> (Rows, TranscriptScroll, NSScrollView, NSWindow) {
        let rows = Rows()
        rows.count = count
        let scroll = TranscriptScroll()
        let host = NSHostingView(rootView: Transcript(rows: rows, scroll: scroll, uneven: uneven))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        spin()
        return (rows, scroll, try XCTUnwrap(scroll.driver.scrollView), window)
    }

    /// Content that shrinks under someone a little way up from the end (a reply re-laid out shorter, a card
    /// folding, rows let go) never leaves the view past the end of the chat with blank space under its last line.
    func testShrinkingUnderAReaderNearTheEndNeverShowsPastTheEnd() throws {
        let (rows, scroll, scrollView, window) = try hosted(300)
        defer { window.close() }
        let driver = scroll.driver
        let doc = try XCTUnwrap(scrollView.documentView)
        // Up 200 points from the end, by the person: following stops.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        let end = try XCTUnwrap(driver.position())
        var origin = scrollView.contentView.bounds.origin
        origin.y += doc.isFlipped ? -200 : 200
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        spin()
        XCTAssertFalse(scroll.following)
        XCTAssertEqual(try XCTUnwrap(driver.position()).distanceFromBottom, end.distanceFromBottom + 200, accuracy: 1)

        // 40 rows (800 points) go from the end: more than the 200 the reader was above it.
        rows.count = 260
        spin()
        let after = try XCTUnwrap(driver.position())
        XCTAssertGreaterThan(after.distanceFromBottom, -1, "never past the end of the content")
        let clip = scrollView.contentView.bounds
        let visibleBottom = doc.isFlipped ? clip.maxY : clip.minY
        let contentBottom = doc.isFlipped ? doc.frame.maxY : doc.frame.minY
        XCTAssertLessThanOrEqual(doc.isFlipped ? visibleBottom - contentBottom : contentBottom - visibleBottom, 1,
                                 "no blank space under the last row")
    }

    /// Another chat shown, its rows read from disk a moment later (uneven, so the stack's guesses miss): it opens at
    /// its last row, not somewhere past it or above it.
    func testAChatWhoseRowsArriveAfterTheSwitchOpensAtItsLastRow() throws {
        let (rows, scroll, scrollView, window) = try hosted(40, uneven: true)
        defer { window.close() }
        let driver = scroll.driver
        // The switch: the old rows go, the new chat's arrive on a later turn.
        rows.count = 0
        scroll.chatSwitched()
        spin(0.05)
        rows.count = 600
        scroll.rowsChanged()
        spin(0.05)
        scroll.chatSwitched()   // `loaded` turning true
        spin(0.8)
        let doc = try XCTUnwrap(scrollView.documentView)
        let at = try XCTUnwrap(driver.position())
        XCTAssertLessThan(abs(at.distanceFromBottom), 1, "at the end")
        let clip = scrollView.contentView.bounds
        let gap = doc.isFlipped ? clip.maxY - doc.frame.maxY : doc.frame.minY - clip.minY
        XCTAssertLessThanOrEqual(gap, 1, "no blank space under the last row")
        XCTAssertTrue(scroll.following)
    }

    /// A transcript whose last row the lazy stack may or may not have laid out: `shown` stands for that. Built afresh
    /// (`rebuilds`), it has it again when `comesBack`.
    @Observable @MainActor
    final class End {
        var shown = true
        var comesBack = true
        var rebuilds = 0
        func rebuild() {
            rebuilds += 1
            shown = comesBack
        }
    }

    struct TranscriptWithAnEnd: View {
        let end: End
        let scroll: TranscriptScroll
        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<100, id: \.self) { Text("Row \($0)").frame(height: 20) }
                    if end.shown {
                        Color.clear.frame(height: 1)
                            .background { TranscriptEndMarker(driver: scroll.driver) }
                    }
                }
                .frame(maxWidth: .infinity)
                .background(alignment: .topLeading) {
                    TranscriptScrollProbe(driver: scroll.driver).frame(width: 1, height: 1)
                }
            }
            .id(end.rebuilds)
        }
    }

    /// Pinned to an end that isn't laid out, the chat was an empty pane: the scroll view is built afresh, followed at
    /// its end like the one before, and left alone once the end is there (or when it won't come).
    func testATranscriptWhoseEndIsNotThereIsBuiltAfresh() throws {
        let end = End()
        let scroll = TranscriptScroll()
        let driver = scroll.driver
        driver.rebuild = { end.rebuild() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TranscriptWithAnEnd(end: end, scroll: scroll))
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        spin(0.6)
        XCTAssertTrue(driver.endInView, "laid out, at the bottom of the window")
        scroll.contentChanged()
        spin(0.6)
        XCTAssertEqual(end.rebuilds, 0, "an end that is there is left alone")
        let first = try XCTUnwrap(driver.scrollView)

        end.shown = false
        spin(1.2)
        XCTAssertEqual(end.rebuilds, 1, "built afresh once")
        let second = try XCTUnwrap(driver.scrollView, "the driver watches the new scroll view, not the old one's going")
        XCTAssertFalse(first === second)
        XCTAssertTrue(driver.endInView)
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)
        XCTAssertTrue(scroll.following)

        // One that never comes: a few times, not one after another for good.
        end.comesBack = false
        end.shown = false
        spin(3)
        XCTAssertEqual(end.rebuilds, 1 + TranscriptScrollDriver.maxRebuilds)
        scroll.contentChanged()
        spin(0.6)
        XCTAssertEqual(end.rebuilds, 1 + TranscriptScrollDriver.maxRebuilds)
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1, "and still at the end")
    }

    func testAScrollWithNoScrollEventsBehindItStillBreaksAwayAndComesBack() throws {
        let (rows, scroll, scrollView, window) = try hosted(300)
        defer { window.close() }
        let driver = scroll.driver
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)
        let scroller = try XCTUnwrap(scrollView.verticalScroller)

        // VoiceOver (or anything driving it through accessibility) moves the scroller up: that's a break-away.
        scroller.setAccessibilityValue(NSNumber(value: 0.3))
        spin()
        XCTAssertFalse(scroll.following)
        let away = try XCTUnwrap(driver.position())
        XCTAssertGreaterThan(away.distanceFromBottom, 1_000, "it stays where it was moved to")

        // New rows leave the reader where they are; a live scroll it left open (it may post a start and no end)
        // closes once it has been quiet.
        spin(TranscriptScrollDriver.liveSilenceLimit + 0.5)
        XCTAssertFalse(driver.state.isUserScrolling)
        XCTAssertFalse(driver.state.following)
        rows.count = 400
        spin()
        XCTAssertFalse(scroll.following)
        XCTAssertEqual(try XCTUnwrap(driver.position()).offsetFromTop, away.offsetFromTop, accuracy: 1)

        // Moved back to the very end the same way: following again.
        scroller.setAccessibilityValue(NSNumber(value: 1.0))
        spin(TranscriptScrollDriver.liveSilenceLimit + 0.5)
        XCTAssertTrue(scroll.following)
        rows.count = 500
        spin()
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)
    }

    func testALiveScrollThatNeverEndsDoesNotSuspendPinningForGood() throws {
        let (rows, scroll, scrollView, window) = try hosted(300)
        defer { window.close() }
        // A live scroll starts and nothing more is heard of it.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        XCTAssertTrue(scroll.driver.state.isUserScrolling)
        spin(TranscriptScrollDriver.liveSilenceLimit + 0.5)
        XCTAssertFalse(scroll.driver.state.isUserScrolling)
        XCTAssertTrue(scroll.following)
        rows.count = 400
        spin()
        XCTAssertLessThan(abs(try XCTUnwrap(scroll.driver.position()).distanceFromBottom), 1)
    }

    // MARK: Layout is never the person scrolling away

    /// Rows whose heights, presence and identity the test changes, the way the real transcript's rows change under a
    /// reader: tool cards opening and folding into groups, text rewrapping, another chat's rows coming in.
    @Observable @MainActor
    final class Layout {
        var count = 300
        var heights: [Int: CGFloat] = [:]
        var lines: [Int: Int] = [:]
        var removed: Set<Int> = []
        var chat = 0
    }

    struct LayoutTranscript: View {
        let rows: Layout
        let scroll: TranscriptScroll
        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach((0..<rows.count).filter { !rows.removed.contains($0) }.map { "\(rows.chat)-\($0)" },
                            id: \.self) { id in
                        let index = Int(id.split(separator: "-")[1])!
                        if let lines = rows.lines[index] {
                            Text((0..<lines).map { "Line \($0) of row \(index), wrapping when the window is narrow" }
                                .joined(separator: "\n"))
                        } else {
                            Text("Row \(index)").frame(height: rows.heights[index] ?? 20)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .background(alignment: .topLeading) {
                    TranscriptScrollProbe(driver: scroll.driver).frame(width: 1, height: 1)
                }
            }
            .onChange(of: rows.count) { _, _ in scroll.contentChanged() }
        }
    }

    private func hostedLayout() throws -> (Layout, TranscriptScroll, NSScrollView, NSWindow, NSView) {
        let rows = Layout()
        let scroll = TranscriptScroll()
        let host = NSHostingView(rootView: LayoutTranscript(rows: rows, scroll: scroll))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        spin()
        return (rows, scroll, try XCTUnwrap(scroll.driver.scrollView), window, host)
    }

    private func assertFollowingAtTheEnd(_ scroll: TranscriptScroll, _ what: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(scroll.following, "\(what): still following", file: file, line: line)
        XCTAssertFalse(scroll.driver.state.isUserScrolling, "\(what): no scroll of the person's left open",
                       file: file, line: line)
        let distance = scroll.driver.position()?.distanceFromBottom ?? .infinity
        XCTAssertLessThan(abs(distance), 1, "\(what): at the end", file: file, line: line)
    }

    func testLayoutChangesNeverBreakAwayWhileFollowing() throws {
        let (rows, scroll, _, window, _) = try hostedLayout()
        defer { window.close() }
        assertFollowingAtTheEnd(scroll, "start")

        // Rows on screen and just above it growing and shrinking (a card opening, a group folding).
        for index in [295, 290, 285, 283, 280, 270, 10] {
            rows.heights[index] = 260
            spin()
            assertFollowingAtTheEnd(scroll, "row \(index) grew")
            rows.heights[index] = 20
            spin()
            assertFollowingAtTheEnd(scroll, "row \(index) shrank")
        }
        // Rows at the end folding away: the content shrinks by far more than the threshold and the clip view clamps
        // its origin up to the new end.
        rows.removed = Set(280..<298)
        spin()
        assertFollowingAtTheEnd(scroll, "rows at the end folded")
        rows.removed = []
        spin()
        assertFollowingAtTheEnd(scroll, "rows at the end back")
        rows.removed = Set(150..<200)
        spin()
        assertFollowingAtTheEnd(scroll, "rows far above folded")

        // The window resized (and the split, and the plan panel: the visible area changes size), in one go and live.
        var frame = window.frame
        for (dw, dh) in [(0, 300), (0, -400), (-150, 0), (250, 0), (0, 250)] as [(CGFloat, CGFloat)] {
            frame.size.width += dw
            frame.size.height += dh
            window.setFrame(frame, display: true)
            spin()
            assertFollowingAtTheEnd(scroll, "window resized by \(dw)x\(dh)")
        }
        for step in 0..<40 {
            frame.size.height += step < 20 ? -9 : 9
            frame.size.width += step % 2 == 0 ? -13 : 13
            window.setFrame(frame, display: true)
            spin(0.01)
        }
        spin()
        assertFollowingAtTheEnd(scroll, "live resize")

        // Rows SwiftUI has to measure (wrapping text, estimates off), then a reply streaming in.
        for index in stride(from: 0, to: 300, by: 7) { rows.lines[index] = index % 6 + 1 }
        spin()
        assertFollowingAtTheEnd(scroll, "rows remeasured")
        for _ in 0..<40 {
            rows.count += 2
            rows.lines[rows.count - 1] = rows.count % 5 + 1
            spin(0.02)
            XCTAssertTrue(scroll.following, "streaming")
        }
        spin()
        assertFollowingAtTheEnd(scroll, "streamed")

        // Another chat's rows come in.
        rows.chat = 1
        rows.count = 120
        scroll.chatSwitched()
        spin()
        assertFollowingAtTheEnd(scroll, "chat switched")
    }

    func testTheClipMovingInTheSameTurnAsTheContentResizingIsLayout() throws {
        let (rows, scroll, scrollView, window, host) = try hostedLayout()
        defer { window.close() }
        let clip = scrollView.contentView
        let doc = try XCTUnwrap(scrollView.documentView)
        XCTAssertTrue(doc.isFlipped)

        // The content moved first and resized right after, in one turn (rows folding with the origin adjusted to keep
        // what's on screen in place): layout, whichever order the two arrive in.
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 200))
        scrollView.reflectScrolledClipView(clip)
        rows.removed = Set(285..<300)
        host.layoutSubtreeIfNeeded()
        spin()
        assertFollowingAtTheEnd(scroll, "moved, then resized")

        // And a row near the end growing with the origin moving down in the same turn.
        rows.heights[296] = 300
        host.layoutSubtreeIfNeeded()
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + 150))
        scrollView.reflectScrolledClipView(clip)
        spin()
        assertFollowingAtTheEnd(scroll, "resized, then moved")
    }

    func testAMoveWithNoEventsAtAllBreaksAwayAndComesBackEvenAfterTheContentGrew() throws {
        let (rows, scroll, scrollView, window, _) = try hostedLayout()
        defer { window.close() }
        let clip = scrollView.contentView
        // Something moves the transcript up with no event of any kind behind it.
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 400))
        scrollView.reflectScrolledClipView(clip)
        spin()
        XCTAssertFalse(scroll.following)
        XCTAssertFalse(scroll.driver.state.isUserScrolling)
        let away = try XCTUnwrap(scroll.driver.position())

        // The reply keeps growing below the reader (no move, so nothing re-measures where they are)...
        rows.count += 30
        spin()
        XCTAssertFalse(scroll.following)
        XCTAssertEqual(try XCTUnwrap(scroll.driver.position()).offsetFromTop, away.offsetFromTop, accuracy: 1)

        // ...and moving back down to the end the same way still resumes: the growth was earlier, not with this move.
        let doc = try XCTUnwrap(scrollView.documentView)
        clip.scroll(to: NSPoint(x: 0, y: doc.frame.maxY - clip.bounds.height))
        scrollView.reflectScrolledClipView(clip)
        spin()
        XCTAssertTrue(scroll.following)
        rows.count += 30
        spin()
        assertFollowingAtTheEnd(scroll, "after coming back")
    }

    func testSmallAccessibilityMovesAddUpAndASingleOneSnapsBack() throws {
        let (rows, scroll, scrollView, window, _) = try hostedLayout()
        defer { window.close() }
        let scroller = try XCTUnwrap(scrollView.verticalScroller)
        let doc = try XCTUnwrap(scrollView.documentView)
        let range = doc.frame.height - scrollView.contentView.bounds.height
        func value(up: CGFloat) -> NSNumber { NSNumber(value: Double(1 - up / range)) }

        // One small move up (VoiceOver posts a live scroll after it, never its start or end): it springs back.
        scroller.setAccessibilityValue(value(up: 30))
        spin()
        XCTAssertTrue(scroll.following)
        spin(TranscriptScrollDriver.liveSilenceLimit + 0.5)
        assertFollowingAtTheEnd(scroll, "single nudge settled")

        // Two of them in a row add up past the threshold: the first one counts too.
        let start = try XCTUnwrap(scroll.driver.position())
        XCTAssertLessThan(abs(start.distanceFromBottom), 1)
        let range2 = doc.frame.height - scrollView.contentView.bounds.height
        scroller.setAccessibilityValue(NSNumber(value: Double(1 - 30 / range2)))
        spin(0.1)
        scroller.setAccessibilityValue(NSNumber(value: Double(1 - 60 / range2)))
        spin(0.1)
        XCTAssertFalse(scroll.following, "30 + 30 points up is past the 48 point threshold")
        spin(TranscriptScrollDriver.liveSilenceLimit + 0.5)
        XCTAssertFalse(scroll.driver.state.isUserScrolling)
        XCTAssertFalse(scroll.following)
        let away = try XCTUnwrap(scroll.driver.position())
        rows.count += 20
        spin()
        XCTAssertEqual(try XCTUnwrap(scroll.driver.position()).offsetFromTop, away.offsetFromTop, accuracy: 1)
    }

    func testAnAnimatedJumpWithLayoutOnTheWayLandsFollowing() throws {
        let (rows, scroll, scrollView, window, _) = try hostedLayout()
        defer { window.close() }
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: 1_000))
        scrollView.reflectScrolledClipView(clip)
        spin()
        XCTAssertFalse(scroll.following)

        scroll.jumpToEnd()
        spin(TranscriptScrollDriver.animationDuration / 3)
        // Rows fold and grow while the jump is on its way.
        rows.removed = Set(290..<296)
        rows.count += 10
        spin(TranscriptScrollDriver.animationDuration)
        rows.heights[rows.count - 2] = 200
        spin()
        assertFollowingAtTheEnd(scroll, "jump landed")
        rows.count += 10
        spin()
        assertFollowingAtTheEnd(scroll, "growth after the jump")
    }

    func testJumpToEndFromFarUpReachesTheEndThroughRowsOfUnevenHeight() throws {
        let (_, scroll, scrollView, window) = try hosted(600, uneven: true)
        defer { window.close() }
        let driver = scroll.driver
        // The person scrolls to the very top.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.documentView!.isFlipped
                                                  ? 0 : scrollView.documentView!.frame.maxY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        spin()
        XCTAssertFalse(scroll.following)
        // Jump to Latest: rows load on the way with heights the stack didn't expect; it still lands at the end. The
        // button is a click over the transcript, so the click comes first.
        let point = scrollView.convert(NSPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                              clickCount: 1, pressure: 1) {
                NSApp.sendEvent(event)
            }
        }
        scroll.jumpToEnd()
        spin(1.5)
        XCTAssertTrue(scroll.following, "rows loading during the jump are not a break-away")
        XCTAssertLessThan(abs(try XCTUnwrap(driver.position()).distanceFromBottom), 1)
    }
}
