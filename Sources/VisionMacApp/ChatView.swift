import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VisionHarnessCore

/// The conversation: transcript, permission prompts, and the composer.
///
/// Each is a view of its own, so each redraws only for what it shows: the transcript for the chat's rows (every
/// streamed chunk), the composer for typing, the gates for a permission question. A keystroke never re-runs the
/// transcript, and a streamed chunk never re-runs the composer. They share where the transcript is scrolled
/// (`TranscriptScroll`), a reference: sending brings the end back into view.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    @State private var scroll = TranscriptScroll()

    private var sparkConfirmShown: Binding<Bool> {
        Binding(get: { model.spark.confirmTarget != nil },
                set: { if !$0 { model.spark.confirmTarget = nil } })
    }
    private var sparkConfirmTitle: String {
        guard let t = model.spark.confirmTarget else { return "" }
        return "Switch \(t.box.name) to \(t.model.title)?"
    }
    private var sparkConfirmMessage: String {
        guard let t = model.spark.confirmTarget else { return "" }
        let current = t.box.status?.activeModel?.title
        return (current.map { "\($0) stops, then " } ?? "")
            + "\(t.model.title) loads (\(t.duration), \(t.model.window.formatted())-token context). Every chat using \(t.box.name) follows it automatically (and OpenClaw, if the box runs it); "
            + "if it fails to load, the previous model comes back."
    }

    var body: some View {
        VStack(spacing: 0) {
            TranscriptView(session: session, scroll: scroll)
            ChatGates(session: session)
            ChatComposer(session: session, scroll: scroll)
        }
        .background(Theme.canvas)
        .enlargesPictures()
        .alert(sparkConfirmTitle, isPresented: sparkConfirmShown) {
            Button("Switch") {
                if let target = model.spark.confirmTarget {
                    Task { await model.spark.swapReporting(target.box, to: target.model.key) }
                }
                model.spark.confirmTarget = nil
            }
            Button("Cancel", role: .cancel) { model.spark.confirmTarget = nil }
        } message: {
            Text(sparkConfirmMessage)
        }
    }
}

/// Whether the transcript follows its newest output. It does until the person scrolls away from the end themselves
/// (then they are left where they are, reading), and again once they scroll back down, send, jump to the end or
/// switch chats. `following` is observed, but read only by the jump button, so scrolling redraws nothing else; the
/// rules are `TranscriptFollow`'s, and the driver applies them to the scroll view behind the transcript.
///
/// It also moves the shown chat's window (`TranscriptWindow`): back to the newest page whenever the end comes back
/// into view, one page earlier when the person scrolls up near the top.
@MainActor @Observable
final class TranscriptScroll {
    private(set) var following = true
    @ObservationIgnored let driver = TranscriptScrollDriver()
    /// The chat the transcript shows: the one whose window these move.
    @ObservationIgnored private(set) weak var session: SessionVM?

    init() {
        driver.onFollowingChanged = { [weak self] following in
            guard let self, self.following != following else { return }
            self.following = following
        }
        driver.onNearTop = { [weak self] in self?.loadEarlier() }
    }

    /// The transcript shows `session`. The chat it showed before lets its window go (see `letTranscriptWindowGo`).
    func show(_ session: SessionVM) {
        if let previous = self.session, previous !== session { previous.letTranscriptWindowGo() }
        self.session = session
    }

    /// The person's own message: the end comes into view (animated) and following resumes.
    func userSent() {
        session?.showLatestTranscriptPage()
        driver.send(.userSent)
    }
    /// "Jump to Latest": back to the end (animated), following again.
    func jumpToEnd() {
        session?.showLatestTranscriptPage()
        driver.send(.jumpRequested)
    }
    /// The transcript's content changed: pinned to the end while following. A reply streaming in after the person
    /// came back down to the end lets pages read earlier go too, without waiting for the next new row.
    func contentChanged() {
        driver.send(.contentChanged)
        boundWhileFollowing()
    }
    /// Entries came or went: pinned to the end while following, and the window found again. Following at the end
    /// (no scroll of the person's under way), pages read earlier are let go once the window has grown past two.
    func rowsChanged() {
        driver.send(.contentChanged)
        guard let session else { return }
        // Rows can arrive before the transcript has placed the window (a chat loading as it is shown): placed now,
        // so rows after these don't move its start.
        if session.transcriptWindow.placed {
            session.repairTranscriptWindow()
        } else {
            session.showLatestTranscriptPage()
        }
        boundWhileFollowing()
    }
    /// Following at the end, with no scroll of the person's under way: earlier pages go once the window has grown
    /// past two newest pages.
    private func boundWhileFollowing() {
        guard driver.state.following, !driver.state.isUserScrolling else { return }
        session?.boundTranscriptWindowWhileFollowing()
    }
    /// Another chat is shown, or the shown one finished loading: its end, following.
    func chatSwitched() {
        session?.showLatestTranscriptPage()
        driver.chatSwitched()
    }
    func appeared() {
        session?.showLatestTranscriptPage()
        driver.send(.appeared)
    }
    /// The page before the window, put in above what the person is looking at without moving it.
    func loadEarlier() {
        guard let session, session.hasEarlierTranscriptPage else { return }
        driver.preservingTopAnchor { session.showEarlierTranscriptPage() }
    }
}

/// The newest permission question, answered inline above the composer.
private struct ChatGates: View {
    let session: SessionVM

    var body: some View {
        if let gate = session.pendingGates.last {
            GateCard(gate: gate, session: session)
                .padding(.horizontal, Theme.contentPadding)
                .padding(.vertical, 10)
                .frame(maxWidth: Theme.maxTranscriptWidth)
                .frame(maxWidth: .infinity)
                .background(.thinMaterial)
        }
    }
}

// MARK: - Transcript

/// The transcript: the rows, the live turn's card, and what follows a finished turn.
///
/// Its only inputs are two references, so a redraw of the chat around it (typing, a subagent's tool call, the
/// composer growing) never reaches it. It re-runs for the rows themselves, and each row is `Equatable` and gets what
/// it shows as plain values: a streamed chunk redraws the one bubble that grew.
private struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    let scroll: TranscriptScroll

    private let bottomAnchor = "transcript-bottom"
    /// Counts the times the scroll view was built afresh because its end wasn't there (`TranscriptScrollDriver.rebuild`).
    @State private var rebuilds = 0

    var body: some View {
        let entries = session.entries
        let running = session.running
        let streamingID = session.streamingID
        let planPanelOpen = model.config.planPanelOpen
        let planLive = session.planIsLive
        let workspaceURL = session.workspaceURL
        let lastID = entries.last?.id
        // Only the window's rows are laid out (and diffed on each streamed chunk): a page or two, not the whole chat.
        let start = session.transcriptWindow.start(in: entries)
        let items = TranscriptLayout.items(entries[start...], keepOut: session.openToolCards)
        // With pages above, rows carry a marker, so the one on screen stays where it is when the page above goes in.
        // Every row, not only the window's first ones: a short window is scrolled up from its end, far from its
        // first rows. Only rows the lazy stack lays out make one, so it's a screenful of tiny views, whatever the
        // window's size, and no set of ids built on every streamed chunk.
        let marking = start > 0 || scroll.driver.isHoldingRows
        // A turn that ended in an error leaves the way back right under it.
        let retryPrompt: String? = {
            guard !running, entries.last?.message?.role == .error,
                  let prompt = session.promptHistory.last?.text, !prompt.isEmpty else { return nil }
            return prompt
        }()
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if entries.isEmpty, session.loaded {
                        ChatStarterView(session: session) { text in
                            model.send(text, in: session)
                        }
                        .padding(.top, 40)
                    }
                    if start > 0 {
                        LoadEarlierRow(hidden: start) { scroll.loadEarlier() }
                            .equatable()
                    }
                    ForEach(items) { item in
                        Group {
                            switch item.kind {
                            case .entry(let entry):
                                EntryRow(entry: entry, session: session,
                                         isStreaming: entry.id == streamingID,
                                         masked: entry.message == nil ? nil : session.masked[entry.id],
                                         retryPrompt: entry.id == lastID ? retryPrompt : nil,
                                         planPanelOpen: planPanelOpen,
                                         planLive: entry.todos != nil && planLive,
                                         workspaceURL: workspaceURL)
                                    .equatable()
                            case .tools(let group):
                                ToolGroupRow(entries: group, workspaceURL: workspaceURL)
                                    .equatable()
                            }
                        }
                        .background(alignment: .topLeading) {
                            if marking {
                                TranscriptRowMarker(rowID: item.id, driver: scroll.driver).frame(width: 1, height: 1)
                            }
                        }
                        .padding(.top, item.gap)
                    }
                    // The live turn-phase card sits under the newest entry
                    // while a turn runs; the finished one stays until the
                    // next turn replaces it.
                    if let phase = session.visibleTurnPhase {
                        PhaseCard(state: phase, live: running)
                            .equatable()
                            .padding(.leading, Theme.gutter)
                            .padding(.top, Theme.rowSpacing)
                            .id("phase-\(phase.turnID)")
                    }
                    // While the agent works between replies (a tool running, thinking, a retry): one steady row that
                    // changes its words, not five spinners that come and go with each tool. It stays while a reply streams
                    // too: gone and back at every switch between writing and tools, it bounced the end of the chat.
                    if running {
                        ThinkingRow(session: session)
                            .padding(.top, Theme.rowSpacing)
                    }
                    if !running {
                        TurnFooter(session: session)
                    }
                    // The end of the transcript, for SwiftUI's own scroll if the scroll view behind it can't be
                    // reached (following is otherwise the driver's), and for the driver to see that it is there.
                    Color.clear.frame(height: 1).id(bottomAnchor)
                        .background { TranscriptEndMarker(driver: scroll.driver) }
                        .padding(.top, Theme.rowSpacing)
                }
                .padding(.horizontal, Theme.contentPadding)
                .padding(.vertical, 20)
                .frame(maxWidth: Theme.maxTranscriptWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                // Finds the NSScrollView this content sits in, so the driver can tell the person's scrolling from the
                // content growing, and pin the end while following.
                .background(alignment: .topLeading) {
                    TranscriptScrollProbe(driver: scroll.driver).frame(width: 1, height: 1)
                }
            }
            .id(rebuilds)
            .overlay(alignment: .bottom) {
                JumpToEndButton(session: session, scroll: scroll) { scroll.jumpToEnd() }
            }
            .overlay {
                // A long chat is read from disk after it's shown: something to look at meanwhile, not a blank pane.
                if entries.isEmpty, !session.loaded {
                    ProgressView().controlSize(.small)
                }
            }
            .onChange(of: entries.count) { _, _ in scroll.rowsChanged() }
            .onChange(of: lastID) { previous, _ in
                // Your own message (sent, or steered into the running turn) always comes into view and resumes
                // following. Only one just added under the previous end: rows the agent adds go above messages still
                // waiting for it, and a chat loading or switching isn't you sending. Nor is a prompt the app sends by
                // itself (a /goal round, background agents finishing): that leaves someone reading where they are.
                let rows = session.entries
                guard let previous, let message = rows.last?.message, message.role == .user,
                      !TranscriptFollow.isAutomaticPrompt(message.text),
                      rows.dropLast().last?.id == previous else { return }
                scroll.userSent()
            }
            // A streamed chunk, the end of a reply (its last text parsed, its footer) and of a turn (the working row
            // going, the footer coming) grow the bottom without a new entry. The driver also sees the content's
            // height change itself; these make sure nothing is missed.
            .onChange(of: Self.lastEntryLength(entries)) { _, _ in scroll.contentChanged() }
            .onChange(of: streamingID) { _, _ in scroll.contentChanged() }
            .onChange(of: running) { _, _ in scroll.contentChanged() }
            .onChange(of: session.id) { _, _ in
                scroll.show(session)
                scroll.chatSwitched()
            }
            // Chats load their rows after they're shown: pin to the end of what arrived.
            .onChange(of: session.loaded) { _, loaded in if loaded { scroll.chatSwitched() } }
            .onAppear {
                scroll.driver.fallbackScrollToEnd = { animated in
                    if animated {
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
                    } else {
                        proxy.scrollTo(bottomAnchor, anchor: .bottom)
                    }
                }
                // Rows are identified by their item ids (the ForEach's), so the row held in place while an earlier
                // page goes in can be brought in and laid out when the stack's guesses at the rows above miss it.
                scroll.driver.scrollRowToTop = { id in proxy.scrollTo(id, anchor: .top) }
                scroll.driver.rebuild = { rebuilds += 1 }
                scroll.show(session)
                scroll.appeared()
            }
        }
    }

    /// Streaming text changes the last entry without changing the count.
    static func lastEntryLength(_ entries: [ChatEntry]) -> Int {
        // (utf8.count is constant-time for native strings; `count` walked the whole reply on every token.) A message
        // waiting for the agent to read it stays at the bottom; the reply streaming above it is the one that grows.
        entries.last(where: { $0.message?.steer != .waiting })?.message?.text.utf8.count ?? 0
    }
}

