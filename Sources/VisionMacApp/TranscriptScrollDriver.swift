import SwiftUI
import AppKit

/// Drives the transcript's `NSScrollView` (the one behind SwiftUI's `ScrollView`) by the rules of `TranscriptFollow`.
///
/// It tells the person's own scrolling apart from everything else by where it comes from, not by where the
/// transcript ends up: live-scroll notifications (trackpad gestures with their momentum, dragging the scroller),
/// mouse-wheel events over the transcript (a plain wheel posts no live-scroll notifications), and the scrolling keys
/// while the focus is inside it. Everything else that moves the content — a reply growing, a row folding, SwiftUI
/// laying out estimated heights, our own scrolls — is never read as the person scrolling away.
///
/// While following, it pins the end in view whenever the content or the visible area changes size, at most once per
/// turn of the run loop, without animation (a reply streams about thirty chunks a second). A pin that finds the
/// transcript already at the end does nothing, so pinning settles instead of feeding itself.
@MainActor
final class TranscriptScrollDriver {
    /// Tells the observed side (the jump button) when following turns on or off.
    var onFollowingChanged: ((Bool) -> Void)?
    /// Used only if the scroll view behind the transcript couldn't be found: SwiftUI's own scroll to the end.
    var fallbackScrollToEnd: ((_ animated: Bool) -> Void)?
    /// The transcript is pinned to an end that isn't there (see `checkEnd`): builds its scroll view afresh.
    var rebuild: (() -> Void)?
    /// Brings a row to the top of the visible area with SwiftUI's own scroll, which lays it out even when the lazy stack
    /// hasn't (set by the transcript). Used to find the row held in place when the first, rough step missed it.
    var scrollRowToTop: ((_ rowID: String) -> Void)?
    /// The person's own scrolling brought the top of the content within a screenful: time for the page before it.
    /// Called on a later turn of the run loop, never while a scroll notification is being handled.
    var onNearTop: (() -> Void)?

    private(set) var state = TranscriptFollow()
    private(set) weak var scrollView: NSScrollView?
    private weak var documentView: NSView?
    private weak var probe: NSView?

    var isAttached: Bool { scrollView != nil }

    // Observers are removed in `detach()`; kept nonisolated so a driver dropped without one still cleans up.
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var eventMonitor: Any?

    /// Set while we move the clip view ourselves: the bounds changes that follow are ours, not the person's.
    private var scrollingProgrammatically = false
    private var pinScheduled = false
    private var pinAnimatedRequested = false
    private var animating = false
    private var searching = false
    private var searchAttempts = 0
    /// Ends a wheel, key or mouse scroll once its events stop (they have no "ended" of their own).
    private var quietGeneration = 0
    /// Until when a mouse wheel or a scrolling key keeps the person's scroll open (a live-scroll end before then
    /// leaves the ending to the quiet check).
    private var quietDeadline: CFTimeInterval = 0
    private var liveScrolling = false
    /// When a live scroll last said anything: one that never posts its end (some scrolls only post the start) is
    /// ended once it has been quiet this long and the mouse is up, so pinning never stays suspended.
    private var lastLiveEvent: CFTimeInterval = 0
    private var liveWatchGeneration = 0
    static let liveSilenceLimit: TimeInterval = 1.0
    /// Where the transcript was the last time it moved, and how big the content and the visible area were when last
    /// seen: a move with no scroll event behind it (a click in the scroller's track, VoiceOver, another app driving it
    /// through accessibility) is told apart from layout by whether anything changed size in the same turn.
    private var lastPosition: TranscriptFollow.Position?
    private var lastDocHeight: CGFloat = 0
    private var lastClipSize: CGSize = .zero
    /// The content or the visible area changed size in this turn of the run loop (cleared on the next).
    private var sizeChangedThisTurn = false
    /// Counts size changes, so a move can tell whether one came after it in the same turn.
    private var sizeGeneration = 0
    /// A move nothing has explained yet, settled at the end of the turn: by then a size change that came with it
    /// (SwiftUI may move the content before it resizes it) or a live scroll that announces it afterwards (VoiceOver
    /// posts its live scroll after moving) has shown up.
    private struct UnexplainedMove {
        var from: TranscriptFollow.Position
        var resized: Bool
        var sizeGeneration: Int
    }
    private var unexplainedMove: UnexplainedMove?
    /// The mouse went down inside the transcript (a text selection dragged past its edge, the scroller's track):
    /// the person's scroll lasts while the button is held.
    private var mouseGesture = false
    /// When the mouse last went down in the transcript, and how tall the content was then: growth soon after is
    /// something the person opened (`TranscriptFollow.Event.userExpanded`), not new output.
    private var clickAt: CFTimeInterval = 0
    private var heightAtClick: CGFloat = 0
    private var expansionHandled = true
    /// How soon after a click growth still counts as the click's doing.
    static let expansionWindow: CFTimeInterval = 1.0
    /// A pin turned away by `maxPinsPerSecond`, to try once the second has passed (so the end is never left behind).
    private var throttledRetryScheduled = false
    /// Recent pin times: a guard against a layout that never settles (each pin changing the height again).
    private var recentPins: [CFTimeInterval] = []
    /// An earlier page going in above what the person is looking at (`preservingTopAnchor`): the first row on screen,
    /// how far its top was below the visible top and where it was in the content; and how far the visible top was
    /// below the top of the content and how tall the content was, for the first, rough step.
    private struct TopAnchor {
        var rowID: String?
        var rowOffset: CGFloat
        var rowContentY: CGFloat
        var offsetFromTop: CGFloat
        var height: CGFloat
        /// The rough step (by the content's growth) is made: from here on only the row itself moves the content.
        var grown = false
        /// How many times the row was asked to the top of the visible area (`scrollRowToTop`), to lay it out.
        var broughtIn = 0
        var generation: Int
    }
    private var topAnchor: TopAnchor?
    private var topAnchorGeneration = 0
    /// How long what the person is looking at is held in place after an earlier page went in: the lazy stack lays
    /// the rows around it out over a few passes, each moving it a little (its guesses at rows above becoming
    /// measurements), and each is put right.
    static let topAnchorWait: TimeInterval = 0.4
    /// The longest a hold lasts: on a slower Mac (or a busy one, twenty chats streaming) the stack can take a good part
    /// of a second to lay out rows of uneven height around what is held, so the hold ends when the row has stayed put
    /// for a few frames, not at a fixed time.
    static let topAnchorLimit: TimeInterval = 2
    /// How many frames in a row the held row must be found already in place before the hold lets go.
    static let topAnchorSteadyFrames = 6
    /// How many frames after the rough step the held row may stay out of sight before it is brought in.
    static let topAnchorBringInAfter = 2
    private var nearTopScheduled = false
    /// The laid-out rows' markers (`TranscriptRowMarker`), so the one on screen can be found.
    private let rowMarkers = NSHashTable<TranscriptRowMarker.MarkerView>.weakObjects()
    /// Rows are being held in place while an earlier page goes in: the transcript keeps its row markers meanwhile,
    /// even once no page is left above.
    var isHoldingRows: Bool { topAnchor != nil }

