import CoreGraphics

/// Whether the transcript follows its newest output, and when to pin it to the bottom.
///
/// A value with no UI in it, so every rule is unit-tested. Following is on until the person scrolls away from the end
/// themselves; nothing the transcript does on its own (a reply growing, a row folding, our own scrolls) ever turns
/// it off. Scrolling back near the end, sending a message, the jump button, switching chats and the transcript
/// first appearing turn it back on.
///
/// While a scroll gesture is under way nothing pins (the person is moving the transcript; a pin would snatch it back),
/// and how far they are from the end is measured by how far *they* moved, not by how much the reply grew under
/// them meanwhile: a fast reply growing during a short nudge is not a break-away.
struct TranscriptFollow: Equatable {
    /// How close to the end still counts as "at the end", in points. A nudge smaller than this snaps back; scrolling
    /// back to within it resumes following.
    static let threshold: CGFloat = 48

    /// Where the transcript is scrolled, as the scroll view measures it.
    struct Position: Equatable {
        /// How far the visible top is below the top of the content (grows as you scroll down).
        var offsetFromTop: CGFloat
        /// How far the visible bottom is above the end of the content (0 at the very end; negative while
        /// rubber-banding past it).
        var distanceFromBottom: CGFloat
    }

    enum Event: Equatable {
        /// The person started scrolling (a trackpad gesture, a mouse wheel, the scroller, a scrolling key).
        case userScrollBegan(Position)
        /// The person's scrolling moved the transcript to here.
        case userScrolled(Position)
        /// The person's scrolling (and any momentum after it) stopped here.
        case userScrollEnded(Position)
        /// The content grew or shrank: a streamed chunk, a new row, a row folding, the window resizing.
        case contentChanged
        /// Content grew by itself right after the person clicked in the transcript (they opened a tool card's output,
        /// expanded a group): what they opened is what they want to read, so it stays where it is instead of the end
        /// jumping up past it. If it pushed the end out of reach that's a break-away, as if they had scrolled.
        case userExpanded(Position)
        /// We scrolled the transcript ourselves.
        case programmaticScroll
        /// An earlier page of the chat came in above what the person is looking at (they scrolled near the top, or
        /// asked for it). Ours, not theirs: it never breaks away or resumes following, and while following the end
        /// stays pinned in view as for any other growth.
        case earlierRowsAdded
        /// To keep what is on screen in place as earlier rows went in above it, the app moved the visible top this far
        /// further down the content. A scroll of the person's under way goes on from the same rows: the move counts
        /// neither as theirs nor against it (one that started at the end can still break away, and isn't snapped back).
        case earlierRowsShifted(CGFloat)
        /// The person sent a message (or steered the running turn).
        case userSent
        /// The person clicked "Jump to Latest".
        case jumpRequested
        /// Another chat is shown in the transcript, or the shown one finished loading.
        case chatSwitched
        /// The transcript came on screen.
        case appeared
    }

    /// A scroll the person is making right now: where it started, and whether we were following then.
    struct Gesture: Equatable {
        var start: Position
        var wasFollowing: Bool
    }

    private(set) var following = true
    private(set) var gesture: Gesture?

    var isUserScrolling: Bool { gesture != nil }

    /// Applies an event; returns whether the transcript should be pinned to the bottom now.
    @discardableResult
    mutating func handle(_ event: Event) -> Bool {
        switch event {
        case .userScrollBegan(let position):
            guard gesture == nil else { return false }
            var start = position
            // While following, the transcript belongs at the end: any gap there now is ours (a pin still to come, an
            // animated jump on its way, a big row that just landed), not the person's, so their scroll is measured
            // from the end. Rubber-banding past it (negative) stays as it is.
            if following { start.distanceFromBottom = min(start.distanceFromBottom, 0) }
            gesture = Gesture(start: start, wasFollowing: following)
            return false
        case .userScrolled(let position):
            userMoved(to: position)
            return false
        case .userScrollEnded(let position):
            // A stray end (no gesture under way) changes nothing.
            guard gesture != nil else { return false }
            userMoved(to: position)
            gesture = nil
            // A nudge that stayed near the end settles back onto it.
            return following
        case .contentChanged, .earlierRowsAdded:
            return following && gesture == nil
        case .userExpanded(let position):
            following = position.distanceFromBottom <= Self.threshold
            // The click's gesture (if still open) is measured from here, by the rule for the state it left us in.
            if gesture != nil { gesture = Gesture(start: position, wasFollowing: following) }
            return false
        case .programmaticScroll:
            return false
        case .earlierRowsShifted(let distance):
            if var moved = gesture {
                moved.start.offsetFromTop += distance
                gesture = moved
            }
            return false
        case .userSent, .jumpRequested, .chatSwitched, .appeared:
            following = true
            gesture = nil
            return true
        }
    }

    /// How far from the end the person's own scrolling has taken them.
    ///
    /// When the gesture started while following, the transcript was (about) at the end, and anything it grew since is
    /// not theirs: what counts is the distance they started at plus how far they moved up. Once they are not
    /// following, only the real distance counts: to resume they must actually come back down to the end.
    static func effectiveDistance(_ position: Position, gesture: Gesture?) -> CGFloat {
        guard let gesture, gesture.wasFollowing else { return position.distanceFromBottom }
        let movedUp = gesture.start.offsetFromTop - position.offsetFromTop
        return min(position.distanceFromBottom, max(0, gesture.start.distanceFromBottom + movedUp))
    }

    /// Whether a user-role message is one the app sent on the person's behalf (a `/goal` round, background agents
    /// finishing, a queued task starting or resuming). Those show as the user's but nobody sent them, so they don't
    /// pull someone reading further up back to the end. (The texts are `AppTransport`'s display texts.)
    static func isAutomaticPrompt(_ text: String) -> Bool {
        automaticPromptPrefixes.contains { text.hasPrefix($0) }
    }

    static let automaticPromptPrefixes = ["↻ round ", "🤖 Background agents finished", "🚀 queue (resuming): ",
                                          "🚀 queue: "]

    private mutating func userMoved(to position: Position) {
        let now = Self.effectiveDistance(position, gesture: gesture) <= Self.threshold
        guard now != following else { return }
        following = now
        // Measure the rest of the gesture from here, by the rule for the new state.
        if gesture != nil { gesture = Gesture(start: position, wasFollowing: now) }
    }
}