/// "Load earlier messages (120 more)" above the transcript's window: the page before it, for anyone who'd rather ask
/// than scroll (scrolling up near the top brings it in by itself).
private struct LoadEarlierRow: View, Equatable {
    let hidden: Int
    let action: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.hidden == b.hidden }

    var body: some View {
        Button(action: action) {
            Label("Load earlier messages (\(hidden) more)", systemImage: "arrow.up")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.quaternary.opacity(0.5), in: Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.bottom, Theme.rowSpacing)
        .help("Show the part of the chat above")
        .id("transcript-load-earlier")
    }
}

/// "Jump to Latest · Run swift test" over the bottom of the transcript while it isn't following (the person scrolled
/// away from the end). A view of its own: it is the only one that reads `following`, so scrolling up or down redraws
/// this button and nothing else.
private struct JumpToEndButton: View {
    let session: SessionVM
    let scroll: TranscriptScroll
    let action: () -> Void

    var body: some View {
        if !scroll.following, !session.entries.isEmpty {
            Button(action: action) {
                Label(title, systemImage: "arrow.down")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 360)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(.bottom, 8)
            .help("Scroll to the end of the chat")
        }
    }

    private var title: String {
        guard session.running else { return "Jump to End" }
        // What the agent is doing right now, out of view below.
        if let tool = TranscriptLayout.runningTool(in: session.entries) {
            return "Jump to Latest · \(Theme.toolLabel(tool.name)) \(tool.preview)"
        }
        return "Jump to Latest"
    }
}

/// How the transcript lays its rows out: every run of finished tool calls folds into one quiet line ("Ran 2 commands,
/// edited a file ›"), calls still running stay out of it (the working row under the transcript names them), and rows
/// of the same run of work sit closer together than the turns of the conversation.
enum TranscriptLayout {
    /// One row of the transcript: an entry, or a run of finished tool calls shown as one line.
    struct Item: Identifiable, Equatable {
        enum Kind: Equatable {
            case entry(ChatEntry)
            case tools([ChatEntry])
        }

        let id: String
        let kind: Kind
        /// Space above the row.
        let gap: CGFloat

        var isTool: Bool {
            switch kind {
            case .tools: true
            case .entry(let entry): entry.tool != nil
            }
        }
    }

    /// The fewest finished tool calls in a row that fold into one line: one. Even a single call reads as a line of
    /// prose ("Ran a command ›"), not a box.
    static let minimumGroup = 1
    /// The space between two tool rows of the same run of work.
    static let toolGap: CGFloat = 4

    /// Whether an entry can fold into a run: a tool call that finished, worked or not. A skill being used and a call
    /// that captured pictures or a clip stay on their own (they have something to show).
    static func foldable(_ entry: ChatEntry) -> Bool {
        guard case .tool(let activity) = entry.kind else { return false }
        return activity.isFinished && activity.name != UseSkillTool.name && activity.images.isEmpty
            && activity.clips.isEmpty
    }

    /// A call still running: not drawn in the transcript (the working row names it), and it doesn't break the run
    /// it sits in — when it finishes it joins the same line.
    static func inFlight(_ entry: ChatEntry) -> Bool {
        guard case .tool(let activity) = entry.kind else { return false }
        return !activity.isFinished && activity.images.isEmpty && activity.clips.isEmpty
    }

    /// `keepOut`: tool calls whose card the user opened, which stay on their own rather than fold into a run under
    /// the reader (their open card would be torn down and hidden in a closed line).
    static func items<Entries: Collection>(_ entries: Entries, keepOut: Set<String> = []) -> [Item]
    where Entries.Element == ChatEntry {
        var items: [Item] = []
        items.reserveCapacity(entries.count)
        var run: [ChatEntry] = []
        var previousIsTool = false

        func append(_ id: String, _ kind: Item.Kind, isTool: Bool) {
            let gap: CGFloat = items.isEmpty ? 0 : (isTool && previousIsTool ? toolGap : Theme.rowSpacing)
            items.append(Item(id: id, kind: kind, gap: gap))
            previousIsTool = isTool
        }
        func flush() {
            guard !run.isEmpty else { return }
            if run.count >= minimumGroup {
                // Known by its first call: the line keeps its place (and whether it is open) as more calls join it.
                append("tools-" + run[0].id, .tools(run), isTool: true)
            } else {
                for entry in run { append(entry.id, .entry(entry), isTool: true) }
            }
            run.removeAll(keepingCapacity: true)
        }

        for entry in entries {
            if foldable(entry), keepOut.isEmpty || !keepOut.contains(entry.id) {
                run.append(entry)
            } else if inFlight(entry) {
                continue
            } else {
                flush()
                append(entry.id, .entry(entry), isTool: entry.tool != nil)
            }
        }
        flush()
        return items
    }

    /// "Ran 2 commands, edited 3 files, 1 failed" — what the calls did, in the order they first did it, the way a
    /// person would say it.
    static func summary(of entries: [ChatEntry]) -> String {
        ToolRunSummary.sentence(entries.compactMap(\.tool).map { ($0.name, $0.preview, $0.isOk != false) })
    }

    /// The tool call still in flight, looked for among the newest rows only. A call starts at the end of the
    /// transcript and the rows after it are few (its siblings, a message sent meanwhile), so this never walks a long
    /// transcript the way a full search did when nothing was running.
    static func runningTool(in entries: [ChatEntry], lookBack: Int = 24) -> ToolActivity? {
        runningToolEntry(in: entries, lookBack: lookBack)?.tool
    }

    /// The same, with its row (whose time is when the call started).
    static func runningToolEntry(in entries: [ChatEntry], lookBack: Int = 24) -> ChatEntry? {
        for entry in entries.reversed().prefix(lookBack) {
            if let tool = entry.tool, !tool.isFinished { return entry }
        }
        return nil
    }
}

// MARK: - Composer