    /// The view at the very end of the content (`TranscriptEndMarker`). The lazy stack makes it when it lays the end out.
    fileprivate(set) weak var endMarker: NSView?
    private var endCheckScheduled = false
    /// Looks in a row that found the end missing. One proves nothing: a reply that just grew by a screenful has its end
    /// laid out on the next frame.
    private var endMisses = 0
    static let endMissesBeforeRebuild = 3
    /// How many times in a row the scroll view was built afresh without the end coming into view.
    private var rebuilds = 0
    /// How long after a pin the end is looked for: a few frames, for the stack to lay out what is there.
    static let endCheckDelay: TimeInterval = 0.1
    /// After this many in a row it is left alone until the end is seen again or asked for.
    static let maxRebuilds = 3

    /// How long after the last trackpad event or scrolling key the person counts as done scrolling.
    static let quietInterval: TimeInterval = 0.25
    /// The same for a plain mouse wheel, whose notches come one by one: a slow scroll up, a notch at a time, is one
    /// scroll (so it can add up past the threshold) instead of a run of nudges that each spring back.
    static let wheelQuietInterval: TimeInterval = 0.6
    /// The animated scroll's length (a message you sent, the jump button).
    static let animationDuration: TimeInterval = 0.2
    /// More pins than this in one second means the layout is feeding itself: stop until the next change.
    static let maxPinsPerSecond = 90

