import CoreGraphics

/// Which part of a chat the transcript shows: its newest page of entries, plus any earlier pages the person scrolled
/// up into.
///
/// A chat that has run for hours holds thousands of entries, and the transcript lays its rows out again (and diffs
/// them) on every streamed chunk. Laying out only the newest page keeps that work the size of a page, not of the
/// chat. Scrolling up near the top brings the page before it in; following the end again lets the extra pages go.
///
/// The window is kept as the id of its first entry, so rows added at the end (or above messages still waiting) never
/// move it. The index it was last found at is kept too: it makes finding it again one comparison, and it is where the
/// window starts if that entry has gone (a waiting message merged into another one). A value with no UI in it, so
/// every rule is unit-tested.
struct TranscriptWindow: Equatable {
    /// About how many entries a page holds...
    static let pageEntries = 150
    /// ...and at least how many rows: a long run of tool calls folds into one line, so 150 entries of them can be a
    /// handful of rows, less than a screenful.
    static let pageRows = 40
    /// The most entries a page takes however few rows they make, so one page never costs as much as a whole chat.
    static let maxPageEntries = 600
    /// How much further back a full page may reach to start where a run of tool calls starts, rather than cut one in
    /// two. A run longer than this (hundreds of calls in a row) is cut.
    static let boundarySlack = 150

    /// Whether the window has been put anywhere yet. One that hasn't (a chat drawn before the transcript placed it,
    /// or one no longer shown) is the newest page wherever the end now is, so the first drawing of a long chat is of
    /// a page, never of every entry it has.
    private(set) var placed = false
    /// The first entry shown; nil: the chat from its first entry.
    private(set) var startID: String?
    /// Where that entry was when the window was last placed.
    private(set) var startHint = 0

    init() {}

    /// Where the shown entries start in `entries`.
    func start(in entries: [ChatEntry]) -> Int {
        guard placed else { return Self.pageStart(in: entries, before: entries.count) }
        guard let startID, !entries.isEmpty else { return 0 }
        if startHint < entries.count, entries[startHint].id == startID { return startHint }
        // Rows going or coming above it (a todo list moved to the end, a compaction's divider) shift it a step or two,
        // so it is looked for outward from where it was. The nearest one, too, because an id can repeat: some
        // providers number their tool calls afresh each turn ("call-0"), and the newest of those is nowhere near.
        let count = entries.count
        var distance = 1
        while startHint - distance >= 0 || startHint + distance < count {
            let below = startHint - distance
            let above = startHint + distance
            if below >= 0, below < count, entries[below].id == startID { return below }
            if above < count, entries[above].id == startID { return above }
            distance += 1
        }
        // It has gone: where it was, moved back to where a window can start.
        var index = min(startHint, entries.count - 1)
        let floor = max(0, index - Self.boundarySlack)
        while index > floor, !Self.canStart(entries, at: index) { index -= 1 }
        return index
    }

    /// How many entries are above the window (not shown).
    func hiddenCount(in entries: [ChatEntry]) -> Int { start(in: entries) }

    /// Back to the newest page: a chat shown afresh, the jump to the end, a message sent.
    mutating func showLatest(in entries: [ChatEntry]) {
        place(at: Self.pageStart(in: entries, before: entries.count), in: entries)
    }

    /// One more page above the window. Returns whether there was one.
    @discardableResult
    mutating func showEarlier(in entries: [ChatEntry]) -> Bool {
        let current = start(in: entries)
        guard current > 0 else { return false }
        place(at: Self.pageStart(in: entries, before: current), in: entries)
        return true
    }

    /// While the transcript follows its end: once the window has grown past two newest pages (earlier pages were read,
    /// then the person came back down, or a long turn added rows), it goes back to the newest page. Returns whether
    /// it changed.
    @discardableResult
    mutating func boundWhileFollowing(in entries: [ChatEntry]) -> Bool {
        let current = start(in: entries)
        // The newest page holds at least `pageEntries` (or is the whole chat): a window of no more than two of those
        // can't be past two newest pages, and is told so without walking back for the page. This runs on every
        // streamed chunk while following.
        guard entries.count - current > 2 * Self.pageEntries else { return false }
        let latest = Self.pageStart(in: entries, before: entries.count)
        guard current < latest, entries.count - current > 2 * (entries.count - latest) else { return false }
        place(at: latest, in: entries)
        return true
    }

    /// After entries came or went: the window's first entry found again (or, if it has gone, the entry the window
    /// starts at now), so finding it stays one comparison.
    mutating func repair(in entries: [ChatEntry]) {
        guard placed, startID != nil else { return }
        place(at: start(in: entries), in: entries)
    }

    private mutating func place(at index: Int, in entries: [ChatEntry]) {
        // No rows yet (a chat still being read from disk, or one whose rows were let go): nowhere to put it. Left
        // unplaced, the rows that arrive are drawn from their newest page, not from their first entry.
        guard !entries.isEmpty else {
            self = TranscriptWindow()
            return
        }
        placed = true
        if index <= 0 || index >= entries.count {
            startID = nil
            startHint = 0
        } else {
            startID = entries[index].id
            startHint = index
        }
    }