/// The composer and everything that hangs on it: the bars above it, the draft, its attachments and chips, the
/// history walk, sending.
private struct ChatComposer: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    let scroll: TranscriptScroll

    @State private var draft = ""
    /// Grows with the draft, between one line and a sensible ceiling.
    @State private var composerHeight: CGFloat = 32
    /// Attachments queued to go out with the next message.
    @State private var attachments: [MessageAttachment] = []
    /// Skills offered in the "/" autocomplete, loaded when the user starts typing a command.
    @State private var slashSkills: [Skill] = []
    @State private var slashSkillsRevision = -1
    /// Draft autosave: keystrokes land on disk a moment after the last one, so
    /// a crash or restart never loses an unsent prompt.
    @State private var draftSaveTask: Task<Void, Never>?
    /// Folders waiting in the box as chips ("Add Folder…"): they join the chat with the next message, which ends with
    /// a line for each (see `ChatFolders`).
    @State private var folders: [String] = []
    /// Files linked by path (pasted or dropped from Finder): chips in the box, an "Attached file: /path" line each in
    /// the message (see `ComposerLinks`).
    @State private var fileLinks: [String] = []
    /// The chat whose box this is showing. It is `session`, except for the moment between another chat coming up and
    /// its box being opened here: what is typed until then is still the chat's before.
    @State private var boxOwner: String?
    /// The prompt's text view, for changes ⌘Z takes back (see `clearPrompt`).
    @State private var editor = ComposerEditor()
    /// ⌃↑/⌃↓ (or ⌥⌘↑/⌥⌘↓) in the composer: the walk through the prompts sent before.
    @State private var recall = PromptRecall()
    /// Pictures and files the prompt's text names by path ("Attached image: /…", a recalled prompt): cards in the
    /// tray, read a moment after typing stops (`ComposerReferences`).
    @State private var referenced: [ComposerLink] = []
    @State private var references = ComposerReferences()
    /// Pictures the prompt names by path are being read to go with it (see `send`).
    @State private var sendingPictures = false
    /// The run has been stopping for a while: the hourglass becomes Force Stop (see `stopButton`).
    @State private var offerForceStop = false

    private var transport: AppTransport { model.transport }

    var body: some View {
        composer
        .onChange(of: draft) { _, text in
            // A bare "/" starts a command: the list is looked up again then (the cache answers at once while it is
            // fresh), so a skill added since shows up.
            let starting = text == "/"
            guard text.hasPrefix("/"),
                  starting || slashSkillsRevision != transport.skillsRevision || slashSkills.isEmpty else { return }
            slashSkillsRevision = transport.skillsRevision
            loadSlashSkills()
        }
        .onChange(of: model.code.pendingMention) { _, mention in
            guard let mention else { return }
            insertMention(mention)
            model.code.pendingMention = nil
        }
        // What waits unsent in this chat (or, in a new one, in this mode and project).
        .onAppear { openBox() }
        .onChange(of: draft) { _, text in
            keepBox()
            references.update(text) { referenced = $0 }
            // Typing over a recalled prompt keeps it: the walk is over.
            if recall.isBrowsing, text != recall.shown { recall.end() }
        }
        .onChange(of: session.returnedDraft) { _, _ in takeReturnedDraft() }
        // "Read replies aloud" (ReadAloud.swift): the chat on screen finished a turn.
        .onChange(of: SpeechReader.Turn(session: session.id, running: session.running)) { was, now in
            if was.session == now.session, was.running, !now.running { SpeechReader.shared.turnEnded(in: session) }
            // A new chat's first turn began (from the box or not): what is still in the box is this chat's now.
            if now.running, boxOwner == now.session { transport.saveBox(for: now.session) }
        }
        // A chip added or taken off changes what the kept draft spells out, even with nothing typed.
        .onChange(of: [folders, fileLinks]) { _, _ in keepBox() }
        .onChange(of: attachments.map(\.trayID)) { _, _ in keepBox() }
        // Session ▸ Clear Prompt.
        .onChange(of: model.clearPromptRequests) { _, _ in clearPrompt() }
        .onChange(of: model.pendingHistorySteps) { _, steps in
            // The screenshot mode walks the history the way the keys do.
            guard let steps else { return }
            for _ in 0..<abs(steps) { _ = stepHistory(steps > 0 ? 1 : -1) }
            model.pendingHistorySteps = nil
        }
        .onChange(of: session.id) { _, _ in
            // The chat changed under this view. What was typed for the previous chat is saved now, and what it had
            // attached waits with it instead of going out with this chat's message.
            closeBox()
            // The other chat may be in another project, with other skills.
            slashSkills = []
            slashSkillsRevision = -1
            recall.reset(items: [])
            openBox()
        }
        // Leaving the view (another mode, the window closing): don't wait for the autosave.
        .onDisappear { closeBox() }
        .onChange(of: model.pendingComposerText) { _, text in
            guard let text else { return }
            // As an edit of the field, so ⌘Z brings back what was being typed.
            if !editor.replace(draft, with: text) {
                draft = text
                composerHeight = min(max(ComposerField.minHeight, 90), ComposerField.maxHeight)
            }
            model.pendingComposerText = nil
        }
        .onChange(of: model.pendingComposerAttachments) { _, items in
            // "Attach again" from the prompt history: the files and screenshots an earlier prompt carried.
            guard !items.isEmpty else { return }
            for item in items where !attachments.contains(item) { attachments.append(item) }
            model.pendingComposerAttachments = []
        }
    }

    // MARK: - What waits in the box

    /// What is in the box, as it shows.
    private var box: PromptBox {
        PromptBox(text: draft, attachments: attachments, folders: folders, fileLinks: fileLinks)
    }

    /// What is kept of it: while an earlier prompt is only being looked at, the words typed before that, not a prompt
    /// that was sent already.
    private var unsent: PromptBox {
        var kept = box
        kept.text = recall.typed(draft)
        return kept
    }

    /// Show what waits unsent in the chat on screen. A new chat nobody has used shows what was last typed in a new chat
    /// of this mode and project (see PromptBox.swift).
    private func openBox() {
        let saved = transport.openBox(for: session)
        boxOwner = session.id
        draft = saved.text
        attachments = saved.attachments
        folders = saved.folders
        fileLinks = saved.fileLinks
        // Also when both boxes hold the same words, or none: ⌘Z must not bring the other chat's text into this one.
        editor.forgetUndo()
        takeReturnedDraft()
    }

    /// The box changed: remember it now, and have it on disk a moment after typing stops. (What is on screen, never
    /// what a change brought: that may be from the chat before.)
    private func keepBox() {
        guard let owner = boxOwner else { return }
        transport.keepBox(unsent, for: owner)
        draftSaveTask?.cancel()
        draftSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            transport.saveBox(for: owner)
        }
    }

    /// This view is done with the box it shows: everything in it is saved now.
    private func closeBox() {
        draftSaveTask?.cancel()
        guard let owner = boxOwner else { return }
        transport.keepBox(unsent, for: owner)
        transport.closeBox(for: owner)
        boxOwner = nil
    }

    /// Empty the box, and forget what was saved of it: the words, pictures, files and folders, in one go. The words go
    /// as an edit of the field, so ⌘Z brings them back.
    private func clearPrompt() {
        guard composerEnabled, !box.isEmpty else { return }
        recall.end()
        _ = editor.replace(draft, with: "")
        emptyBox()
    }

    /// Nothing waits in the box any more, on screen or on disk: it was sent, or cleared.
    private func emptyBox() {
        draftSaveTask?.cancel()
        draft = ""
        attachments = []
        folders = []
        fileLinks = []
        transport.clearBox(for: boxOwner ?? session.id)
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(spacing: 6) {
            SparkSwapBanner()
            ChatContextBars(session: session)
            if let goal = session.goal {
                GoalBanner(goal: goal, session: session)
            } else if let checkpoint = session.goalCheckpoint, !session.running {
                GoalResumeBanner(checkpoint: checkpoint, session: session)
            } else if let offer = session.screenshotOffer, !session.running, session.runningBackgroundJobs.isEmpty,
                      model.config.workPictures != .off {
                ScreenshotOfferBanner(offer: offer, session: session)
            }
            PlanStrip(session: session)
            // Always here, and nothing while no subagent runs: only the bar reads the subagents, which change with
            // every one of their tool calls, so those redraw the bar and not the composer.
            SubagentsBar(session: session)
            if !slashMatches.isEmpty {
                SlashHints(matches: slashMatches) { usage in
                    let word = usage.split(separator: " ").first.map(String.init) ?? usage
                    draft = word + " "
                }
            }
            // (What the running tool is doing shows in the transcript's working row, and on the jump button while
            // the end of the transcript is out of view: not a third time here.)

            if recall.isBrowsing {
                recallBar
            }
            // Voice input (⇧⌘S) listening, or why it couldn't (Dictation.swift).
            DictationBar()
            if model.mode == .code { ChatVoiceCallBar(session: session) }

            // The card: the prompt on top, and inside it a row with how it runs and the send button.
            VStack(alignment: .leading, spacing: 4) {
                if !attachments.isEmpty || !folders.isEmpty || !fileLinks.isEmpty || !referenced.isEmpty {
                    ComposerTray(folders: $folders, fileLinks: $fileLinks, attachments: $attachments,
                                 referenced: referenced,
                                 onRemoveReference: { draft = ComposerLinks.removing($0, from: draft) })
                }

                ComposerField(text: $draft, height: $composerHeight,
                              isEnabled: composerEnabled, onSubmit: send, onHistory: stepHistory,
                              onMedia: take, editor: editor)
                    .frame(height: composerHeight)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(placeholder)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .padding(.leading, 11)
                                .padding(.top, 7)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }

                controlsRow
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.composerCorner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.composerCorner, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
        }
        .padding(.horizontal, Theme.contentPadding)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .frame(maxWidth: Theme.maxTranscriptWidth)
        .frame(maxWidth: .infinity)
    }

    /// Inside the card, under the prompt: attach, how the chat runs (permissions, model, thinking, skills), the
    /// context meter, and send or stop.
    private var controlsRow: some View {
        // The meter's figures, worked out once for whichever of its forms fits (it used to be asked three times per
        // keystroke, each walking the draft).
        let limit = transport.contextLimit(for: session.id)
        let used = transport.contextUsed(for: session, draft: "") + ContextGauge.draftTokens(draft)
        let gaugeHelp = ContextGauge.helpText(used: used, limit: limit, transport: transport, usage: session.lastUsage, sessionID: session.id)
        return HStack(spacing: 8) {
            attachMenu
            DictationMicButton()
                .disabled(!composerEnabled)
            if model.mode == .code { ChatVoiceCallButton(session: session) }
            // The controls scroll rather than truncate when the window is narrow.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    // How the agent may act, as a glyph: coloured only when it isn't the usual workspace-write.
                    Image(systemName: session.preset.icon)
                        .foregroundStyle(session.preset == .workspaceWrite ? Color.secondary : session.preset.tint)
                        .help("\(session.preset.label): \(session.preset.detail)")
                        .accessibilityLabel("Permissions: \(session.preset.label)")
                    ModelMenu(session: session)
                    ThinkingMenu(session: session)
                    SkillsButton(session: session)
                    // (Adding a folder and sending to Guardian are in the + menu; the project is in the
                    // window's toolbar. They are not repeated here: this row is the model and how it runs.)
                }
                .fixedSize()
            }
            .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)
            // Narrow (code mode's chat pane): the token figures give way to the ring and the percentage. (The last
            // turn's tokens in and out are in the meter's tooltip.)
            ViewThatFits(in: .horizontal) {
                ContextGauge(used: used, limit: limit, help: gaugeHelp)
                    .fixedSize()
                ContextGauge(used: used, limit: limit, help: gaugeHelp, compact: true)
                    .fixedSize()
            }
            .layoutPriority(1)
            // A model change (or the first look) asks the server what window it serves; the meter follows the answer.
            .task(id: transport.activeModelID ?? "") { transport.ensureContextProbe() }
            // Beside Send, not among the controls that scroll away in a narrow window.
            if !box.isEmpty { eraser }
            sendButtons
        }
        .font(Theme.metaFont)
    }

    /// Wipes the box clean in one click, whenever something is in it.
    private var eraser: some View {
        Button(action: clearPrompt) {
            Image(systemName: "eraser")
                .frame(width: 20, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(!composerEnabled)
        .help("Clear the prompt: the text, pictures, files and folders in the box (⌥⌘⌫). ⌘Z brings the text back.")
        .accessibilityLabel("Clear prompt")
    }

    /// The field takes typing while the chat is idle, and while anything runs that isn't stopping: a turn that takes
    /// messages gets them at its next step, and any run can be asked how it is going (a status reply answers).
    private var composerEnabled: Bool {
        !session.running || !session.stopping
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !folders.isEmpty
            || !fileLinks.isEmpty
    }

    private var placeholder: String {
        if session.running {
            if session.stopping { return "The agent is stopping…" }
            return session.acceptsSteering
                ? "Ask how it's going, or add to what the agent is doing"
                : "Ask how it's going — this run takes no other messages"
        }
        return "Ask anything — / for commands, ⌃↑ for earlier prompts"
    }

    private var attachMenu: some View {
        Menu {
            Button("Attach Image…") { attachImage() }
            Button("Attach File…") { attachFile() }
            Divider()
            Button("Add Folder…") { pickFolders() }
            if model.guardian.isSignedIn {
                Button("Send to Guardian…") { model.sendingToGuardian = session }
                    .disabled(session.running)
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 22, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 28)
        .help("Attach an image, a file or a PDF; add folders this chat works in")
        .accessibilityLabel("Attach an image or file")
        .disabled(!composerEnabled)
    }

    /// Send — a round arrow. While the agent works it becomes Stop, with Send beside it once something is typed:
    /// that goes into the running turn, and the agent reads it at its next step.
    @ViewBuilder
    private var sendButtons: some View {
        if session.running {
            if composerEnabled, canSend {
                RoundButton(symbol: "arrow.up", fill: Theme.accent, action: send)
                    .help("Send to the agent while it works — it reads this at its next step (↩)")
                    .accessibilityLabel("Send to the agent while it works")
            }
            stopButton
        } else {
            RoundButton(symbol: "arrow.up", fill: canSend ? Theme.accent : Theme.accent.opacity(0.4), action: send)
                .disabled(!canSend)
                .help("Send (↩) · ⌃↑ ⌃↓ or ⌥⌘↑ ⌥⌘↓ for earlier prompts")
                .accessibilityLabel("Send")
        }
    }

    /// Stop, then the hourglass while the run winds down. A run still stopping after `AppTransport.forceStopDelay`
    /// has something in it that ignores Stop: the hourglass becomes Force Stop, which lets the chat go now rather than
    /// leave it stuck until the app quits.
    @ViewBuilder
    private var stopButton: some View {
        Group {
            if session.stopping, offerForceStop {
                RoundButton(symbol: "xmark.octagon.fill", fill: Theme.errorTint) {
                    transport.forceStopSession(session.id)
                }
                .help("Still stopping — Force Stop lets this chat go now. Whatever is stuck may finish in the background; "
                      + "nothing it does after that reaches the chat.")
                .accessibilityLabel("Force stop the agent")
            } else {
                RoundButton(symbol: session.stopping ? "hourglass" : "stop.fill", fill: .primary, glyph: Theme.canvas) {
                    transport.stopSession(session.id)
                    SpeechReader.shared.stop(hushing: session.id)
                }
                .disabled(session.stopping)
                .help(session.stopping ? "Stopping…" : "Stop the agent (⌘.)")
                .accessibilityLabel(session.stopping ? "Stopping" : "Stop the agent")
            }
        }
        // Keyed by the chat too: the composer stays put when another chat is opened, and that chat's own Stop has
        // its own wait.
        .task(id: "\(session.id)|\(session.stopping)") {
            offerForceStop = false
            guard session.stopping else { return }
            let waited = Date().timeIntervalSince(session.stopRequestedAt ?? Date())
            let wait = max(0, AppTransport.forceStopDelay - waited)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            if !Task.isCancelled, session.stopping { offerForceStop = true }
        }
    }

    /// Walking the prompt history: where in it the box is, and how to get out.
    @ViewBuilder
    private var recallBar: some View {
        if let position = recall.position {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                Text("Earlier prompt \(position + 1) of \(recall.items.count)")
                Text("⌃↑ older · ⌃↓ newer (or ⌥⌘↑ ⌥⌘↓) · type to keep it")
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .statusStrip()
        }
    }

    /// One step through the prompts sent before: +1 older (⌃↑ or ⌥⌘↑), -1 newer (⌃↓ or ⌥⌘↓). This chat's come
    /// first, newest first, then the other chats'; past the newest, what was being typed comes back. Returns whether
    /// the key was used (an older step at the oldest is, and leaves the box as it is).
    private func stepHistory(_ step: Int) -> Bool {
        if step > 0 {
            if !recall.isBrowsing { recall.reset(items: recallCandidates()) }
            guard !recall.items.isEmpty else { return false }
            if let text = recall.older(current: draft) { draft = text }
            return true
        }
        guard let text = recall.newer() else { return false }
        draft = text
        return true
    }

    /// The prompts the history keys walk: this chat's (what it shows, then what it has on record), then the other
    /// chats', each newest first. The pictures and files a prompt carried come back as lines with their kept paths
    /// ("Attached image: /…"), which the tray shows as cards and `send` sends as pictures again.
    private func recallCandidates() -> [String] {
        // Rows the harness writes in the user's place (a goal's rounds, a queue task, a continuation) aren't prompts.
        let generated = ["🎯 ", "🚀 ", "↻ ", "🤖 "]
        let shown: [PromptRecall.Source] = session.entries.reversed().compactMap { entry in
            guard let body = entry.message, body.role == .user, body.steer != .waiting,
                  !generated.contains(where: { body.text.hasPrefix($0) }) else { return nil }
            return PromptRecall.Source(text: body.text, attachments: body.attachments)
        }
        let store = transport.promptHistory
        let recorded = store.records(inChat: session.id).reversed().map {
            PromptRecall.Source(text: $0.text, attachments: $0.attachmentFiles ?? [])
        }
        let others = store.search(query: "", limit: 300).filter { $0.chatID != session.id }.map {
            PromptRecall.Source(text: $0.text, attachments: $0.attachmentFiles ?? [])
        }
        return PromptRecall.candidates(chat: shown + recorded, others: others)
    }

    /// Messages sent into a turn that stopped before reading them come back to the box, ahead of anything typed
    /// since.
    private func takeReturnedDraft() {
        guard let text = session.returnedDraft else { return }
        session.returnedDraft = nil
        guard !text.isEmpty else { return }
        // (Not an earlier prompt that is only being looked at.)
        let typed = recall.typed(draft)
        draft = typed.isEmpty ? text : text + "\n\n" + typed
        recall.end()
    }

    /// Commands and skills matching what's typed, while the draft is a bare "/word".
    private var slashMatches: [SlashCommand.Info] {
        let t = draft.trimmingCharacters(in: .whitespaces).lowercased()
        guard t.hasPrefix("/"), !t.contains(" "), !t.contains("\n"), t.count < 24 else { return [] }
        let builtin = SlashCommand.catalog.filter { $0.usage.hasPrefix(t) }
        let disabled = model.config.disabledSkills
        let named = slashSkills
            .filter { $0.userInvocable && !$0.shadowed && !disabled.contains($0.id) && "/\($0.slug)".hasPrefix(t) }
            .prefix(8)
            .map { SlashCommand.Info(usage: "/\($0.slug)" + ($0.argumentHint.map { " \($0)" } ?? ""),
                                     summary: "\($0.kind == .skill ? "Skill" : $0.kind.label): \(String($0.description.prefix(70)))") }
        return builtin + named
    }

    private func send() {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Pictures the prompt names by path ("Attached image: /…", a recalled prompt) go as pictures again, read off
        // the main thread first; their lines stay in the text, so the model has the paths too.
        let pictures = ComposerLinks.referenced(in: typed).filter { $0.kind == .image }.map(\.path)
        guard !pictures.isEmpty else { return deliver(typed) }
        guard !sendingPictures else { return }
        sendingPictures = true
        let chat = session.id
        let asTyped = draft
        Task { @MainActor in
            let loaded = await ReferencedPictures.load(pictures)
            sendingPictures = false
            // Another chat came up, or the prompt was changed, while the pictures were read: nothing goes, and the
            // box keeps what it has (Return sends it as it is now).
            guard session.id == chat, draft == asTyped else { return }
            deliver(typed, pictures: loaded)
        }
    }

    private func deliver(_ typed: String, pictures: ReferencedPictures.Loaded = .init()) {
        // Linked files go as their lines (the transport writes the folders' under them, see `ChatFolders`).
        let text = ComposerLinks.compose(typed, links: fileLinks.map(ComposerLink.file))
        // A picture already in the tray, or named twice by different paths, goes once.
        var outgoing = attachments
        for picture in pictures.attachments where !outgoing.contains(where: { $0.data == picture.data }) {
            outgoing.append(picture)
        }
        guard !text.isEmpty || !outgoing.isEmpty || !folders.isEmpty else { return }
        SpeechReader.shared.stop()
        // Only a prompt that was taken leaves the box: when the model's server is switching (or the agent is
        // busy after all), the chat says so and what was typed — and attached — stays put.
        if session.running {
            // While the agent works, Return sends into its turn: it reads the message at its next step.
            guard model.steer(text, in: session, attachments: outgoing, folders: folders) else { return }
        } else {
            guard model.send(text, in: session, attachments: outgoing, folders: folders) else { return }
        }
        if !pictures.missing.isEmpty {
            let names = pictures.missing.map { "`\($0)`" }.joined(separator: ", ")
            session.note(pictures.missing.count == 1
                         ? "Picture not found, so its line went as plain text: \(names)"
                         : "Pictures not found, so their lines went as plain text: \(names)")
        }
        recall.end()
        emptyBox()
        scroll.userSent()
    }

    /// Pick an image from disk and stage it as an attachment.
    private func attachImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { stage(url, kind: .image, in: boxPlace) }
    }

    /// Pick a file (or folder) from disk and stage it as an attachment; a folder becomes a folder chip.
    private func attachFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                stageFolders([url.path], in: boxPlace)
            } else {
                stage(url, kind: .file, in: boxPlace)
            }
        }
    }

    /// Pick folders this chat also works in: they wait in the box as chips and join the chat with the next message.
    private func pickFolders() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Folders this chat also works in. They join it with your next message."
        if let project = session.workspaceURL { panel.directoryURL = project.deletingLastPathComponent() }
        guard panel.runModal() == .OK else { return }
        stageFolders(panel.urls.map(\.path), in: boxPlace)
    }

    /// Folder chips, each once; one too wide to work in (the whole disk, the home folder…) is refused with a note.
    private func stageFolders(_ paths: [String], in place: BoxPlace?) {
        for path in paths {
            if let reason = ChatFolders.refusal(path) {
                session.note(reason)
                continue
            }
            put(PromptBox(folders: [ChatFolders.normalize(path)]), in: place)
        }
    }

    /// A picture or files pasted (⌘V, the right-click Paste) or dropped onto the prompt: a picture is attached, a
    /// folder becomes a folder chip, a picture file is attached, any other file becomes a file chip.
    private func take(_ media: ComposerMedia) {
        switch media {
        case .image(let data):
            let number = attachments.filter { $0.kind == .image }.count + 1
            stageImage(data, name: "Pasted Image \(number).png")
        case .files(let urls):
            let place = boxPlace
            Task { @MainActor in
                for (url, role) in await ComposerPasteboard.roles(of: urls) {
                    switch role {
                    case .folder: stageFolders([url.path], in: place)
                    case .image: stage(url, kind: .image, in: place)
                    case .file: put(PromptBox(fileLinks: [ChatFolders.normalize(url.path)]), in: place)
                    }
                }
            }
        }
    }

    /// The box on screen, for something that takes a moment to read (see `put`).
    private var boxPlace: BoxPlace? {
        boxOwner.flatMap { transport.place(of: $0) }
    }

    /// Put pictures, files and folders into the box they were meant for: this one, or, when another chat came up while
    /// they were read, the one that was here then. `byContent`: a picture that is there under another name counts as
    /// there.
    private func put(_ cards: PromptBox, in place: BoxPlace?, byContent: Bool = false) {
        if let place, !transport.shows(place, in: boxOwner) {
            transport.add(cards, to: place)
            return
        }
        for item in cards.attachments {
            let known = attachments.contains { $0.data == item.data && (byContent || $0.name == item.name) }
            if !known { attachments.append(item) }
        }
        for folder in cards.folders where !folders.contains(folder) { folders.append(folder) }
        for file in cards.fileLinks where !fileLinks.contains(file) { fileLinks.append(file) }
    }

    /// Picture data from the clipboard, re-encoded to PNG off the main thread (as `stage` does a picture file).
    private func stageImage(_ data: Data, name: String) {
        let place = boxPlace
        Task { @MainActor in
            let png = await Task.detached(priority: .userInitiated) { () -> Data? in
                NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
                    ?? NSImage(data: data)?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?
                        .representation(using: .png, properties: [:])
            }.value
            guard let png else { return }
            let picture = MessageAttachment(kind: .image, name: name, data: png)
            put(PromptBox(attachments: [picture]), in: place, byContent: true)
        }
    }

    /// Read the file and, for images, re-encode to PNG so any model can see
    /// it. Runs off the main thread — a large screenshot re-encoded on the
    /// main thread would freeze the window mid-typing.
    private func stage(_ url: URL, kind: MessageAttachment.Kind, in place: BoxPlace?) {
        Task { @MainActor in
            let staged = await Task.detached(priority: .userInitiated) { () -> MessageAttachment? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                let name = url.lastPathComponent
                if kind == .image,
                   let image = NSImage(data: data),
                   let png = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: png),
                   let out = rep.representation(using: .png, properties: [:]) {
                    return MessageAttachment(kind: .image, name: name, data: out)
                }
                return MessageAttachment(kind: kind, name: name, data: data)
            }.value
            guard let staged else { return }
            put(PromptBox(attachments: [staged]), in: place)
        }
    }

    private func insertMention(_ path: String) {
        if !draft.isEmpty, !draft.hasSuffix(" ") { draft += " " }
        draft += "@\(path) "
    }

    /// The skills the "/" autocomplete offers, read off the main thread (it walks every skill folder on disk, which
    /// stalled the first "/" typed) and shared with the empty chat's openers (`SlashSkillCache`).
    private func loadSlashSkills() {
        let project = session.workspaceURL
        let revision = transport.skillsRevision
        let sources = model.config.skillSources
        if let cached = SlashSkillCache.cached(project: project, revision: revision, sources: sources) {
            slashSkills = cached
            return
        }
        let locations = transport.skillLocations
        let sessionID = session.id
        Task { @MainActor in
            let loaded = await SlashSkillCache.load(project: project, revision: revision, sources: sources,
                                                    locations: locations)
            guard session.id == sessionID else { return }
            slashSkills = loaded
        }
    }
}