    // (A plain deinit: on Swift 6.1, CI's compiler, `nonisolated deinit` is refused, and either way a main-actor
    // class's deinit runs without the actor, which the observer and monitor fields allow.)
    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }

    // MARK: Events from the transcript

    /// Applies an event and pins if the rules say so: animated for a message you sent and the jump button.
    func send(_ event: TranscriptFollow.Event) {
        // A jump or a send after a click (the Jump button is itself a click over the transcript): what grows next is
        // rows loading on the way to the end, not something the person opened.
        if event == .jumpRequested || event == .userSent { expansionHandled = true }
        // Back to the end (or a chat shown afresh): rows held in place for a page that just came in above would pull
        // the transcript back from where it is going.
        switch event {
        case .userSent, .jumpRequested, .chatSwitched, .appeared:
            endTopAnchor()
            rebuilds = 0
        default: break
        }
        let wasFollowing = state.following
        let pin = state.handle(event)
        if state.following != wasFollowing { onFollowingChanged?(state.following) }
        guard pin else { return }
        switch event {
        case .userSent, .jumpRequested: schedulePin(animated: true)
        default: schedulePin(animated: false)
        }
    }

    // MARK: Finding the scroll view

    /// The probe inside the transcript's content moved to a window (or out of one).
    func probeMoved(_ view: NSView) {
        guard view.window != nil else {
            probeWent(view)
            return
        }
        probe = view
        searchAttempts = 0
        findScrollView()
    }

    /// A probe left its window for good. One that was replaced meanwhile (the scroll view was built afresh) takes nothing
    /// with it: the driver is already watching the new one.
    func probeWent(_ view: NSView) {
        guard probe == nil || probe === view else { return }
        detach()
    }

    /// Looks for the scroll view around the probe once; if the view isn't in place yet, again on the next turns.
    private func findScrollView() {
        guard !searching else { return }
        guard let probe, probe.window != nil else { return }
        if let found = probe.enclosingScrollView {
            if found !== scrollView || found.documentView !== documentView { attach(found) }
            return
        }
        searchAttempts += 1
        guard searchAttempts <= 10 else { return }
        searching = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.searching = false
                self.findScrollView()
            }
        }
    }

    /// Shows a chat afresh: the old observers go, the scroll view is found again, and following resumes at the end.
    func chatSwitched() {
        detach()
        searchAttempts = 0
        findScrollView()
        send(.chatSwitched)
    }

    private func attach(_ scroll: NSScrollView) {
        detach()
        scrollView = scroll
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ object: AnyObject?,
                     _ handler: @escaping @MainActor (TranscriptScrollDriver) -> Void) {
            observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            })
        }
        observe(NSScrollView.willStartLiveScrollNotification, scroll) { $0.liveScrollBegan() }
        observe(NSScrollView.didLiveScrollNotification, scroll) { $0.liveMoved() }
        observe(NSScrollView.didEndLiveScrollNotification, scroll) { $0.liveScrollEnded() }
        observe(NSView.boundsDidChangeNotification, clip) { $0.clipBoundsChanged() }
        observe(NSView.frameDidChangeNotification, clip) { $0.sizeChanged() }
        if let doc = scroll.documentView {
            documentView = doc
            doc.postsFrameChangedNotifications = true
            observe(NSView.frameDidChangeNotification, doc) { $0.sizeChanged() }
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown]) {
            [weak self] event in
            MainActor.assumeIsolated { self?.monitored(event) }
            return event
        }
        lastPosition = position()
        lastDocHeight = documentView?.frame.height ?? 0
        lastClipSize = clip.bounds.size
        unexplainedMove = nil
        if state.following { schedulePin(animated: false) }
    }

    /// Stops watching the scroll view (the transcript went away, or shows another chat).
    func detach() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        scrollView = nil
        documentView = nil
        liveScrolling = false
        mouseGesture = false
        expansionHandled = true
        liveWatchGeneration += 1
        lastPosition = nil
        unexplainedMove = nil
        quietDeadline = 0
        quietGeneration += 1
        endTopAnchor()
    }

    // MARK: The person scrolling

    private func liveScrollBegan() {
        liveScrolling = true
        lastLiveEvent = CACurrentMediaTime()
        beginUserScroll()
        watchLiveScroll()
    }

    /// Ends a live scroll whose end never comes, once it has been silent for `liveSilenceLimit` with the mouse up.
    private func watchLiveScroll() {
        liveWatchGeneration += 1
        let generation = liveWatchGeneration
        // Checked again once it could have been silent long enough: the limit after the last thing it said.
        let wait = max(Self.quietInterval, lastLiveEvent + Self.liveSilenceLimit - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.liveWatchGeneration == generation, self.liveScrolling else { return }
                let silent = CACurrentMediaTime() - self.lastLiveEvent >= Self.liveSilenceLimit
                if !silent || NSEvent.pressedMouseButtons & 1 != 0 {
                    self.watchLiveScroll()
                    return
                }
                self.liveScrollEnded()
            }
        }
    }

    private func liveScrollEnded() {
        liveScrolling = false
        // A wheel still turning or the mouse still held: the quiet check ends the scroll when they stop.
        let now = CACurrentMediaTime()
        if now < quietDeadline { return }
        if mouseHeld {
            scheduleQuietEnd(after: Self.quietInterval)
            return
        }
        endUserScroll()
    }

    private var mouseHeld: Bool { mouseGesture && NSEvent.pressedMouseButtons & 1 != 0 }

    private func beginUserScroll() {
        guard let position = position() else { return }
        send(.userScrollBegan(position))
    }

    /// A live scroll moving the transcript. If sending or the jump button ended the gesture under way, what is left
    /// of it (momentum, the fingers still moving) counts afresh from here.
    private func liveMoved() {
        lastLiveEvent = CACurrentMediaTime()
        if !liveScrolling {
            // A live scroll that never posted its start: watch it so it can't stay open for good.
            liveScrolling = true
            watchLiveScroll()
            // It moved the transcript before saying so (VoiceOver, the scroller's accessibility value): it started
            // where the transcript was before that move, not where it is now (measured from here while following,
            // the move itself would count for nothing).
            if let move = unexplainedMove {
                unexplainedMove = nil
                if !state.isUserScrolling { send(.userScrollBegan(move.from)) }
            }
        }
        if !state.isUserScrolling { beginUserScroll() }
        userMoved()
    }

    /// Where the person's scroll under way took the transcript. Nothing once it has ended (or a send, the jump button
    /// or a chat switch ended it): a late measurement then would read the app's own scroll as theirs.
    private func userMoved() {
        guard state.isUserScrolling, let position = position() else { return }
        send(.userScrolled(position))
        checkNearTop(position)
    }

    private func endUserScroll() {
        quietGeneration += 1
        quietDeadline = 0
        mouseGesture = false
        guard let position = position() else { return }
        send(.userScrollEnded(position))
        checkNearTop(position)
    }

    /// Wheel events over the transcript, scrolling keys inside it and the mouse going down in it: the person
    /// scrolling, by means that post no live-scroll notifications (a text selection dragged past the top edge
    /// scrolls the transcript too). Seen before the event is handled, so the gesture starts where the transcript was.
    private func monitored(_ event: NSEvent) {
        guard let scroll = scrollView, let window = scroll.window, event.window === window else { return }
        let quiet: TimeInterval
        switch event.type {
        case .scrollWheel:
            let point = scroll.convert(event.locationInWindow, from: nil)
            guard scroll.visibleRect.contains(point) else { return }
            // A plain wheel's notches have no phase; a trackpad's events do (and post live-scroll notifications).
            let discrete = event.phase.isEmpty && event.momentumPhase.isEmpty
            quiet = discrete ? Self.wheelQuietInterval : Self.quietInterval
            if discrete {
                quietDeadline = CACurrentMediaTime() + quiet
            } else {
                // The fingers are still on the trackpad: the live scroll they make is not silent.
                lastLiveEvent = CACurrentMediaTime()
            }
        case .keyDown:
            guard Self.scrollingKeys.contains(event.keyCode),
                  let responder = window.firstResponder as? NSView, responder.isDescendant(of: scroll) else { return }
            // Arrow keys in something you're typing into move the caret, not the transcript.
            if let text = responder as? NSTextView, text.isEditable { return }
            quiet = Self.quietInterval
            quietDeadline = CACurrentMediaTime() + quiet
        case .leftMouseDown:
            let point = scroll.convert(event.locationInWindow, from: nil)
            guard scroll.visibleRect.contains(point) else { return }
            // Ends once the button is up (a drag's own tracking loop never shows us the mouse-up).
            mouseGesture = true
            clickAt = CACurrentMediaTime()
            heightAtClick = documentView?.frame.height ?? 0
            expansionHandled = false
            quiet = Self.quietInterval
        default:
            return
        }
        beginUserScroll()
        // Where the event took the transcript, once it has been handled.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.userMoved() }
        }
        scheduleQuietEnd(after: quiet)
    }

    /// Page Up, Page Down, Home, End, and the up and down arrows.
    static let scrollingKeys: Set<UInt16> = [0x74, 0x79, 0x73, 0x77, 0x7E, 0x7D]

    private func scheduleQuietEnd(after interval: TimeInterval) {
        quietGeneration += 1
        let generation = quietGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            // A live scroll still under way ends with its own notification.
            guard let self, self.quietGeneration == generation, !self.liveScrolling else { return }
            if self.mouseHeld {
                self.scheduleQuietEnd(after: Self.quietInterval)
                return
            }
            self.endUserScroll()
        }
    }

    private func clipBoundsChanged() {
        let current = position()
        let height = documentView?.frame.height ?? 0
        let clipSize = scrollView?.contentView.bounds.size ?? .zero
        // Anything resized in this turn, including a change whose own notification hasn't reached us yet (the clip
        // view clamps its origin to a shrunken document before we hear the document shrank).
        let resized = sizeChangedThisTurn || abs(height - lastDocHeight) > 0.5
            || abs(clipSize.height - lastClipSize.height) > 0.5 || abs(clipSize.width - lastClipSize.width) > 0.5
        let from = lastPosition
        lastPosition = current
        lastDocHeight = height
        lastClipSize = clipSize
        if scrollingProgrammatically {
            send(.programmaticScroll)
            return
        }
        if topAnchor != nil, !state.isUserScrolling {
            // Rows held in place while an earlier page goes in: the stack laying rows out, or the row brought in. Ours.
            send(.programmaticScroll)
            return
        }
        if state.isUserScrolling, var anchor = topAnchor {
            // The person moved on while their rows were held in place: what they see now is what is held.
            if let offset = anchorRowOffset() { anchor.rowOffset = offset }
            if !anchor.grown, let current { anchor.offsetFromTop = current.offsetFromTop }
            topAnchor = anchor
        }
        if state.isUserScrolling {
            // The person's scroll moving the transcript (a wheel's smooth scroll, a key's animated page).
            userMoved()
            return
        }
        guard !animating, current != nil else { return }
        if var move = unexplainedMove {
            // More of the same turn's move: it still started where the first part did.
            move.resized = move.resized || resized
            unexplainedMove = move
            return
        }
        guard let from else {
            if state.following { schedulePin(animated: false) }
            return
        }
        unexplainedMove = UnexplainedMove(from: from, resized: resized, sizeGeneration: sizeGeneration)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.settleUnexplainedMove() }
        }
    }

    /// A move with no scroll event and nothing resized in its turn is the person's, made some other way (the
    /// scroller's track, VoiceOver): up and away breaks away, back down near the end resumes. A move that came with a
    /// size change is SwiftUI laying out (rows realized or folded, the window resized), and while following it goes
    /// back to the end. Pins asked for meanwhile wait for this, so a move of theirs isn't snatched back first.
    private func settleUnexplainedMove() {
        guard let move = unexplainedMove else { return }
        unexplainedMove = nil
        // A pin asked for while this waited (animated for a message sent, the jump button) is this one's to make.
        let animated = pinAnimatedRequested
        pinAnimatedRequested = false
        // A scroll of theirs took it over, or an animated scroll is on its way (its landing pins).
        guard !state.isUserScrolling, !animating, let current = position() else { return }
        let layout = move.resized || sizeGeneration != move.sizeGeneration
        if !layout {
            let movedUp = current.offsetFromTop < move.from.offsetFromTop - 0.5
            let movedDown = current.offsetFromTop > move.from.offsetFromTop + 0.5
            if (movedUp && state.following) || (movedDown && !state.following) {
                send(.userScrollBegan(move.from))
                send(.userScrollEnded(current))
                return
            }
        }
        guard state.following else { return }
        pin(animated: animated)
    }

    private func sizeChanged() {
        if let scroll = scrollView, scroll.documentView !== documentView {
            // SwiftUI put a new document view in: watch that one instead.
            attach(scroll)
            return
        }
        sizeGeneration += 1
        lastDocHeight = documentView?.frame.height ?? 0
        lastClipSize = scrollView?.contentView.bounds.size ?? .zero
        if !sizeChangedThisTurn {
            sizeChangedThisTurn = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.sizeChangedThisTurn = false }
            }
        }
        // An earlier page laid out above what the person is looking at: put it back where it was, before anything is
        // drawn. The growth is ours, not something they opened, nor them scrolling.
        if topAnchor != nil {
            restoreTopAnchor()
            // And once more after this turn's layout, for rows whose place is set after the content's size.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { _ = self?.restoreTopAnchor() }
            }
            send(.earlierRowsAdded)
            return
        }
        // A jump in height (a card opening, not a streamed chunk) right after a click in the transcript: theirs.
        if !expansionHandled, !animating, !scrollingProgrammatically,
           CACurrentMediaTime() - clickAt < Self.expansionWindow,
           let doc = documentView, doc.frame.height - heightAtClick >= TranscriptFollow.threshold,
           let position = position() {
            expansionHandled = true
            send(.userExpanded(position))
            return
        }
        send(.contentChanged)
    }

    // MARK: Earlier rows coming in above

    /// Makes `change` (rows added above what the person is looking at: the page before the transcript's window) and
    /// keeps what was on screen where it was, as if nothing had come in: the first row on screen is noted with how far
    /// it is below the visible top, and the visible top follows it as the rows above are laid out (see
    /// `TranscriptAnchor`). It is the app's change, not the person's: it never breaks away or resumes following, and
    /// the click on "Load earlier messages" that may have asked for it is not taken for opening something. A scroll
    /// of theirs under way carries on from the same rows (`earlierRowsShifted`).
    ///
    /// Held while following too: the end is pinned on the next turn (which lets the hold go), and until then the
    /// page above must not show where the person's rows were for a frame; nor may it move what they see in the
    /// middle of a scroll that started at the end, where nothing is pinned until the scroll ends.
    func preservingTopAnchor(_ change: () -> Void) {
        // The click that asked for it (the button is over the transcript) is answered: growth after it is this.
        expansionHandled = true
        guard !animating, let scroll = scrollView, let doc = scroll.documentView,
              let position = position() else {
            change()
            return
        }
        topAnchorGeneration += 1
        let generation = topAnchorGeneration
        let row = firstVisibleRow()
        topAnchor = TopAnchor(rowID: row?.id, rowOffset: row?.offset ?? 0, rowContentY: row?.contentY ?? 0,
                              offsetFromTop: position.offsetFromTop, height: doc.frame.height,
                              generation: generation)
        change()
        // Laid out now if SwiftUI can, so the content is put back before anything is drawn. If it lays out later,
        // the content's new size arrives in `sizeChanged`, still before the frame is drawn.
        scroll.layoutSubtreeIfNeeded()
        restoreTopAnchor()
        watchTopAnchor(generation: generation, turnsLeft: Self.topAnchorTurns)
        watchTopAnchorFrames(generation: generation, started: CACurrentMediaTime(), steady: 0, missed: 0)
    }

    /// How many turns of the run loop after an earlier page went in the row on screen is checked on at once, besides
    /// each change of the content's size: the stack lays the rows around it out once it is scrolled to them.
    static let topAnchorTurns = 8

    private func watchTopAnchor(generation: Int, turnsLeft: Int) {
        guard turnsLeft > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.topAnchor?.generation == generation else { return }
                self.restoreTopAnchor()
                self.watchTopAnchor(generation: generation, turnsLeft: turnsLeft - 1)
            }
        }
    }

    /// Then once a frame, until the held row has been found in place for `topAnchorSteadyFrames` frames running (and
    /// at least `topAnchorWait` has gone by), or `topAnchorLimit` is reached. A row still out of sight a couple of
    /// frames after the rough step (the stack's guesses at the rows above were off by more than it showed) is brought
    /// to the top, which lays it out; from there it is put exactly where it was.
    private func watchTopAnchorFrames(generation: Int, started: CFTimeInterval, steady: Int, missed: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.topAnchor?.generation == generation else { return }
                let result = self.restoreTopAnchor()
                var missed = result == .notFound ? missed + 1 : 0
                let steady = result == .inPlace ? steady + 1 : 0
                let elapsed = CACurrentMediaTime() - started
                if elapsed >= Self.topAnchorLimit
                    || (steady >= Self.topAnchorSteadyFrames && elapsed >= Self.topAnchorWait) {
                    self.endTopAnchor()
                    return
                }
                if missed >= Self.topAnchorBringInAfter, !self.state.isUserScrolling {
                    self.bringAnchorRowIn()
                    missed = 0
                }
                self.watchTopAnchorFrames(generation: generation, started: started, steady: steady, missed: missed)
            }
        }
    }

    /// Asks SwiftUI to scroll the held row to the top (a few times a hold at most), so the stack lays it out and its
    /// marker says where it is; then puts it back exactly.
    private func bringAnchorRowIn() {
        guard var anchor = topAnchor, anchor.grown, anchor.broughtIn < 3, let id = anchor.rowID,
              let bring = scrollRowToTop else { return }
        anchor.broughtIn += 1
        topAnchor = anchor
        scrollingProgrammatically = true
        bring(id)
        scrollView?.layoutSubtreeIfNeeded()
        scrollingProgrammatically = false
        restoreTopAnchor()
    }

    /// Puts what the person was looking at back where it was on screen.
    ///
    /// The rows that are laid out are the ones around the visible area as it was, so the row held in place is
    /// usually not among them at first (its place now is a guess of the stack's). The first step moves the visible
    /// top down by the content's growth, which brings it about back on screen; once the stack has laid it out there,
    /// the row itself says exactly where it is, and every pass after that is put right by it.
    /// Says whether the held row was found already in place, found and moved back, or not found (not laid out).
    @discardableResult
    private func restoreTopAnchor() -> AnchorRestore {
        guard var anchor = topAnchor else { return .notFound }
        guard let scroll = scrollView, let doc = scroll.documentView else {
            endTopAnchor()
            return .notFound
        }
        var foundRow = false
        let clip = scroll.contentView
        var target = clip.bounds
        if anchor.rowID != nil, let offset = anchorRowOffset() {
            foundRow = true
            target.origin.y = TranscriptAnchor.originY(keepingRowAt: anchor.rowOffset, rowNow: offset,
                                                       originY: target.origin.y, flipped: doc.isFlipped)
        } else if !anchor.grown {
            let height = doc.frame.height
            // No new height yet (a size change of the visible area): wait for it.
            guard abs(height - anchor.height) > 0.5 else { return .notFound }
            anchor.grown = true
            topAnchor = anchor
            // With no row to go by, this is all there is.
            if anchor.rowID == nil { endTopAnchor() }
            let offset = TranscriptAnchor.restoredOffset(offsetFromTop: anchor.offsetFromTop,
                                                         heightBefore: anchor.height, heightAfter: height)
            target.origin.y = TranscriptAnchor.originY(offsetFromTop: offset, documentMinY: doc.frame.minY,
                                                       documentMaxY: doc.frame.maxY, visibleHeight: target.height,
                                                       flipped: doc.isFlipped)
        } else {
            return .notFound
        }
        let origin = clip.constrainBoundsRect(target).origin
        guard abs(origin.y - clip.bounds.origin.y) > 0.5 else { return foundRow ? .inPlace : .notFound }
        let before = position()
        scrollingProgrammatically = true
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        scrollingProgrammatically = false
        // A scroll of the person's under way is measured from where it started: that place moved with the rows.
        if state.isUserScrolling, let before, let after = position() {
            send(.earlierRowsShifted(after.offsetFromTop - before.offsetFromTop))
        }
        return foundRow ? .moved : .notFound
    }

    enum AnchorRestore { case inPlace, moved, notFound }

    private func endTopAnchor() {
        topAnchor = nil
    }

    /// A row marker came on screen, or went.
    func rowMarkerMoved(_ marker: TranscriptRowMarker.MarkerView) {
        if marker.window != nil { rowMarkers.add(marker) } else { rowMarkers.remove(marker) }
    }

    /// Where `marker`'s row is: how far its top is below the visible top (negative: above it, out of sight), and its
    /// place in the content. Nothing for a marker the stack has put away (its row is no longer laid out).
    private func place(of marker: NSView) -> (offset: CGFloat, contentY: CGFloat)? {
        guard let scroll = scrollView, let doc = scroll.documentView, marker.window === scroll.window,
              !marker.isHiddenOrHasHiddenAncestor, marker.isDescendant(of: doc) else { return nil }
        let clip = scroll.contentView
        let frame = marker.convert(marker.bounds, to: clip)
        let offset = clip.isFlipped ? frame.minY - clip.bounds.minY : clip.bounds.maxY - frame.maxY
        return (offset, marker.convert(marker.bounds, to: doc).minY)
    }

    /// The first row whose top is on screen (or, under a row taller than the screen, that row), by its marker.
    private func firstVisibleRow() -> (id: String, offset: CGFloat, contentY: CGFloat)? {
        var onScreen: (id: String, offset: CGFloat, contentY: CGFloat)?
        var above: (id: String, offset: CGFloat, contentY: CGFloat)?
        let visible = scrollView?.contentView.bounds.height ?? 0
        for marker in rowMarkers.allObjects {
            guard let place = place(of: marker) else { continue }
            if place.offset >= 0 {
                if place.offset < visible, place.offset < (onScreen?.offset ?? .infinity) {
                    onScreen = (marker.rowID, place.offset, place.contentY)
                }
            } else if place.offset > (above?.offset ?? -.infinity) {
                above = (marker.rowID, place.offset, place.contentY)
            }
        }
        return onScreen ?? above
    }

    /// Where the row held in place is now, if the stack has laid it out since the page above went in. (Until it has,
    /// its marker still sits where the row was, a place that says nothing about where the row is now.)
    private func anchorRowOffset() -> CGFloat? {
        guard let anchor = topAnchor, let id = anchor.rowID else { return nil }
        // An id can repeat (providers that number tool calls afresh each turn), so of the rows by that id, the one
        // nearest to where the page's height would have put it.
        // (A flipped document's y grows down, so rows below what came in move down by its height.)
        let grown = documentView.map { $0.isFlipped ? $0.frame.height - anchor.height : 0 } ?? 0
        let expected = anchor.rowContentY + grown
        var best: (offset: CGFloat, miss: CGFloat)?
        for marker in rowMarkers.allObjects where marker.rowID == id {
            guard let place = place(of: marker), abs(place.contentY - anchor.rowContentY) > 0.5 else { continue }
            let miss = abs(place.contentY - expected)
            if miss < (best?.miss ?? .infinity) { best = (place.offset, miss) }
        }
        return best?.offset
    }

    /// The person's scroll left the visible top within a screenful of the content's top: asks for the page before.
    private func checkNearTop(_ position: TranscriptFollow.Position) {
        // A scroll that ended still following goes back to the end: nothing above is about to be read.
        guard onNearTop != nil, !nearTopScheduled, topAnchor == nil, !(state.following && !state.isUserScrolling),
              let clip = scrollView?.contentView,
              position.offsetFromTop < clip.bounds.height else { return }
        nearTopScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.nearTopScheduled = false
                self.onNearTop?()
            }
        }
    }

    // MARK: Pinning

    /// Where the transcript is scrolled: the visible top below the content's top, and the visible bottom above its end.
    func position() -> TranscriptFollow.Position? {
        guard let scroll = scrollView, let doc = scroll.documentView else { return nil }
        let clip = scroll.contentView
        let bounds = clip.bounds
        let bottom = bottomOrigin(clip: clip, doc: doc)
        if doc.isFlipped {
            return .init(offsetFromTop: bounds.minY - doc.frame.minY, distanceFromBottom: bottom.y - bounds.minY)
        }
        return .init(offsetFromTop: doc.frame.maxY - bounds.maxY, distanceFromBottom: bounds.minY - bottom.y)
    }

    /// The clip view's origin with the end of the content at the bottom of the visible area (insets included).
    private func bottomOrigin(clip: NSClipView, doc: NSView) -> NSPoint {
        var proposed = clip.bounds
        // Past the end, then let the clip view clamp it to the furthest it can go.
        proposed.origin.y = doc.isFlipped ? doc.frame.maxY : doc.frame.minY - proposed.height
        return clip.constrainBoundsRect(proposed).origin
    }

    /// Pins on the next turn of the run loop: however many changes come in one turn, one pin.
    private func schedulePin(animated: Bool) {
        if animated { pinAnimatedRequested = true }
        guard !pinScheduled else { return }
        pinScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pinScheduled = false
                // A move still to be settled goes first (it pins, as asked, if it wasn't the person's).
                guard self.unexplainedMove == nil else { return }
                let animated = self.pinAnimatedRequested
                self.pinAnimatedRequested = false
                self.pin(animated: animated)
            }
        }
    }

    private func pin(animated: Bool) {
        // Following may have stopped since (the person started scrolling): a pin then would snatch it back.
        guard state.following, !state.isUserScrolling else { return }
        // Following, the end is what stays in view: rows held in place for a page that came in above would pull the
        // transcript back up after this.
        endTopAnchor()
        guard let scroll = scrollView, let doc = scroll.documentView else {
            fallbackScrollToEnd?(animated)
            return
        }
        // An animated scroll in flight is followed by a pin when it lands.
        guard !animating else { return }
        scheduleEndCheck()
        let clip = scroll.contentView
        let target = bottomOrigin(clip: clip, doc: doc)
        guard abs(target.y - clip.bounds.origin.y) > 0.5 else { return }
        let now = CACurrentMediaTime()
        recentPins.removeAll { now - $0 > 1 }
        guard recentPins.count < Self.maxPinsPerSecond else {
            // Once the second has passed, one more try: a pin turned away here may have been the last change's.
            guard !throttledRetryScheduled else { return }
            throttledRetryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.throttledRetryScheduled = false
                    self.schedulePin(animated: false)
                }
            }
            return
        }
        recentPins.append(now)
        if animated {
            animating = true
            scrollingProgrammatically = true
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = Self.animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clip.animator().setBoundsOrigin(target)
            }, completionHandler: { [weak self, weak scroll] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scrollingProgrammatically = false
                    self.animating = false
                    if let scroll { scroll.reflectScrolledClipView(scroll.contentView) }
                    // The end may have moved while we were on the way (rows laid out, the reply grew).
                    self.schedulePin(animated: false)
                }
            })
        } else {
            scrollingProgrammatically = true
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
            scrollingProgrammatically = false
        }
    }

    // MARK: The end really being there

    private func scheduleEndCheck() {
        guard rebuild != nil, !endCheckScheduled else { return }
        endCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.endCheckDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endCheckScheduled = false
                self.checkEnd()
            }
        }
    }

    /// Whether the end of the content is laid out and in view, give or take the space under it.
    var endInView: Bool {
        guard let marker = endMarker, let clip = scrollView?.contentView, marker.isDescendant(of: clip) else { return false }
        let end = marker.convert(marker.bounds, to: clip)
        return end.maxY >= clip.bounds.minY - 40 && end.minY <= clip.bounds.maxY + 40
    }

    /// Pinned to the end, the last row must be there to see. The content's height is partly the lazy stack's guess (the
    /// rows it hasn't laid out), and when a chat is opened just as rows arrive the guessed end can lie well past
    /// everything it lays out: the chat was an empty pane, and neither SwiftUI's own scroll nor going up a screenful
    /// and back brought the rows in. The scroll view is built afresh instead, as when the chat is first shown.
    private func checkEnd() {
        guard state.following, !state.isUserScrolling, !animating, topAnchor == nil,
              let scroll = scrollView, scroll.window != nil, scroll.contentView.bounds.height > 1 else {
            endMisses = 0
            return
        }
        guard !endInView else {
            endMisses = 0
            rebuilds = 0
            return
        }
        // Not at the end of the content yet (it grew meanwhile): there first.
        if let position = position(), abs(position.distanceFromBottom) > 2 {
            schedulePin(animated: false)
            return
        }
        guard rebuilds < Self.maxRebuilds else { return }
        endMisses += 1
        guard endMisses >= Self.endMissesBeforeRebuild else {
            scheduleEndCheck()
            return
        }
        endMisses = 0
        rebuilds += 1
        // (The new scroll view is pinned, and looked at again, once its probe finds it.)
        rebuild?()
    }
}