    // MARK: Pages

    /// Where the page that ends just before `end` starts: back from `end` until it holds `pageEntries` entries and
    /// `pageRows` rows (or `maxPageEntries` entries), then on back to where a window can start.
    static func pageStart(in entries: [ChatEntry], before end: Int) -> Int {
        var index = min(end, entries.count)
        var count = 0
        var rows = 0
        // Finished tool calls in a row, walking back: they fold into one line once there are enough of them.
        var run = 0
        func folded(_ run: Int) -> Int { run >= TranscriptLayout.minimumGroup ? 1 : run }
        while index > 0 {
            index -= 1
            count += 1
            if TranscriptLayout.foldable(entries[index]) {
                run += 1
            } else {
                rows += folded(run) + 1
                run = 0
            }
            let full = (count >= pageEntries && rows + folded(run) >= pageRows) || count >= maxPageEntries
            guard full else { continue }
            if canStart(entries, at: index) || count >= maxPageEntries + boundarySlack { return index }
        }
        return 0
    }

    /// Whether a window can start at `index`: not inside a run of tool calls that fold into one line (the line would
    /// be cut in two, and change its identity when the page above came in), and not at an entry that moves (a todo
    /// list is moved to the end when it changes; a waiting message can be merged into another).
    static func canStart(_ entries: [ChatEntry], at index: Int) -> Bool {
        guard index > 0 else { return true }
        let entry = entries[index]
        if case .todos = entry.kind { return false }
        if entry.message?.steer == .waiting { return false }
        return !(TranscriptLayout.foldable(entry) && TranscriptLayout.foldable(entries[index - 1]))
    }
}

/// Keeping what the person is looking at in place while rows come in above it (an earlier page of the chat).
///
/// The first row on screen is noted with how far its top is below the visible top; once the rows above are laid out,
/// the visible top moves by however far that row moved, and it is back where it was on screen. If no row could be
/// noted, the content's height change stands in for it: everything from the window's old first row down moved down
/// by what was added above.
enum TranscriptAnchor {
    /// The clip view's origin (y) that brings a row now `rowNow` below the visible top back to `keepingRowAt` below
    /// it. A flipped document's y grows down, so the origin follows the row; an unflipped one's grows up.
    static func originY(keepingRowAt before: CGFloat, rowNow now: CGFloat, originY: CGFloat, flipped: Bool) -> CGFloat {
        flipped ? originY + (now - before) : originY - (now - before)
    }

    /// The visible top's new distance below the top of the content, for one that was `offsetFromTop` below it while
    /// the content was `heightBefore` tall and is now `heightAfter` tall (never above the top).
    static func restoredOffset(offsetFromTop: CGFloat, heightBefore: CGFloat, heightAfter: CGFloat) -> CGFloat {
        max(0, offsetFromTop + (heightAfter - heightBefore))
    }

    /// The clip view's origin (y) that puts the visible top `offsetFromTop` below the top of a document whose frame
    /// spans `documentMinY...documentMaxY`, with `visibleHeight` points on screen. A flipped document's y grows down
    /// from its top; an unflipped one's grows up from its bottom.
    static func originY(offsetFromTop: CGFloat, documentMinY: CGFloat, documentMaxY: CGFloat,
                        visibleHeight: CGFloat, flipped: Bool) -> CGFloat {
        flipped ? documentMinY + offsetFromTop : documentMaxY - offsetFromTop - visibleHeight
    }
}

extension SessionVM {
    /// The shown chat's transcript goes back to its newest page.
    func showLatestTranscriptPage() { changeTranscriptWindow { $0.showLatest(in: $1) } }

    /// One more page above the transcript's window. Returns whether there was one.
    @discardableResult
    func showEarlierTranscriptPage() -> Bool {
        var shown = false
        changeTranscriptWindow { shown = $0.showEarlier(in: $1) }
        return shown
    }

    /// See `TranscriptWindow.boundWhileFollowing`.
    func boundTranscriptWindowWhileFollowing() { changeTranscriptWindow { $0.boundWhileFollowing(in: $1) } }

    /// See `TranscriptWindow.repair`.
    func repairTranscriptWindow() { changeTranscriptWindow { $0.repair(in: $1) } }

    /// Whether there are entries above the transcript's window. (Cheap: a window from the first entry has no id.)
    var hasEarlierTranscriptPage: Bool {
        (!transcriptWindow.placed || transcriptWindow.startID != nil) && transcriptWindow.start(in: entries) > 0
    }

    /// The transcript no longer shows this chat: its window goes back to unplaced, so the next time it's shown its
    /// first drawing is of its newest page, not of every row added since pages were read here long ago.
    func letTranscriptWindowGo() { changeTranscriptWindow { window, _ in window = TranscriptWindow() } }

    /// Changes the window on a copy and stores it only if it changed: storing tells the transcript to redraw.
    private func changeTranscriptWindow(_ change: (inout TranscriptWindow, [ChatEntry]) -> Void) {
        var window = transcriptWindow
        change(&window, entries)
        if window != transcriptWindow { transcriptWindow = window }
    }
}