/// Skills as a chat sees them, read once per project and skills revision: both the "/" autocomplete and an empty
/// chat's openers ask, and the read walks every skill folder and rule file on disk. Read off the main thread.
@MainActor
enum SlashSkillCache {
    private struct Key: Hashable {
        let project: String?
        let revision: Int
        let sources: Int
    }

    private struct Entry {
        let skills: [Skill]
        let loadedAt: Date
    }

    private static var entries: [Key: Entry] = [:]

    /// How long a list stays good. The revision only moves for changes made in the app; a skill added on disk (by
    /// the agent's own tools, another editor, a `git pull`) shows up once the list is this old.
    static let lifetime: TimeInterval = 30

    private static func key(_ project: URL?, _ revision: Int, _ sources: SkillSources) -> Key {
        Key(project: project?.standardizedFileURL.path, revision: revision, sources: Int(sources.rawValue))
    }

    static func cached(project: URL?, revision: Int, sources: SkillSources, now: Date = Date()) -> [Skill]? {
        guard let entry = entries[key(project, revision, sources)],
              now.timeIntervalSince(entry.loadedAt) < lifetime else { return nil }
        return entry.skills
    }

    static func load(project: URL?, revision: Int, sources: SkillSources, locations: SkillLocations) async -> [Skill] {
        if let hit = cached(project: project, revision: revision, sources: sources) { return hit }
        let key = key(project, revision, sources)
        let skills = await Task.detached(priority: .userInitiated) {
            SkillCatalog.loadAll(project: project, locations: locations, sources: sources)
        }.value
        // An older revision's lists are stale for good.
        entries = entries.filter { $0.key.revision == revision }
        entries[key] = Entry(skills: skills, loadedAt: Date())
        return skills
    }
}

// MARK: - Composer field

/// Multi-line field where Return sends and Shift-Return inserts a newline. ⌃↑/⌃↓ (or ⌥⌘↑/⌥⌘↓) go to `onHistory`.
struct ComposerField: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var isEnabled: Bool
    var onSubmit: () -> Void
    /// A step through the prompts sent before: +1 older, -1 newer. Returns whether it was used; a key it doesn't
    /// use does what it does in any text field.
    var onHistory: ((Int) -> Bool)? = nil
    /// A picture or files pasted or dropped onto the field (see `ComposerTextView`); nil leaves them to the text system.
    var onMedia: ((ComposerMedia) -> Void)? = nil
    /// Given the field's text view, for changes that can be undone (a new `text` can't be).
    var editor: ComposerEditor? = nil

    static let minHeight: CGFloat = 32
    static let maxHeight: CGFloat = 180

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ComposerTextView.scrollableTextView()
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 6, height: 7)
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.allowsUndo = true
        (textView as? ComposerTextView)?.onMedia = onMedia
        (textView as? ComposerTextView)?.onSubmit = onSubmit
        context.coordinator.textView = textView
        editor?.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        editor?.textView = textView
        // Only push text and re-measure when the string actually changed:
        // SwiftUI re-evaluates this view on every keystroke-adjacent update,
        // and a TextKit layout of a very long draft per update freezes typing.
        let changed = textView.string != text
        if changed {
            textView.string = text
            // Another chat's box, a sent prompt, a recalled one: ⌘Z must not put back into it what was typed before.
            context.coordinator.undo.removeAllActions()
        }
        textView.isEditable = isEnabled
        (textView as? ComposerTextView)?.onMedia = onMedia
        (textView as? ComposerTextView)?.onSubmit = onSubmit
        textView.textColor = isEnabled ? .labelColor : .disabledControlTextColor
        if changed { context.coordinator.reportHeight(textView) }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerField
        weak var textView: NSTextView?
        /// The prompt's own undo history, apart from the window's, so it can be dropped with the text it is about.
        let undo = UndoManager()

        init(_ parent: ComposerField) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            // Typing is never inside a SwiftUI update, so the new height goes in at once: the field doesn't draw a
            // frame at the old height after Shift-Return and then jump.
            reportHeight(textView, immediately: true)
        }

        /// An NSViewRepresentable has no intrinsic size in SwiftUI, so without
        /// this the field expands to swallow the whole pane. From `updateNSView` (inside a SwiftUI update) the
        /// change waits for the next turn of the run loop; from typing it is set at once.
        func reportHeight(_ textView: NSTextView, immediately: Bool = false) {
            guard let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            let target = min(max(ComposerField.minHeight,
                                 (used + textView.textContainerInset.height * 2).rounded(.up)),
                             ComposerField.maxHeight)
            guard abs(target - parent.height) > 0.5 else { return }
            let binding = parent.$height
            if immediately {
                binding.wrappedValue = target
            } else {
                DispatchQueue.main.async { binding.wrappedValue = target }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // The history keys, whatever the text system would make of them (⌃↑ scrolls, ⌥⌘↑ is unbound).
            if let step = Self.historyStep(NSApp.currentEvent), let onHistory = parent.onHistory, onHistory(step) {
                return true
            }
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            // Shift-Return (and Option-Return) insert a line break instead.
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            parent.onSubmit()
            return true
        }

        /// +1 (older) for ⌃↑ or ⌥⌘↑, -1 (newer) for ⌃↓ or ⌥⌘↓; nil for any other key.
        static func historyStep(_ event: NSEvent?) -> Int? {
            guard let event, event.type == .keyDown else { return nil }
            let step: Int
            switch event.keyCode {
            case 126: step = 1      // ↑
            case 125: step = -1     // ↓
            default: return nil
            }
            // (Arrow keys carry the function and numeric-pad flags themselves.)
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.function, .numericPad, .capsLock])
            guard flags == .control || flags == [.option, .command] else { return nil }
            return step
        }
    }
}

/// Changes the prompt the way typing does, so ⌘Z takes the change back.
@MainActor
final class ComposerEditor {
    weak var textView: NSTextView?

