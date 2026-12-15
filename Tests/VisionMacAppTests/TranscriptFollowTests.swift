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
        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<rows.count, id: \.self) { index in
                        Text("Row \(index)").frame(height: 20)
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
}