/// A tiny view at the very end of the transcript, so the driver can tell whether the end is really there
/// (`TranscriptScrollDriver.checkEnd`).
struct TranscriptEndMarker: NSViewRepresentable {
    let driver: TranscriptScrollDriver

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        driver.endMarker = view
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) { driver.endMarker = view }

    final class MarkerView: NSView {
        // Never in the way of a click or a text selection.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// A tiny view at the top of a row near the window's top, so the driver can find the row on screen when an earlier
/// page goes in above it, and keep it there (`TranscriptScrollDriver.preservingTopAnchor`). Only the first rows of a
/// window that has pages above it carry one: the rest never need it.
struct TranscriptRowMarker: NSViewRepresentable {
    let rowID: String
    let driver: TranscriptScrollDriver

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.rowID = rowID
        view.driver = driver
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        view.rowID = rowID
        guard view.driver !== driver else { return }
        view.driver = driver
        driver.rowMarkerMoved(view)
    }

    final class MarkerView: NSView {
        var rowID = ""
        weak var driver: TranscriptScrollDriver?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            driver?.rowMarkerMoved(self)
        }

        // Never in the way of a click or a text selection.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// A tiny view inside the transcript's content that finds the `NSScrollView` around it for the driver.
struct TranscriptScrollProbe: NSViewRepresentable {
    let driver: TranscriptScrollDriver

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.driver = driver
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        guard view.driver !== driver else { return }
        view.driver?.detach()
        view.driver = driver
        driver.probeMoved(view)
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: ()) {
        view.driver?.probeWent(view)
        view.driver = nil
    }

    final class ProbeView: NSView {
        weak var driver: TranscriptScrollDriver?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            driver?.probeMoved(self)
        }

        // Never in the way of a click or a text selection.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