    /// Put `text` in the place of the whole prompt, `current`, and the cursor in the field. False when there is no
    /// field that takes it, or it still shows something else (another chat came up in this very update): ⌘Z would bring
    /// that chat's text back here.
    func replace(_ current: String, with text: String) -> Bool {
        guard let textView, textView.isEditable, textView.string == current,
              let storage = textView.textStorage else { return false }
        let all = NSRange(location: 0, length: storage.length)
        // A step of its own: ⌘Z brings back everything at once, not with the last word typed.
        textView.breakUndoCoalescing()
        guard textView.shouldChangeText(in: all, replacementString: text) else { return false }
        storage.replaceCharacters(in: all, with: NSAttributedString(string: text, attributes: textView.typingAttributes))
        textView.didChangeText()
        textView.breakUndoCoalescing()
        textView.window?.makeFirstResponder(textView)
        return true
    }

    /// Another chat's box is about to show: nothing done in the one before can be undone here.
    func forgetUndo() {
        textView?.breakUndoCoalescing()
        textView?.undoManager?.removeAllActions()
    }
}

/// The composer's round send and stop buttons.
private struct RoundButton: View {
    let symbol: String
    let fill: Color
    var glyph: Color = Theme.onAccent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(glyph)
                .frame(width: 28, height: 28)
                .background(Circle().fill(fill))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Rows

/// One transcript row, dispatched on its kind. It gets what it shows as plain values, worked out once by the
/// transcript, and is `Equatable` on them: a redraw of the transcript (a chunk streaming into another bubble) skips
/// every row whose values are the same. The session is only for its actions, never read while drawing.
private struct EntryRow: View, Equatable {
    @Environment(AppModel.self) private var model
    let entry: ChatEntry
    let session: SessionVM
    /// This bubble is receiving streamed deltas.
    let isStreaming: Bool
    /// What the shield masked before this answer's request went out.
    let masked: ShieldReport?
    /// The prompt to send again, on the last row only when it is an error and the chat is idle.
    let retryPrompt: String?
    let planPanelOpen: Bool
    /// On the to-do list: the work it is for is still going on.
    let planLive: Bool
    let workspaceURL: URL?

    nonisolated static func == (a: EntryRow, b: EntryRow) -> Bool {
        a.session === b.session && a.isStreaming == b.isStreaming && a.planPanelOpen == b.planPanelOpen
            && a.planLive == b.planLive
            && a.retryPrompt == b.retryPrompt && a.masked == b.masked && a.workspaceURL == b.workspaceURL
            && a.entry == b.entry
    }

    var body: some View {
        switch entry.kind {
        case .message(let body):
            // (One view, so the transcript's spacing goes above the row and not between its parts.)
            VStack(alignment: .leading, spacing: 10) {
                MessageRow(body: body, at: entry.at, streaming: isStreaming, masked: masked)
                    .equatable()
                // A turn that ended in an error leaves the way back right under it, instead of a prompt to retype.
                if body.role == .error, let prompt = retryPrompt {
                    HStack(spacing: 8) {
                        Button {
                            // Pictures the prompt names by path ("Attached image: /…") go as pictures again, as they
                            // did from the composer (read off the main thread first).
                            let pictures = ComposerLinks.referenced(in: prompt).filter { $0.kind == .image }.map(\.path)
                            guard !pictures.isEmpty else { model.send(prompt, in: session); return }
                            Task { @MainActor in
                                let loaded = await ReferencedPictures.load(pictures)
                                model.send(prompt, in: session, attachments: loaded.attachments)
                            }
                        } label: {
                            Label("Try Again", systemImage: "arrow.clockwise")
                        }
                        .help("Send the same prompt again (attachments aren't sent again — Edit and Resend brings them back)")
                        Button("Edit and Resend") {
                            // The pictures and files it carried come back as their lines (`ComposerLinks.recallText`).
                            let sent = session.entries.last { $0.message?.role == .user && $0.message?.text == prompt }
                            model.pendingComposerText = ComposerLinks.recallText(prompt,
                                                                                 attachments: sent?.message?.attachments ?? [])
                        }
                            .help("Put the prompt back in the box to change it first")
                    }
                    .controlSize(.small)
                    .padding(.leading, Theme.gutter)
                }
            }
        case .tool(let activity):
            if activity.name == UseSkillTool.name {
                SkillCard(activity: activity)
            } else {
                // Opened by the user, the card stays out of the runs that fold (see `TranscriptLayout.items`), and
                // opens again if its row is made afresh.
                ToolCard(activity: activity, workspaceURL: workspaceURL,
                         startsExpanded: session.openToolCards.contains(entry.id)) { [session, id = entry.id] open in
                    if open { session.openToolCards.insert(id) } else { session.openToolCards.remove(id) }
                }
            }
        case .todos(let items):
            // One quiet line; it opens to the list (the plan panel has it in full).
            CollapsedTodoCard(items: items, live: planLive)
        case .ticks(let ticks):
            TicksRow(ticks: ticks)
        case .compaction(let note):
            CompactionCard(note: note)
        case .shots(let shots):
            WorkShotsCard(shots: shots)
        }
    }
}

/// A run of finished tool calls as one quiet gray line — "Ran 2 commands, edited a file ›" — that opens to the
/// calls themselves, one line each. No box: a long agent run reads as its prose.
private struct ToolGroupRow: View, Equatable {
    let entries: [ChatEntry]
    let workspaceURL: URL?
    @State private var expanded = false

    nonisolated static func == (a: ToolGroupRow, b: ToolGroupRow) -> Bool {
        a.workspaceURL == b.workspaceURL && a.entries == b.entries
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Text(TranscriptLayout.summary(of: entries))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.right")
                        .font(Theme.chevronFont)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Hide these tool calls" : "Show each tool call and its result")
            .padding(.leading, Theme.gutter)

            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        if let activity = entry.tool {
                            ToolCard(activity: activity, workspaceURL: workspaceURL)
                        }
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                }
                .padding(.leading, Theme.gutter + 2)
                .padding(.top, 2)
            }
        }
    }
}

private struct MessageRow: View, Equatable {
    @Environment(AppModel.self) private var model
    let body_: MessageBody
    let at: Date
    /// True while this bubble is receiving streamed deltas (its markdown
    /// re-parses throttled rather than per delta).
    let streaming: Bool
    /// What the shield masked before this answer's request went out.
    let masked: ShieldReport?
    @State private var hovering = false

    nonisolated static func == (a: MessageRow, b: MessageRow) -> Bool {
        a.body_ == b.body_ && a.at == b.at && a.streaming == b.streaming && a.masked == b.masked
    }

    init(body: MessageBody, at: Date, streaming: Bool = false, masked: ShieldReport? = nil) {
        self.body_ = body
        self.at = at
        self.streaming = streaming
        self.masked = masked
    }

    var body: some View {
        if body_.role == .user {
            userBubble
        } else {
            HStack(alignment: .top, spacing: 10) {
                // A reply reads as plain text; notices and errors keep their sign.
                if body_.role != .assistant { marker }
                VStack(alignment: .leading, spacing: 4) {
                    // One view while it streams and after: the end of the stream doesn't rebuild the reply.
                    MarkdownView(source: body_.text, throttled: streaming)
                    if let masked, let summary = masked.summary {
                        MaskedChip(summary: summary, categories: masked.categories)
                    }
                    // The time and the read-aloud button sit under a turn's last answer (the one with its stats).
                    if body_.role == .assistant, !streaming, body_.stats != nil {
                        footer
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The replies along the way show them only under the pointer, so the work reads as one flow — floated
                // over the reply's corner, never a line of their own: a row that grew under the pointer moved every
                // row below it, and the transcript jittered as it scrolled under a still mouse.
                .overlay(alignment: .bottomTrailing) {
                    if hovering, body_.role == .assistant, !streaming, body_.stats == nil {
                        footer
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.hairline))
                            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                    }
                }
                .onHover { hovering = $0 }
                .contextMenu {
                    if body_.role == .assistant, !streaming {
                        Button("Read Aloud") { SpeechReader.shared.speak(body_.text) }
                        Button("Copy Reply") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(body_.text, forType: .string)
                        }
                        // The answer, with the question it answered, goes into the default knowledge pack: what the
                        // user's private models should learn to do.
                        if let sessionID = model.selectedSession?.id {
                            Button("Teach This Answer to My Models") {
                                model.transport.teachAnswer(body_.text, sessionID: sessionID)
                            }
                        }
                        // Periscope learns from the answers the person says were right (and the ones they say weren't).
                        if model.config.periscopeCapture, let sessionID = model.selectedSession?.id {
                            Divider()
                            Button("Periscope: This Was Right") {
                                model.transport.periscopeMark(.accepted, response: body_.text, sessionID: sessionID)
                            }
                            Button("Periscope: This Was Wrong") {
                                model.transport.periscopeMark(.corrected, response: body_.text, sessionID: sessionID)
                            }
                        }
                    }
                }
                .background(background)
                .foregroundStyle(foreground)
            }
        }
    }

    /// The user's message: a soft bubble on the right. One sent while the agent worked says whether it has read it.
    private var userBubble: some View {
        // The links at the end of the message show as chips under the bubble; the text keeps their lines, which
        // is what the model read and what ⌃↑ brings back (`ComposerLinks`).
        let parts = ComposerLinks.split(body_.text)
        return VStack(alignment: .trailing, spacing: 4) {
            if !parts.body.isEmpty || (parts.links.isEmpty && body_.attachments.isEmpty) {
                Text(parts.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 9)
                    .padding(.horizontal, 14)
                    .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: Theme.bubbleCorner, style: .continuous))
                    .opacity(body_.steer == .waiting ? 0.7 : 1)
            }
            if !parts.links.isEmpty || !body_.attachments.isEmpty {
                SentMedia(links: parts.links, attachments: body_.attachments)
                    .opacity(body_.steer == .waiting ? 0.7 : 1)
            }
            if let steer = body_.steer, steer != .answered {
                Label(steer == .waiting ? "Sent while working — read at the agent's next step" : "Read by the agent",
                      systemImage: steer == .waiting ? "clock" : "checkmark")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .help(steer == .waiting
                          ? "The agent is in the middle of a step. It reads this before its next one; if it stops first, the message comes back to the box."
                          : "The agent read this mid-task, after the step it was on.")
            }
            MessageStamp(at: at).equatable()
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
    }

    /// The reply's time, stats and read-aloud button.
    private var footer: some View {
        HStack(spacing: 8) {
            ReplyFooter(at: at, stats: body_.stats)
                .equatable()
            ReadAloudButton(text: body_.text)
        }
    }

    @ViewBuilder
    private var marker: some View {
        switch body_.role {
        case .user:
            Image(systemName: "person.crop.circle.fill")
                .foregroundStyle(Theme.userTint)
                .frame(width: 18)
                .padding(.top, 8)
        case .assistant:
            Image(systemName: "sparkle")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .padding(.top, 2)
        case .notice:
            Image(systemName: "info.circle")
                .foregroundStyle(Theme.noticeTint)
                .frame(width: 18)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.errorTint)
                .frame(width: 18)
        }
    }

    @ViewBuilder
    private var background: some View {
        switch body_.role {
        case .user:
            RoundedRectangle(cornerRadius: Theme.corner).fill(Theme.surface)
        case .notice:
            RoundedRectangle(cornerRadius: Theme.corner).fill(Theme.noticeTint.opacity(0.10))
        case .error:
            RoundedRectangle(cornerRadius: Theme.corner).fill(Theme.errorTint.opacity(0.10))
        case .assistant:
            Color.clear
        }
    }

    private var foreground: Color {
        switch body_.role {
        case .notice: Theme.text
        case .error: Theme.errorTint
        default: Theme.text
        }
    }
}

/// "Masked 2 emails and 1 key before sending to Kimi Code" — under an answer from a model that isn't private.
private struct MaskedChip: View {
    let summary: String
    let categories: String
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Label(summary, systemImage: "eye.slash")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Theme.surface, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Masked before sending: \(categories). The real values stayed on this Mac.")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Masked before sending").font(.callout.weight(.semibold))
                Text(categories).font(.callout)
                Text("The model saw placeholders such as ⟦EMAIL_1⟧ instead; Vision put the real values back in what you see here. Change what is masked in Settings ▸ AI Models ▸ Sensitive data.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(width: 300)
        }
    }
}

/// A tool call: one compact line, expandable to the full result.
private struct ToolCard: View {
    @Environment(AppModel.self) private var model
    let activity: ToolActivity
    /// The chat's project, for the paths the file tools name.
    let workspaceURL: URL?
    /// Told when the user opens or closes the card.
    var onToggle: ((Bool) -> Void)?
    @State private var expanded: Bool
    /// A long result opened in full (it starts cut at `ToolOutputPreview`'s limits).
    @State private var showAll = false

    init(activity: ToolActivity, workspaceURL: URL?, startsExpanded: Bool = false, onToggle: ((Bool) -> Void)? = nil) {
        self.activity = activity
        self.workspaceURL = workspaceURL
        self.onToggle = onToggle
        _expanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard activity.output?.isEmpty == false else { return }
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
                onToggle?(expanded)
            } label: {
                header
            }
            .buttonStyle(.plain)

            if !activity.images.isEmpty {
                ToolImageStrip(images: activity.images)
            }
            if !activity.clips.isEmpty {
                ToolClipStrip(clips: activity.clips)
            }

            if expanded, let output = activity.output, !output.isEmpty {
                // A build log can run to megabytes, and laying it out in one go froze the window: the first part
                // shows, and the rest is a click away (or copied whole).
                let preview = showAll ? ToolOutputPreview(text: output, cut: false) : ToolOutputPreview(output)
                // Both ways: a long result is read by scrolling down, not just the first twenty lines of it.
                ScrollView([.horizontal, .vertical]) {
                    Text(preview.text)
                        .font(Theme.mono(11)).fontDesign(.monospaced)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
                .padding(8)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
                .padding(.top, 2)
                .padding(.bottom, 4)
                if preview.cut {
                    HStack(spacing: 10) {
                        Text("Showing the first \(preview.shownLines.formatted()) of \(preview.totalLines.formatted()) lines")
                            .foregroundStyle(.secondary)
                        Button("Show All") { showAll = true }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                        Button("Copy Full Output") { copyToPasteboard(output) }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                        Spacer(minLength: 0)
                    }
                    .font(Theme.metaFont)
                    .padding(.top, 4)
                }
            }
        }
        .padding(.vertical, 3)
        .padding(.leading, Theme.gutter)
        .contextMenu {
            if let output = activity.output {
                Button("Copy Output") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(output, forType: .string)
                }
            }
            if isFilePath, let url = resolvedURL {
                Button("Open in Editor") {
                    model.mode = .code
                    model.code.reveal(url)
                }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: Theme.toolIcon(activity.name))
                .font(Theme.glyphFont)
                .foregroundStyle(tint)
                .frame(width: Theme.statusSlot)
            Text(Theme.toolLabel(activity.name))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text(activity.preview)
                .font(Theme.mono(11)).fontDesign(.monospaced)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                // Head-truncate: the tail of a path or command is the part
                // that identifies it.
                .truncationMode(.head)
            Spacer(minLength: 4)
            if activity.isFinished, let summary = activity.summary, !summary.isEmpty {
                Text(summary)
                    .font(Theme.metaFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 180, alignment: .trailing)
            }
            // The spinner and the chevron share one fixed square, so the row keeps its height when the call ends.
            Group {
                if !activity.isFinished {
                    StatusSpinner()
                } else if activity.output?.isEmpty == false {
                    Image(systemName: "chevron.right")
                        .font(Theme.chevronFont)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                } else {
                    Color.clear
                }
            }
            .frame(width: Theme.statusSlot, height: Theme.statusSlot)
        }
        .contentShape(Rectangle())
    }

    private var tint: Color {
        // Quiet unless something went wrong.
        activity.isOk == false ? Theme.errorTint : .secondary
    }

    private var isFilePath: Bool {
        ["read_file", "write_file", "edit"].contains(activity.name)
    }

    private var resolvedURL: URL? {
        guard isFilePath, !activity.preview.isEmpty else { return nil }
        if activity.preview.hasPrefix("/") { return URL(fileURLWithPath: activity.preview) }
        guard let root = workspaceURL else { return nil }
        return root.appendingPathComponent(activity.preview)
    }
}

/// A tool's result as the expanded card shows it: the first `maxLines` lines and at most `maxBytes`, so opening a
/// huge result never lays out megabytes of text at once.
struct ToolOutputPreview: Equatable {
    static let maxLines = 2_000
    static let maxBytes = 64 * 1_024

    let text: String
    /// Whether some of the result was left out.
    let cut: Bool
    let shownLines: Int
    let totalLines: Int

    private init(text: String, cut: Bool, shownLines: Int, totalLines: Int) {
        self.text = text
        self.cut = cut
        self.shownLines = shownLines
        self.totalLines = totalLines
    }

    /// All of `text`.
    init(text: String, cut: Bool) {
        let lines = Self.lineCount(text.utf8)
        self.init(text: text, cut: cut, shownLines: lines, totalLines: lines)
    }

    init(_ output: String, maxLines: Int = ToolOutputPreview.maxLines, maxBytes: Int = ToolOutputPreview.maxBytes) {
        let utf8 = output.utf8
        // Short enough on both counts: as it is (counting lines only when it might be over).
        if utf8.count <= maxBytes, utf8.count < maxLines || Self.lineCount(utf8) <= maxLines {
            self.init(text: output, cut: false)
            return
        }
        var end = utf8.startIndex
        var lines = 1
        var bytes = 0
        var index = utf8.startIndex
        while index != utf8.endIndex {
            if utf8[index] == UInt8(ascii: "\n") {
                if lines == maxLines { break }
                lines += 1
            }
            bytes += 1
            if bytes > maxBytes { break }
            index = utf8.index(after: index)
            end = index
        }
        // Back up to a character boundary rather than cut one in half.
        while end > output.startIndex, String.Index(end, within: output) == nil { end = utf8.index(before: end) }
        self.init(text: String(output[..<end]), cut: true, shownLines: lines, totalLines: Self.lineCount(utf8))
    }

    private static func lineCount(_ utf8: String.UTF8View) -> Int {
        utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
    }
}

/// The model using one of the user's skills: "Using the deploy skill", expandable to the instructions it read.
private struct SkillCard: View {
    let activity: ToolActivity
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard activity.output?.isEmpty == false else { return }
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "graduationcap.fill")
                        .font(Theme.glyphFont)
                        .foregroundStyle(activity.isOk == false ? Theme.errorTint : Theme.accent)
                        .frame(width: Theme.statusSlot)
                    (Text("Using the ") + Text(activity.preview).fontWeight(.semibold) + Text(" skill"))
                        .font(.system(size: 12))
                    Spacer(minLength: 4)
                    if activity.isFinished, activity.isOk == false, let summary = activity.summary {
                        Text(summary).font(Theme.metaFont).foregroundStyle(Theme.errorTint).lineLimit(1)
                    }
                    Group {
                        if !activity.isFinished {
                            StatusSpinner()
                        } else if !(activity.isOk == false && activity.summary != nil), activity.output?.isEmpty == false {
                            Image(systemName: "chevron.right")
                                .font(Theme.chevronFont)
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: Theme.statusSlot, height: Theme.statusSlot)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded, let output = activity.output, !output.isEmpty {
                ScrollView {
                    Text(output)
                        .font(Theme.mono(11)).fontDesign(.monospaced)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(8)
        .background(Theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
        .padding(.leading, Theme.gutter)
    }
}

/// "✓ Step 2 of 5: Add the option": what the agent ticked off its to-do list, at the point where it did.
private struct TicksRow: View {
    let ticks: PlanTicks

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.successTint)
                .accessibilityLabel("Done")
            Text(ticks.line)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, Theme.gutter)
    }
}

/// The agent's task list.
private struct TodoCard: View {
    let items: [TodoItem]
    let live: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: item.status.icon)
                        .font(.system(size: 10))
                        .foregroundStyle(item.status == .inProgress && !live ? .secondary : item.status.tint)
                    Text(item.content)
                        .font(.callout)
                        .strikethrough(item.status == .completed, color: .secondary)
                        .foregroundStyle(item.status == .completed ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(Theme.hairline).frame(width: 1) }
        .padding(.leading, Theme.gutter + 2)
    }
}

/// The to-do list as one quiet line — "To-do list · 3 of 7 steps done ›" — that opens to the items. Once every step
/// is done it says that with a check mark; when the work ended before, it says how many are open.
private struct CollapsedTodoCard: View {
    let items: [TodoItem]
    /// The work it is for is still going on.
    let live: Bool
    @State private var expanded = false

    var body: some View {
        let done = WorkPlan.isDone(items)
        let headline = WorkPlan.headline(items, live: live)
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    if done {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.successTint)
                    }
                    Text(done ? headline : "To-do list · \(headline)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(Theme.chevronFont)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, Theme.gutter)
            if expanded { TodoCard(items: items, live: live) }
        }
    }
}

/// A divider showing the conversation was compacted to fit the context window.
/// Expands to reveal the summary the model now carries in place of older turns.
private struct CompactionCard: View {
    let note: CompactionNote
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Rectangle().fill(Theme.hairline).frame(width: 16, height: 1)
                    Image(systemName: "scissors")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.noticeTint)
                    Text("Compacted \(note.removed.formatted()) earlier messages to fit the context window")
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded, !note.summary.isEmpty {
                Divider().padding(.vertical, 6)
                ScrollView([.horizontal, .vertical]) {
                    Text(note.summary)
                        .font(Theme.mono(11)).fontDesign(.monospaced)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
                .padding(.bottom, 2)
            }
        }
        .padding(8)
        .background(Theme.noticeTint.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.corner)
                .strokeBorder(Theme.hairline, lineWidth: 1)
        )
        .contextMenu {
            Button("Copy Summary") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(note.summary, forType: .string)
            }
        }
    }
}

// MARK: - Turn phases

/// The live phase card: Planning (draft streaming in) → Execution (green
/// working badge, runtime vs estimate, stamped steps) → Results. Validation
/// happens between execution and results; when it loops back, the card says
/// so and returns to the execution badge.
struct PhaseCard: View, Equatable {
    let state: TurnPhaseState
    /// Whether the turn is still running. A turn that was stopped, or that failed, leaves its card in whatever
    /// phase it had reached: it then says so, instead of "Executing" with a spinner and a runtime that counts on.
    var live = true
    @State private var showSteps = false
    @State private var showDraft = false

    nonisolated static func == (a: PhaseCard, b: PhaseCard) -> Bool {
        a.live == b.live && a.state == b.state
    }

    /// The phases in the order a turn goes through them.
    nonisolated static let order: [TurnPhaseState.Phase] = [.planning, .execution, .validation, .results]

    /// Whether `phase` is behind a turn now in `current`: every phase is once results are in, otherwise the ones
    /// before the current one. (Validation sending the work back to execution makes validation not done again.)
    nonisolated static func isDone(_ phase: TurnPhaseState.Phase, current: TurnPhaseState.Phase) -> Bool {
        if current == .results { return true }
        guard let mine = order.firstIndex(of: phase), let now = order.firstIndex(of: current) else { return false }
        return mine < now
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The phase strip: done phases tick, the live one pulses.
            HStack(spacing: 10) {
                phaseChip(.planning)
                chevron
                phaseChip(.execution)
                chevron
                phaseChip(.validation)
                chevron
                phaseChip(.results)
                Spacer()
                if ended {
                    Text("Ended early").font(Theme.mono(10)).fontDesign(.monospaced).foregroundStyle(.secondary)
                } else if state.phase != .results {
                    runtime
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if ended {
                // The last step recorded is why it ended (stopped, or the error).
                Text(state.steps.last?.text ?? "This turn ended before it finished.")
                    .font(Theme.metaFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            } else {
                switch state.phase {
                case .planning:
                    planningBody
                case .execution:
                    executionBody
                case .validation:
                    validationBody
                case .results:
                    resultsBody
                }
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.corner)
                .strokeBorder(outline, lineWidth: 1)
        )
    }

    /// The turn is over without having reached its results.
    private var ended: Bool { !live && state.phase != .results }

    /// Something still moves on the card: the turn is live and not yet at its results.
    private var ticking: Bool { live && state.phase != .results }

    // MARK: Pieces

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(.tertiary)
    }

    private func phaseChip(_ phase: TurnPhaseState.Phase) -> some View {
        let isLive = phase == state.phase && !ended
        let isDone = Self.isDone(phase, current: state.phase)
        return HStack(spacing: 4) {
            if isLive, state.phase != .planning {
                // Only this dot redraws each second (the card used to, whole, with every step in it).
                SecondPulse(active: ticking) { pulse in
                    Circle()
                        .fill(Theme.successTint)
                        .frame(width: 7, height: 7)
                        .scaleEffect(pulse ? 1.2 : 0.9)
                        .animation(.easeInOut(duration: 0.6), value: pulse)
                }
            } else if isDone {
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.successTint)
            } else {
                Circle().strokeBorder(.tertiary, lineWidth: 1).frame(width: 7, height: 7)
            }
            Text(phase.label)
                .font(.system(size: 10.5, weight: isLive ? .semibold : .regular))
                .foregroundStyle(isLive ? .primary : (isDone ? Theme.successTint : .secondary))
        }
    }

    /// "runtime 1m 5s", counting while the turn runs — written the way the subagents and the plan write durations.
    @ViewBuilder
    private var runtime: some View {
        if let start = state.startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("runtime \(max(0, context.date.timeIntervalSince(start)).formattedDuration)")
                    .font(Theme.mono(10)).fontDesign(.monospaced)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var outline: Color {
        switch state.phase {
        case .planning: Theme.accent.opacity(0.35)
        case .execution, .validation: Theme.successTint.opacity(0.4)
        case .results: (state.stepsOpen == nil ? Theme.successTint : Theme.noticeTint).opacity(0.55)
        }
    }

    // MARK: Planning

    private var planningBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Drafting the plan")
                    .font(.system(size: 11, weight: .semibold))
                StatusSpinner()
                if let kind = state.taskKind {
                    Text(kind.label).font(Theme.metaFont).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if state.draft.isEmpty {
                Text("Reading the ask…")
                    .font(Theme.metaFont)
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 8)
            } else {
                // The live draft: the plan being written right now.
                Text(state.draft)
                    .font(Theme.metaFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(showDraft ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
                Button(showDraft ? "Show less" : "Show the draft") { showDraft.toggle() }
                    .buttonStyle(.plain)
                    .font(Theme.metaFont)
                    .foregroundStyle(Theme.accent)
                    .padding(.bottom, 8)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    // MARK: Execution (the green working badge)

    private var executionBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                // The green, semi-animated working badge, pulsed once a second — deliberately NOT a .repeatForever
                // animation, which re-arms on every redraw and makes the icon bounce clean out of its row (the
                // "bouncing hammer" bug).
                SecondPulse(active: ticking) { pulse in
                    Image(systemName: "hammer.fill")
                        .font(Theme.glyphFont)
                        .foregroundStyle(Theme.successTint)
                        .opacity(pulse ? 1 : 0.55)
                        .animation(.easeInOut(duration: 0.9), value: pulse)
                }
                Text("Executing")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.successTint)
                if let eta = state.etaSeconds {
                    Text("· est. \(TurnPhaseState.phrase(eta))")
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button(showSteps ? "Hide what it's doing" : "What it's doing") { showSteps.toggle() }
                    .buttonStyle(.plain)
                    .font(Theme.metaFont)
                    .foregroundStyle(Theme.accent)
            }
            if let failure = state.lastValidationFailure, state.loopbacks > 0 {
                Text("Validation sent it back (\(state.loopbacks)\(state.loopbackCap.map { " of \($0)" } ?? "") retries): \(failure)")
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.noticeTint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showSteps {
                // Timestamped steps, newest first — what drilling into the badge shows. The last 40, in a box of
                // their own height, so a long run doesn't push a wall of lines into the middle of the transcript.
                let shown = Array(state.steps.suffix(40))
                let first = state.steps.count - shown.count
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        // Known by their place in the whole list: a new step doesn't renumber the others.
                        ForEach(Array(shown.enumerated().reversed()), id: \.offset) { offset, step in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(step.at, style: .time)
                                    .font(Theme.microMono).fontDesign(.monospaced)
                                    .foregroundStyle(.tertiary)
                                Text(step.text)
                                    .font(Theme.captionFont)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .id(first + offset)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    // MARK: Validation

    private var validationBody: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.seal")
                .font(Theme.glyphFont)
                .foregroundStyle(Theme.successTint)
            Text("Validating the work against the plan…")
                .font(.system(size: 11, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    // MARK: Results

    /// What the results are headed: not a green "completed" over a plan with steps left.
    nonisolated static func resultsTitle(_ state: TurnPhaseState) -> String {
        guard let open = state.stepsOpen else { return "Completed with results" }
        return "Ended with \(open) step\(open == 1 ? "" : "s") open"
    }

    private var resultsBody: some View {
        let tint = state.stepsOpen == nil ? Theme.successTint : Theme.noticeTint
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: state.stepsOpen == nil ? "checkmark.circle.fill" : "circle.lefthalf.filled")
                    .font(.system(size: 13))
                    .foregroundStyle(tint)
                Text(Self.resultsTitle(state))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                Spacer()
                if let finished = state.finishedAt {
                    Text(finished, style: .time)
                        .font(Theme.mono(10)).fontDesign(.monospaced)
                        .foregroundStyle(.tertiary)
                }
            }
            if !state.evidence.isEmpty {
                Divider().padding(.vertical, 2)
                ForEach(state.evidence) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: item.kind.symbol)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .frame(width: Theme.statusSlot)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(item.title)
                                    .font(.system(size: 11, weight: .medium))
                                Text(item.at, style: .time)
                                    .font(Theme.microMono).fontDesign(.monospaced)
                                    .foregroundStyle(.tertiary)
                            }
                            if !item.detail.isEmpty {
                                Text(item.detail)
                                    .font(Theme.captionFont)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }
}

/// Its content with a flag that flips once a second while `active` — and only its content redraws for it.
private struct SecondPulse<Content: View>: View {
    let active: Bool
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        if active {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                content(Int(context.date.timeIntervalSinceReferenceDate) % 2 == 0)
            }
        } else {
            content(false)
        }
    }
}

/// One quiet line under a finished turn: "4 files changed · Review ⇧⌘E · 12 prompts ›". The files open as chips
/// under it (each opens in the editor) and in the changed-files panel; the prompts open in the Prompt History window
/// (sorted by time, copyable, with the files and screenshots each one carried). Shown only while the chat is idle, so
/// the bottom of the transcript doesn't shift as files change mid-turn.
private struct TurnFooter: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    @State private var showFiles = false

    var body: some View {
        let files = session.changedFiles
        let prompts = session.promptHistory.count
        if !files.isEmpty || prompts > 1 {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if !files.isEmpty {
                        Button {
                            withAnimation(.easeOut(duration: 0.12)) { showFiles.toggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.badge.gearshape")
                                Text("\(files.count) file\(files.count == 1 ? "" : "s") changed")
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8, weight: .semibold))
                                    .rotationEffect(.degrees(showFiles ? 90 : 0))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(showFiles ? "Hide the files" : "Show the files this chat's tools touched")
                        // The panel says it all, with diffs: no need to offer it while it is open.
                        if !model.showChangedFiles {
                            Text("·")
                            Button("Review") { model.toggleChangedFiles() }
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.accent)
                                .help("Open the changed files, with what git says changed (⇧⌘E)")
                        }
                    }
                    if prompts > 1 {
                        if !files.isEmpty { Text("·") }
                        Button {
                            model.openPromptHistory(chatID: session.id)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "clock.arrow.circlepath")
                                Text("\(prompts) prompts")
                                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("This chat's prompts: sort by time, copy them out, reopen what you attached (⇧⌘H)")
                    }
                    Spacer(minLength: 0)
                }
                .font(Theme.metaFont)
                .foregroundStyle(.secondary)
                if showFiles, !files.isEmpty {
                    ProducedFilesRow(session: session)
                }
            }
            .padding(.leading, Theme.gutter)
            .padding(.top, Theme.rowSpacing)
        }
    }
}

/// Files this session's tools touched, as chips that open in the editor.
private struct ProducedFilesRow: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(session.changedFiles, id: \.url) { change in
                Button {
                    model.mode = .code
                    model.code.reveal(change.url)
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(change.kind.tint).frame(width: 6, height: 6)
                        Text(name(change.url))
                            .font(Theme.mono(11)).fontDesign(.monospaced)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Theme.surface, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("\(change.url.path) — \(change.kind.label)")
                .contextMenu {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([change.url])
                    }
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(change.url.path, forType: .string)
                    }
                }
            }
        }
    }

    private func name(_ url: URL) -> String {
        guard let root = session.workspaceURL, url.path.hasPrefix(root.path) else {
            return url.lastPathComponent
        }
        return String(url.path.dropFirst(root.path.count).drop(while: { $0 == "/" }))
    }
}

/// A live meter of how much of the model's context window the conversation
/// is using: a ring, the percentage, and "41K / 256K". The limit comes from the
/// active provider (user override → server probe → well-known tables →
/// default); the used figure is the server's prompt-token count after the last
/// turn, with the in-flight draft added on, or a character estimate when the
/// server hasn't reported yet. Amber from 70%, red from 90%.
///
/// This form works its figures out itself, for places that show it once (code mode's status bar). The composer
/// works them out once and hands them to `ContextGauge`.
struct ContextGaugeView: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    let draft: String
    /// The short form for a narrow pane: the ring and the percentage.
    var compact = false

    /// "15K", "1M", "256K" — a token count in a few characters. K is 1,024, the way windows are named (a "256K"
    /// model serves 262,144), as everywhere else in the app (`ModelSizes`).
    nonisolated static func short(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let millions = (Double(tokens) / 1_000_000 * 10).rounded() / 10
            return millions >= 10 || millions == millions.rounded() ? "\(Int(millions.rounded()))M" : String(format: "%.1fM", millions)
        }
        if tokens >= 1_024 { return "\(Int((Double(tokens) / 1_024).rounded()))K" }
        return "\(tokens)"
    }

    /// "41%" — the share of the window in use, whole percent (and "<1%" rather than a misleading 0).
    nonisolated static func percent(used: Int, limit: Int) -> String {
        guard limit > 0 else { return "—" }
        let value = Double(used) / Double(limit) * 100
        if used > 0, value < 1 { return "<1%" }
        return "\(Int(value.rounded()))%"
    }

    /// The meter's colour: the accent while there is room, amber from 70%, red from 90%.
    nonisolated static func level(_ fraction: Double) -> Level {
        if fraction >= 0.9 { return .full }
        if fraction >= 0.7 { return .filling }
        return .roomy
    }

    enum Level { case roomy, filling, full }

    var body: some View {
        let transport = model.transport
        let limit = transport.contextLimit(for: session.id)
        let used = transport.contextUsed(for: session, draft: "") + ContextGauge.draftTokens(draft)
        ContextGauge(used: used, limit: limit,
                     help: ContextGauge.helpText(used: used, limit: limit, transport: transport, usage: nil, sessionID: session.id),
                     compact: compact)
            // A model change (or the first look) asks the server what window it serves; the meter follows the answer.
            .task(id: transport.activeModelID ?? "") { transport.ensureContextProbe() }
    }
}

/// The context meter drawn from figures worked out by its owner: no model reads of its own, so the composer can
/// offer two widths of it (whichever fits) without asking for the figures twice.
struct ContextGauge: View {
    let used: Int
    let limit: Int
    let help: String
    /// The short form for a narrow pane: the ring and the percentage.
    var compact = false

    /// What the unsent draft adds: about a token per four bytes, nothing for blank space. (Bytes, not characters:
    /// counting the characters walked the whole draft on every keystroke.)
    nonisolated static func draftTokens(_ draft: String) -> Int {
        guard draft.contains(where: { !$0.isWhitespace }) else { return 0 }
        return max(1, draft.utf8.count / 4)
    }

    /// The tooltip: the figures in full, where the window size comes from, and the last turn's tokens in and out.
    @MainActor
    static func helpText(used: Int, limit: Int, transport: AppTransport, usage: LLMUsage?,
                         sessionID: String? = nil) -> String {
        let name = transport.activeModelID ?? "this model"
        let left = max(limit - used, 0)
        let percent = ContextGaugeView.percent(used: used, limit: limit)
        var text = "Context window for \(name): \(used.formatted()) of \(limit.formatted()) tokens in use (\(percent)), "
            + "\(left.formatted()) left. Where the window size comes from: \(transport.contextSource(for: sessionID)). "
            + "Amber from 70%, red from 90%; the conversation is compacted automatically at "
            + "\(Int(Compaction.triggerFraction * 100))%. Type /compact to free space now, /context for the figures."
        if let usage {
            text += "\nLast turn: \(usage.promptTokens.formatted()) tokens in · \(usage.completionTokens.formatted()) out."
        }
        return text
    }

    var body: some View {
        let fraction = limit > 0 ? Double(used) / Double(limit) : 0
        let level = ContextGaugeView.level(fraction)
        let color = tint(level)
        let percent = ContextGaugeView.percent(used: used, limit: limit)
        HStack(spacing: 5) {
            ZStack {
                Circle()
                    .stroke(Theme.hairline, lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: min(max(fraction, 0), 1))
                    .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 13, height: 13)
            .animation(.easeOut(duration: 0.25), value: fraction)
            Text(percent)
                .monospacedDigit()
                .foregroundStyle(level == .roomy ? Color.secondary : color)
            if !compact {
                Text("\(ContextGaugeView.short(used)) / \(ContextGaugeView.short(limit))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context window")
        .accessibilityValue("\(percent) used, \(used.formatted()) of \(limit.formatted()) tokens")
    }

    private func tint(_ level: ContextGaugeView.Level) -> Color {
        switch level {
        case .full: Theme.errorTint
        case .filling: Theme.noticeTint
        case .roomy: Theme.accent
        }
    }
}

/// Shown while the agent works between replies: what it's doing (the tool running, a retry, thinking), and — for
/// reasoning models — a live tail of its thinking. One steady row that changes its words as tools come and go,
/// instead of appearing and vanishing with each. The icon is steady (a bouncing "working" icon reads as motion the
/// user didn't ask for); the headline redraws once a second, from the app's one progress clock, while a turn runs
/// (a retry's countdown, seconds of thinking, and how long the model has been quiet when nothing has arrived for a
/// while — a stalled stream otherwise looked exactly like a working one).
private struct ThinkingRow: View {
    let session: SessionVM
    private var clock: ProgressClock { .shared }

    var body: some View {
        // A running tool counts its seconds too: a long build or test run says how long it has been going.
        let counting = session.retry != nil || (!session.reasoning.isEmpty && session.reasoningStarted != nil)
            || session.running
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: session.reasoning.isEmpty ? "sparkle" : "brain")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Group {
                    if counting {
                        // Reading the clock is what redraws the row each tick; it only ticks while something runs,
                        // so a stale tick never shows an older time than now.
                        Text(headline(now: max(clock.now, Date())))
                    } else {
                        Text(headline(now: Date()))
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                // A retry's line wraps, as it always did: cut in the middle it lost the countdown and the attempt.
                .lineLimit(session.retry == nil ? 1 : nil)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: session.retry != nil)
                Spacer()
            }
            .frame(minHeight: 20)
            if !session.reasoning.isEmpty {
                // Three lines from its first word: grown a line at a time, it pushed the bottom down as it streamed.
                Text(tail)
                    .font(Theme.metaFont)
                    .foregroundStyle(.tertiary)
                    .lineLimit(3, reservesSpace: true)
                    .truncationMode(.head)
                    .padding(.leading, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func headline(now: Date) -> String {
        if session.stopping { return "Stopping…" }
        if let retry = session.retry {
            let wait = Int(retry.nextAttempt.timeIntervalSince(now).rounded(.up))
            if RequestRetry.isUsageReason(retry.reason) {
                let when = wait > 0 ? "checking again in \(Self.elapsed(wait))" : "checking now"
                return "Paused: \(retry.reason) — \(when). Stop to give up."
            }
            let when = wait > 0 ? "retrying in \(Self.elapsed(wait))" : "retrying now"
            return "Model unavailable (\(retry.reason)) — \(when) · attempt \(retry.attempt + 1). Stop to give up."
        }
        if let activity = session.activity { return activity }
        if session.streamingID != nil { return "Writing…" }
        if let entry = TranscriptLayout.runningToolEntry(in: session.entries), let tool = entry.tool {
            let line = "\(Theme.toolLabel(tool.name)) \(tool.preview)"
            let seconds = Int(now.timeIntervalSince(entry.at))
            return seconds >= 5 ? "\(line) · \(Self.elapsed(seconds))" : line
        }
        let quiet = session.quietFor(now: now).map { " · model quiet for \($0.formattedDuration)" } ?? ""
        if !session.reasoning.isEmpty, let start = session.reasoningStarted {
            return "Thinking… \(Int(now.timeIntervalSince(start)))s" + quiet
        }
        return "Working…" + quiet
    }

    /// "42s", "3m 05s", "1h 02m".
    static func elapsed(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return String(format: "%dm %02ds", seconds / 60, seconds % 60) }
        return String(format: "%dh %02dm", seconds / 3_600, (seconds % 3_600) / 60)
    }

    /// The last few lines of reasoning, flattened.
    private var tail: String {
        let flat = session.reasoning.suffix(400).replacingOccurrences(of: "\n", with: " ")
        return String(flat).trimmingCharacters(in: .whitespaces)
    }
}

/// The active `/goal`, above the composer.
private struct GoalBanner: View {
    let goal: SessionVM.GoalState
    let session: SessionVM

    var body: some View {
        // The shared progress clock refreshes the remaining-time label once a second while work runs.
        let now = ProgressClock.shared.now
        HStack(spacing: 8) {
            Image(systemName: goal.deadline == nil ? "target" : "repeat")
                .foregroundStyle(Theme.accent)
            Text("\(goal.deadline == nil ? "Goal" : "Loop") · round \(goal.round)")
                .font(.system(size: 11, weight: .semibold))
            Text(goal.text)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if let deadline = goal.deadline {
                Text("\(LoopUntilProtocol.remaining(deadline, now: now)) left")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text("⌘. to stop")
                .font(Theme.stampFont)
                .foregroundStyle(.tertiary)
        }
        .statusStrip(tint: Theme.accent)
        .help(goal.deadline.map { "Continuous improvement until \($0.formatted(date: .abbreviated, time: .standard)). The model cannot end it early." }
              ?? "Keep working until the model declares the goal complete")
    }
}

/// Matching slash commands while typing "/…".
private struct SlashHints: View {
    let matches: [SlashCommand.Info]
    let pick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(matches, id: \.usage) { info in
                Button {
                    pick(info.usage)
                } label: {
                    HStack(spacing: 10) {
                        Text(info.usage).font(Theme.mono(11)).fontDesign(.monospaced)
                        Text(info.summary).font(Theme.metaFont).foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.vertical, 3).padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

/// Per-chat thinking level, next to the permission preset.
private struct ThinkingMenu: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        let fallback = model.config.storedRoute(for: session.id)?.thinking
        let current = session.thinking ?? fallback
        Menu {
            Button {
                session.thinking = nil
            } label: {
                Label("Provider default (\(fallback?.label ?? "server default"))",
                      systemImage: session.thinking == nil ? "checkmark" : "")
            }
            Divider()
            ForEach(ThinkingLevel.allCases, id: \.self) { level in
                Button {
                    session.thinking = level
                } label: {
                    Label("\(level.label) — \(level.blurb)",
                          systemImage: session.thinking == level ? "checkmark" : level.symbol)
                }
            }
        } label: {
            Label("Thinking: \(current?.label ?? "Default")", systemImage: current?.symbol ?? "brain")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .foregroundStyle(.secondary)
        .disabled(session.running)
        .help("How hard the model thinks before answering (sent as reasoning_effort / enable_thinking). Also: /think <level>")
    }
}

/// The permission question, answered inline above the composer.
///
/// The buttons sit on the first line and the command or path under them is cut to a few lines: a long script used to
/// be laid out in full, so the card grew taller than the window, crushed the transcript above it to nothing and pushed
/// its own buttons below the bottom edge — the approval ended up far from the work it was about. The whole text is a
/// click away, in a scroll view of its own with a ceiling.
private struct GateCard: View {
    @Environment(AppModel.self) private var model
    let gate: GateVM
    let session: SessionVM
    @State private var expanded = false

    var body: some View {
        let preview = GatePreview(gate.detail)
        Card(fill: Theme.noticeTint.opacity(0.12)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label("The agent needs permission", systemImage: "exclamationmark.shield.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.noticeTint)
                        .lineLimit(1)
                    Text(Theme.toolLabel(gate.name))
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Full access") {
                        // Stops the asking for good: every chat, this question included.
                        model.transport.applyPreset(.fullAccess)
                    }
                    .buttonStyle(.link)
                    .font(Theme.metaFont)
                    .help("Allow this and never ask again: switches every chat to Full access (the toolbar's shield sets it back).")
                    Button("Deny") {
                        model.transport.answerGate(sessionID: session.id, gateID: gate.id, allow: false)
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                    Button("Allow Once") {
                        model.transport.answerGate(sessionID: session.id, gateID: gate.id, allow: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                }
                if expanded {
                    ScrollView {
                        Text(preview.full)
                            .font(Theme.mono(11)).fontDesign(.monospaced)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: GatePreview.expandedHeight)
                } else {
                    Text(preview.shown)
                        .font(Theme.mono(11)).fontDesign(.monospaced)
                        .textSelection(.enabled)
                        .lineLimit(GatePreview.maxLines)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if preview.isCut {
                    Button(expanded ? "Show less" : preview.moreLabel) { expanded.toggle() }
                        .buttonStyle(.link)
                        .font(Theme.metaFont)
                }
            }
        }
        .onChange(of: gate.id) { expanded = false }
    }
}

/// What a permission card shows of a question's detail: a few short lines, and how much more there is.
struct GatePreview: Equatable {
    /// Lines shown before "Show all".
    static let maxLines = 6
    /// Characters of one line shown before it is cut.
    static let maxLineLength = 240
    /// The tallest the expanded text gets; past it, it scrolls.
    static let expandedHeight: CGFloat = 260
    /// The most of a detail ever laid out, even expanded (a pasted multi-megabyte script would stall the window).
    static let maxFullLength = 60_000

    let shown: String
    let full: String
    let isCut: Bool
    let totalLines: Int

    init(_ detail: String) {
        let lines = detail.split(separator: "\n", omittingEmptySubsequences: false)
        totalLines = lines.count
        var cut = lines.count > Self.maxLines
        let head = lines.prefix(Self.maxLines).map { line -> String in
            guard line.count > Self.maxLineLength else { return String(line) }
            cut = true
            return String(line.prefix(Self.maxLineLength)) + "…"
        }
        shown = head.joined(separator: "\n")
        isCut = cut
        if detail.count > Self.maxFullLength {
            full = String(detail.prefix(Self.maxFullLength))
                + "\n… \((detail.count - Self.maxFullLength).formatted()) more characters not shown"
        } else {
            full = detail
        }
    }

    var moreLabel: String {
        totalLines > Self.maxLines ? "Show all \(totalLines.formatted()) lines" : "Show all"
    }
}

/// First-run content for an empty chat: what this is, and a few openers. A chat without a project is a regular
/// conversation: general openers (and a couple of the user's skills), with a small link to open a folder for code.
private struct ChatStarterView: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    let send: (String) -> Void
    @State private var skills: [Skill] = []

    private var suggestions: [(String, String)] {
        if session.isPlain {
            var openers = [
                ("lightbulb", "Explain something simply"),
                ("pencil.line", "Help me write or rewrite something"),
                ("globe", "Summarise a web page"),
                ("list.bullet.clipboard", "Plan something with me"),
            ]
            for skill in skills.prefix(2) { openers.append(("graduationcap", "Use the \(skill.name) skill")) }
            return openers
        }
        return [
            ("map", "Give me a tour of this codebase — the entry points and how it fits together"),
            ("ant", "Find and fix any bugs you can verify with the tests"),
            ("doc.text", "Write a README section describing how to build and run this"),
            ("checklist", "What would you improve first in this project, and why?"),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.projectName ?? session.title)
                        .font(.title3.weight(.semibold))
                    Text(model.config.storedRoute(for: session.id).map { "Running on \($0.displayName)" }
                         ?? "No model configured")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            ForEach(suggestions, id: \.1) { icon, text in
                Button {
                    send(text)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: icon)
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(text)
                            .font(.callout)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
                }
                .buttonStyle(.plain)
            }

            if session.isPlain {
                Button("Open a folder to work on code") { model.chooseProject() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
        }
        .task(id: session.id) {
            guard session.isPlain else { return }
            let disabled = model.config.disabledSkills
            let transport = model.transport
            // Read off the main thread (a walk over every skill folder), and shared with the "/" autocomplete.
            let all = await SlashSkillCache.load(project: session.workspaceURL, revision: transport.skillsRevision,
                                                 sources: model.config.skillSources,
                                                 locations: transport.skillLocations)
            guard !Task.isCancelled else { return }
            skills = all.filter { !$0.shadowed && !disabled.contains($0.id) && $0.kind == .skill && $0.origin != .builtin }
        }
    }
}

/// Wraps chips onto as many lines as they need. Each chip is measured once per layout pass (the sizes are cached
/// for placing), not once to size the row and again to place it.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func updateCache(_ cache: inout [CGSize], subviews: Subviews) {
        cache = makeCache(subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for size in cache {
            if x + size.width > width, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for (subview, size) in zip(subviews, cache) {
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}


// MARK: - Model switching

/// The model in use, and one click to change it: what each Spark Swapper box serves (switching it), and the
/// routes configured in Settings.
private struct ModelMenu: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        let spark = model.spark
        let route = model.config.storedRoute(for: session.id)
        let current = model.transport.modelInUse(for: session.id) ?? route?.model ?? "No model"
        let label = route?.displayLabel(resolvedModel: current)
        let displayed = label?.title ?? GuardianLocalModel.modelName(from: current)
        let limit = model.transport.contextLimit(for: session.id)
        ModelPickerButton(sessionID: session.id) {
            HStack(spacing: 4) {
                if let person = session.person {
                    PersonAvatar(person: person, size: 14)
                    Text(person.displayName)
                } else {
                    Label("\(displayed) · \(ModelSizes.short(limit))", systemImage: spark.isSwitchingMainModel ? "hourglass" : "cpu")
                }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8))
            }
        }
        .fixedSize()
        .foregroundStyle(.secondary)
        .disabled(session.running)
        .help("Model in use and its context window. Pick another, including a model a Spark Swapper box serves (also /swap).")
        .task { if spark.boxes.contains(where: { $0.status == nil }) { await spark.refreshAll() } }
    }

    /// "Qwen3.8 27B — 1M · 27 tok/s measured here  (serving)"
    static func line(_ m: SwapperStatus.Model, status: SwapperStatus) -> String {
        var text = "\(m.title) — \(ModelSizes.short(m.window))"
        if let speed = m.speedText() { text += " · \(speed)" }
        if !m.isInstalled { text += " · Not installed" }
        else if m.key == status.active { text += "  (serving)" } else if m.running { text += "  (loading)" }
        return text
    }

    static func short(_ n: Int) -> String { ModelSizes.short(n) }
}

/// Live progress while a box switches models, above the composer. The lines count the time as they go: they redraw
/// once a second, in a timeline of their own (nothing ticks while no box is switching).
private struct SparkSwapBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if !model.spark.progressLines.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.spark.progressLines, id: \.self) { line in
                            Text(line)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }
                }
                Spacer()
            }
            .statusStrip(tint: Theme.noticeTint)
        }
    }
}
