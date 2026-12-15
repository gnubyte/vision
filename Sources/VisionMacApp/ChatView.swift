import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VisionHarnessCore

/// The conversation: transcript, permission prompts, and the composer.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    @State private var draft = ""
    /// Grows with the draft, between one line and a sensible ceiling.
    @State private var composerHeight: CGFloat = 32
    /// Attachments queued to go out with the next message.
    @State private var attachments: [MessageAttachment] = []
    /// Skills offered in the "/" autocomplete, loaded when the user starts typing a command.
    @State private var slashSkills: [Skill] = []
    @State private var slashSkillsRevision = -1
    /// Draft autosave: keystrokes land on disk a couple of seconds after the
    /// last one, so a crash or restart never loses an unsent prompt.
    @State private var draftSaveTask: Task<Void, Never>?
    /// A draft restored from disk for this chat (shown with a Clear button).
    @State private var restoredDraft = false
    /// Attachments queued in other chats, kept while this view shows a different one.
    @State private var attachmentStash: [String: [MessageAttachment]] = [:]
    /// Folders waiting in the box as chips ("Add Folder…"): they join the chat with the next message, which ends with
    /// a line for each (see `ChatFolders`).
    @State private var folders: [String] = []
    /// Folder chips waiting in other chats' boxes.
    @State private var folderStash: [String: [String]] = [:]
    /// Files linked by path (pasted or dropped from Finder): chips in the box, an "Attached file: /path" line each in
    /// the message (see `ComposerLinks`). Those waiting in other chats' boxes are stashed like the folders.
    @State private var fileLinks: [String] = []
    @State private var fileLinkStash: [String: [String]] = [:]
    /// Whether the end of the transcript is on screen. New output follows the bottom only then: someone who
    /// scrolled up to read is left where they are.
    @State private var atBottom = true
    /// ⌃↑/⌃↓ (or ⌥⌘↑/⌥⌘↓) in the composer: the walk through the prompts sent before.
    @State private var recall = PromptRecall()
    /// Pictures and files the prompt's text names by path ("Attached image: /…", a recalled prompt): cards in the
    /// tray, read a moment after typing stops (`ComposerReferences`).
    @State private var referenced: [ComposerLink] = []
    @State private var references = ComposerReferences()
    /// Where each picture and file waiting in the box is kept on disk (by `trayID`), so the saved draft can name
    /// them by path and a relaunch brings them back as lines.
    @State private var keptTray: [String: String] = [:]
    /// Pictures the prompt names by path are being read to go with it (see `send`).
    @State private var sendingPictures = false

    private var transport: AppTransport { model.transport }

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
            // The transcript changes with every streamed chunk: in a scope of its own, so the composer and the
            // prompts don't redraw with it (see `ObservationScope`).
            ObservationScope { transcript }
            gates
            composer
        }
        .background(Theme.canvas)
        .onChange(of: draft) { _, text in
            guard text.hasPrefix("/"), slashSkillsRevision != transport.skillsRevision || slashSkills.isEmpty else { return }
            slashSkillsRevision = transport.skillsRevision
            slashSkills = transport.skills(for: session)
        }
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
        .onChange(of: model.code.pendingMention) { _, mention in
            guard let mention else { return }
            insertMention(mention)
            model.code.pendingMention = nil
        }
        .onAppear {
            // Restore an unsent draft this chat had when it was last closed.
            let saved = ComposerLinks.restore(transport.savedDraft(session.id), chips: chipLinks)
            if !saved.isEmpty, draft.isEmpty {
                draft = saved
                restoredDraft = true
            }
            takeReturnedDraft()
        }
        .onChange(of: draft) { _, text in
            scheduleDraftSave(text)
            references.update(text) { referenced = $0 }
            // Typing over a recalled prompt keeps it: the walk is over.
            if recall.isBrowsing, text != recall.shown { recall.end() }
        }
        .onChange(of: session.returnedDraft) { _, _ in takeReturnedDraft() }
        // "Read replies aloud" (ReadAloud.swift): the chat on screen finished a turn.
        .onChange(of: SpeechReader.Turn(session: session.id, running: session.running)) { was, now in
            if was.session == now.session, was.running, !now.running { SpeechReader.shared.turnEnded(in: session) }
        }
        // A chip added or taken off changes what the kept draft spells out, even with nothing typed.
        .onChange(of: folders) { _, _ in scheduleDraftSave(draft) }
        .onChange(of: fileLinks) { _, _ in scheduleDraftSave(draft) }
        .onChange(of: attachments.map(\.trayID)) { _, _ in keepTrayForDraft() }
        .onChange(of: model.pendingHistorySteps) { _, steps in
            // The screenshot mode walks the history the way the keys do.
            guard let steps else { return }
            for _ in 0..<abs(steps) { _ = stepHistory(steps > 0 ? 1 : -1) }
            model.pendingHistorySteps = nil
        }
        .onChange(of: session.id) { oldID, newID in
            // The chat changed under this view. What was typed for the previous chat is saved now — the autosave
            // that was pending for it is about to be replaced by the new chat's — and its queued attachments wait
            // with it instead of going out with the next chat's message.
            draftSaveTask?.cancel()
            transport.saveDraft(oldID, draftForDisk)
            attachmentStash[oldID] = attachments.isEmpty ? nil : attachments
            folderStash[oldID] = folders.isEmpty ? nil : folders
            fileLinkStash[oldID] = fileLinks.isEmpty ? nil : fileLinks
            attachments = attachmentStash[newID] ?? []
            folders = folderStash[newID] ?? []
            fileLinks = fileLinkStash[newID] ?? []
            let saved = ComposerLinks.restore(transport.savedDraft(newID), chips: chipLinks)
            draft = saved
            restoredDraft = !saved.isEmpty
            atBottom = true
            recall.reset(items: [])
            takeReturnedDraft()
        }
        .onDisappear {
            // Leaving the view (another mode, the window closing): don't wait for the autosave.
            draftSaveTask?.cancel()
            transport.saveDraft(session.id, draftForDisk)
        }
        .onChange(of: model.pendingComposerText) { _, text in
            guard let text else { return }
            draft = text
            composerHeight = min(max(ComposerField.minHeight, 90), ComposerField.maxHeight)
            model.pendingComposerText = nil
        }
        .onChange(of: model.pendingComposerAttachments) { _, items in
            // "Attach again" from the prompt history: the files and screenshots an earlier prompt carried.
            guard !items.isEmpty else { return }
            for item in items where !attachments.contains(item) { attachments.append(item) }
            model.pendingComposerAttachments = []
        }
    }

    /// Persist the draft a couple of seconds after typing stops. Sent prompts
    /// clear it (see `send`).
    private func scheduleDraftSave(_ text: String) {
        draftSaveTask?.cancel()
        let sessionID = session.id
        draftSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            transport.saveDraft(sessionID, forDisk(text))
            if !text.isEmpty { restoredDraft = false }
        }
    }

    /// The folder and file chips in the box, as links — and the pictures and files waiting there that are kept on
    /// disk, as the "Attached image:" / "Attached file:" lines a draft saved for a relaunch names them by.
    private var chipLinks: [ComposerLink] {
        folders.map(ComposerLink.folder) + fileLinks.map(ComposerLink.file)
            + attachments.compactMap { item in
                keptTray[item.trayID].map { item.kind == .image ? ComposerLink.image($0) : ComposerLink.file($0) }
            }
    }

    /// Keep what waits in the box on disk (off the main thread), for the saved draft (`chipLinks`).
    private func keepTrayForDraft() {
        let waiting = attachments.filter { keptTray[$0.trayID] == nil }
        guard !waiting.isEmpty else { return }
        let store = transport.attachments
        Task { @MainActor in
            let kept = await Task.detached(priority: .utility) {
                waiting.map { (id: $0.trayID, path: store.reference($0).path) }
            }.value
            for item in kept { if let path = item.path { keptTray[item.id] = path } }
            scheduleDraftSave(draft)
        }
    }

    /// The draft as it is kept on disk: its chips written out as their lines, so a chat opened after a relaunch
    /// brings the full paths back in the text (`ComposerLinks.restore` takes them off again while the chips are
    /// still in the box).
    private var draftForDisk: String { forDisk(draft) }

    /// `text` with the chips written out. Without chips it is kept exactly as typed (`compose` trims the end, which
    /// would eat a newline still being typed).
    private func forDisk(_ text: String) -> String {
        let links = chipLinks
        return links.isEmpty ? text : ComposerLinks.compose(text, links: links)
    }

    // MARK: - Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.rowSpacing) {
                    if session.entries.isEmpty {
                        ChatStarterView(session: session) { text in
                            model.send(text, in: session)
                        }
                        .padding(.top, 40)
                    }
                    ForEach(session.entries) { entry in
                        EntryRow(entry: entry, session: session)
                            .id(entry.id)
                    }
                    // The live turn-phase card sits under the newest entry
                    // while a turn runs; the finished one stays until the
                    // next turn replaces it.
                    if let phase = session.visibleTurnPhase {
                        PhaseCard(state: phase, live: session.running)
                            .padding(.leading, Theme.gutter)
                            .id("phase-\(phase.turnID)")
                    }
                    if !session.running, session.promptHistory.count > 1 {
                        PromptHistoryView(session: session)
                            .padding(.leading, Theme.gutter)
                    }
                    if session.running, session.entries.last?.tool?.isFinished ?? true {
                        ThinkingRow(session: session)
                    }
                    if !session.changedFiles.isEmpty {
                        ProducedFilesRow(session: session)
                    }
                    // In the lazy stack this exists only while the end of the transcript is on screen, which is
                    // exactly what `atBottom` needs to know.
                    Color.clear.frame(height: 1).id(bottomAnchor)
                        .onAppear { atBottom = true }
                        .onDisappear { atBottom = false }
                }
                .padding(.horizontal, Theme.contentPadding)
                .padding(.vertical, 20)
                .frame(maxWidth: Theme.maxTranscriptWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .bottom) {
                if !atBottom, !session.entries.isEmpty {
                    Button {
                        atBottom = true
                        scroll(proxy)
                    } label: {
                        Label(session.running ? "Jump to Latest" : "Jump to End", systemImage: "arrow.down")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
                    .help("Scroll to the end of the chat")
                }
            }
            .onChange(of: session.entries.count) { _, _ in
                // Your own message always comes into view; the agent's output only follows the bottom.
                if session.entries.last?.message?.role == .user { atBottom = true }
                if atBottom { scroll(proxy) }
            }
            .onChange(of: lastEntryLength) { _, _ in if atBottom { scroll(proxy) } }
            .onChange(of: session.id) { _, _ in
                proxy.scrollTo(bottomAnchor, anchor: .bottom)
            }
            .onAppear {
                proxy.scrollTo(bottomAnchor, anchor: .bottom)
                // The first pass runs before the transcript has laid out, so
                // repeat once the run loop has caught up.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    proxy.scrollTo(bottomAnchor, anchor: .bottom)
                }
            }
        }
    }

    private let bottomAnchor = "transcript-bottom"

    /// Streaming text changes the last entry without changing the count.
    private var lastEntryLength: Int {
        // (utf8.count is constant-time for native strings; `count` walked the whole reply on every token.) A message
        // waiting for the agent to read it stays at the bottom; the reply streaming above it is the one that grows.
        session.entries.last(where: { $0.message?.steer != .waiting })?.message?.text.utf8.count ?? 0
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo(bottomAnchor, anchor: .bottom)
        }
    }

    // MARK: - Gates

    @ViewBuilder
    private var gates: some View {
        if let gate = session.pendingGates.last {
            GateCard(gate: gate, session: session)
                .padding(.horizontal, Theme.contentPadding)
                .padding(.vertical, 10)
                .frame(maxWidth: Theme.maxTranscriptWidth)
                .frame(maxWidth: .infinity)
                .background(.thinMaterial)
        }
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
            }
            if !session.runningBackgroundJobs.isEmpty || !session.runningAgentRuns.isEmpty {
                SubagentsBar(session: session)
            }
            if !slashMatches.isEmpty {
                SlashHints(matches: slashMatches) { usage in
                    let word = usage.split(separator: " ").first.map(String.init) ?? usage
                    draft = word + " "
                }
            }
            // (Finding the running tool reads the whole transcript, so it is scoped like the transcript is.)
            ObservationScope {
                if let tool = session.runningTool {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("\(Theme.toolLabel(tool.name).lowercased()) \(tool.preview)")
                            .font(Theme.metaFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                }
            }

            if recall.isBrowsing {
                recallBar
            }
            // Voice input (⇧⌘S) listening, or why it couldn't (Dictation.swift).
            DictationBar()

            // The card: the prompt on top, and inside it a row with how it runs and the send button.
            VStack(alignment: .leading, spacing: 4) {
                if !attachments.isEmpty || !folders.isEmpty || !fileLinks.isEmpty || !referenced.isEmpty {
                    ComposerTray(folders: $folders, fileLinks: $fileLinks, attachments: $attachments,
                                 referenced: referenced,
                                 onRemoveReference: { draft = ComposerLinks.removing($0, from: draft) })
                }

                ComposerField(text: $draft, height: $composerHeight,
                              isEnabled: composerEnabled, onSubmit: send, onHistory: stepHistory,
                              onMedia: take)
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
        HStack(spacing: 8) {
            attachMenu
            DictationMicButton()
                .disabled(!composerEnabled)
            // The controls scroll rather than truncate when the window is narrow.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    Label(session.preset.label, systemImage: session.preset.icon)
                        .foregroundStyle(session.preset == .fullAccess ? Theme.errorTint : .secondary)
                    ModelMenu(session: session)
                    ThinkingMenu(session: session)
                    SkillsButton(session: session)
                    // The unsent prompt is saved every couple of seconds;
                    // this clears it (and the field) on demand.
                    if !draft.isEmpty || restoredDraft {
                        Button {
                            draft = ""
                            restoredDraft = false
                            transport.clearDraft(session.id)
                        } label: {
                            Label("Clear draft", systemImage: "eraser")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Clear the unsent prompt (it is saved automatically every few seconds)")
                    }
                    // (Adding a folder and sending to Guardian are in the + menu; the project is in the
                    // window's toolbar. They are not repeated here: this row is the model and how it runs.)
                }
                .fixedSize()
            }
            .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)
            // Narrow (code mode's chat pane): the last turn's usage gives way, then the token figures.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    if let usage = session.lastUsage {
                        Text("\(usage.promptTokens.formatted()) in · \(usage.completionTokens.formatted()) out")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    ContextGaugeView(session: session, draft: draft)
                }
                .fixedSize()
                ContextGaugeView(session: session, draft: draft)
                    .fixedSize()
                // Narrower still: the ring and the percentage alone.
                ContextGaugeView(session: session, draft: draft, compact: true)
                    .fixedSize()
            }
            .layoutPriority(1)
            sendButtons
        }
        .font(Theme.metaFont)
    }

    /// The field takes typing while the chat is idle, and while a turn runs that takes messages (see `send`).
    private var composerEnabled: Bool {
        !session.running || (session.acceptsSteering && !session.stopping)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !folders.isEmpty
            || !fileLinks.isEmpty
    }

    private var placeholder: String {
        if session.running {
            return session.acceptsSteering && !session.stopping
                ? "Add to what the agent is doing — it reads this at its next step"
                : "The agent is working…"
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
            RoundButton(symbol: session.stopping ? "hourglass" : "stop.fill", fill: .primary, glyph: Theme.canvas) {
                transport.stopSession(session.id)
                SpeechReader.shared.stop(hushing: session.id)
            }
            .disabled(session.stopping)
            .help(session.stopping ? "Stopping…" : "Stop the agent (⌘.)")
            .accessibilityLabel(session.stopping ? "Stopping" : "Stop the agent")
        } else {
            RoundButton(symbol: "arrow.up", fill: canSend ? Theme.accent : Theme.accent.opacity(0.4), action: send)
                .disabled(!canSend)
                .help("Send (↩) · ⌃↑ ⌃↓ or ⌥⌘↑ ⌥⌘↓ for earlier prompts")
                .accessibilityLabel("Send")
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
            .font(Theme.metaFont)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 8)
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
        draft = draft.isEmpty ? text : text + "\n\n" + draft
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
        draftSaveTask?.cancel()
        draft = ""
        attachments = []
        folders = []
        fileLinks = []
        transport.clearDraft(session.id)
        restoredDraft = false
        atBottom = true
    }

    /// Pick an image from disk and stage it as an attachment.
    private func attachImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { stage(url, kind: .image) }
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
                stageFolders([url.path])
            } else {
                stage(url, kind: .file)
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
        stageFolders(panel.urls.map(\.path))
    }

    /// Folder chips, each once; one too wide to work in (the whole disk, the home folder…) is refused with a note.
    private func stageFolders(_ paths: [String]) {
        for path in paths {
            if let reason = ChatFolders.refusal(path) {
                session.note(reason)
                continue
            }
            let folder = ChatFolders.normalize(path)
            if !folders.contains(folder) { folders.append(folder) }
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
            Task { @MainActor in
                for (url, role) in await ComposerPasteboard.roles(of: urls) {
                    switch role {
                    case .folder: stageFolders([url.path])
                    case .image: stage(url, kind: .image)
                    case .file:
                        let file = ChatFolders.normalize(url.path)
                        if !fileLinks.contains(file) { fileLinks.append(file) }
                    }
                }
            }
        }
    }

    /// Picture data from the clipboard, re-encoded to PNG off the main thread (as `stage` does a picture file).
    private func stageImage(_ data: Data, name: String) {
        Task { @MainActor in
            let png = await Task.detached(priority: .userInitiated) { () -> Data? in
                NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
                    ?? NSImage(data: data)?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?
                        .representation(using: .png, properties: [:])
            }.value
            guard let png, !attachments.contains(where: { $0.data == png }) else { return }
            attachments.append(MessageAttachment(kind: .image, name: name, data: png))
        }
    }

    /// Read the file and, for images, re-encode to PNG so any model can see
    /// it. Runs off the main thread — a large screenshot re-encoded on the
    /// main thread would freeze the window mid-typing.
    private func stage(_ url: URL, kind: MessageAttachment.Kind) {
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
            guard !attachments.contains(where: { $0.name == staged.name && $0.data == staged.data }) else { return }
            attachments.append(staged)
        }
    }

    private func insertMention(_ path: String) {
        if !draft.isEmpty, !draft.hasSuffix(" ") { draft += " " }
        draft += "@\(path) "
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
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        // Only push text and re-measure when the string actually changed:
        // SwiftUI re-evaluates this view on every keystroke-adjacent update,
        // and a TextKit layout of a very long draft per update freezes typing.
        let changed = textView.string != text
        if changed { textView.string = text }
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

        init(_ parent: ComposerField) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            reportHeight(textView)
        }

        /// An NSViewRepresentable has no intrinsic size in SwiftUI, so without
        /// this the field expands to swallow the whole pane.
        func reportHeight(_ textView: NSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            let target = min(max(ComposerField.minHeight,
                                 (used + textView.textContainerInset.height * 2).rounded(.up)),
                             ComposerField.maxHeight)
            guard abs(target - parent.height) > 0.5 else { return }
            let binding = parent.$height
            DispatchQueue.main.async { binding.wrappedValue = target }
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

/// The composer's round send and stop buttons.
private struct RoundButton: View {
    let symbol: String
    let fill: Color
    var glyph: Color = .white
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

/// One transcript row, dispatched on its kind.
private struct EntryRow: View {
    @Environment(AppModel.self) private var model
    let entry: ChatEntry
    let session: SessionVM

    var body: some View {
        switch entry.kind {
        case .message(let body):
            MessageRow(body: body, at: entry.at, streaming: session.streamingID == entry.id, masked: session.masked[entry.id])
            // A turn that ended in an error leaves the way back right under it, instead of a prompt to retype.
            if body.role == .error, !session.running, entry.id == session.entries.last?.id,
               let prompt = session.promptHistory.last, !prompt.text.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        model.send(prompt.text, in: session)
                    } label: {
                        Label("Try Again", systemImage: "arrow.clockwise")
                    }
                    .help("Send the same prompt again (attachments aren't sent again — Edit and Resend brings them back)")
                    Button("Edit and Resend") {
                        // The pictures and files it carried come back as their lines (`ComposerLinks.recallText`).
                        let sent = session.entries.last { $0.message?.role == .user && $0.message?.text == prompt.text }
                        model.pendingComposerText = ComposerLinks.recallText(prompt.text,
                                                                             attachments: sent?.message?.attachments ?? [])
                    }
                        .help("Put the prompt back in the box to change it first")
                }
                .controlSize(.small)
                .padding(.leading, Theme.gutter)
            }
        case .tool(let activity):
            if activity.name == UseSkillTool.name {
                SkillCard(activity: activity)
            } else {
                ToolCard(activity: activity, session: session)
            }
        case .todos(let items):
            // With the plan panel open the plan is there; the transcript keeps just a line.
            if model.config.planPanelOpen {
                CollapsedTodoCard(items: items)
            } else {
                TodoCard(items: items)
            }
        case .compaction(let note):
            CompactionCard(note: note)
        }
    }
}

private struct MessageRow: View {
    let body_: MessageBody
    let at: Date
    /// True while this bubble is receiving streamed deltas (its markdown
    /// re-parses throttled rather than per delta).
    let streaming: Bool
    /// What the shield masked before this answer's request went out.
    let masked: ShieldReport?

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
                    if streaming {
                        // The bubble currently receiving deltas: throttled parse.
                        MarkdownView(source: body_.text, throttled: true)
                    } else {
                        MarkdownView(source: body_.text)
                    }
                    if let masked, let summary = masked.summary {
                        MaskedChip(summary: summary, categories: masked.categories)
                    }
                    if body_.role == .assistant, !streaming {
                        HStack(spacing: 8) {
                            ReplyFooter(at: at, stats: body_.stats)
                            ReadAloudButton(text: body_.text)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu {
                    if body_.role == .assistant, !streaming {
                        Button("Read Aloud") { SpeechReader.shared.speak(body_.text) }
                        Button("Copy Reply") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(body_.text, forType: .string)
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
            if let steer = body_.steer {
                Label(steer == .waiting ? "Sent while working — read at the agent's next step" : "Read by the agent",
                      systemImage: steer == .waiting ? "clock" : "checkmark")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .help(steer == .waiting
                          ? "The agent is in the middle of a step. It reads this before its next one; if it stops first, the message comes back to the box."
                          : "The agent read this mid-task, after the step it was on.")
            }
            MessageStamp(at: at)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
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
        case .notice: .primary
        case .error: Theme.errorTint
        default: .primary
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
                .font(.system(size: 10.5))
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
    let session: SessionVM
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard activity.output?.isEmpty == false else { return }
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                header
            }
            .buttonStyle(.plain)

            if !activity.images.isEmpty {
                ToolImageStrip(images: activity.images)
            }

            if expanded, let output = activity.output, !output.isEmpty {
                Divider().padding(.vertical, 6)
                // Both ways: a long result is read by scrolling down, not just the first twenty lines of it.
                ScrollView([.horizontal, .vertical]) {
                    Text(output)
                        .font(Theme.mono(11))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
                .padding(.bottom, 2)
            }
        }
        .padding(8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.corner)
                .strokeBorder(activity.isOk == false ? Theme.errorTint.opacity(0.4) : Theme.hairline, lineWidth: 1)
        )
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
                .font(.system(size: 11))
                .foregroundStyle(tint)
                .frame(width: 14)
            Text(Theme.toolLabel(activity.name))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(activity.preview)
                .font(Theme.mono(11))
                .lineLimit(1)
                // Head-truncate: the tail of a path or command is the part
                // that identifies it.
                .truncationMode(.head)
            Spacer(minLength: 4)
            if activity.isFinished {
                if let summary = activity.summary, !summary.isEmpty {
                    Text(summary)
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 180, alignment: .trailing)
                }
                if activity.output?.isEmpty == false {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
            } else {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
        }
        .contentShape(Rectangle())
    }

    private var tint: Color {
        guard let ok = activity.isOk else { return .secondary }
        return ok ? Theme.successTint : Theme.errorTint
    }

    private var isFilePath: Bool {
        ["read_file", "write_file", "edit"].contains(activity.name)
    }

    private var resolvedURL: URL? {
        guard isFilePath, !activity.preview.isEmpty else { return nil }
        if activity.preview.hasPrefix("/") { return URL(fileURLWithPath: activity.preview) }
        guard let root = session.workspaceURL else { return nil }
        return root.appendingPathComponent(activity.preview)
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
                        .font(.system(size: 11))
                        .foregroundStyle(activity.isOk == false ? Theme.errorTint : Color.accentColor)
                        .frame(width: 14)
                    (Text("Using the ") + Text(activity.preview).fontWeight(.semibold) + Text(" skill"))
                        .font(.system(size: 12))
                    Spacer(minLength: 4)
                    if !activity.isFinished {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else if activity.isOk == false, let summary = activity.summary {
                        Text(summary).font(Theme.metaFont).foregroundStyle(Theme.errorTint).lineLimit(1)
                    } else if activity.output?.isEmpty == false {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded, let output = activity.output, !output.isEmpty {
                Divider().padding(.vertical, 6)
                ScrollView {
                    Text(output)
                        .font(Theme.mono(11))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
        .padding(.leading, Theme.gutter)
    }
}

/// The agent's task list.
private struct TodoCard: View {
    let items: [TodoItem]

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "checklist").font(.system(size: 11))
                    Text("Plan")
                        .font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text("\(items.filter { $0.status == .completed }.count)/\(items.count)")
                        .font(Theme.metaFont)
                        .monospacedDigit()
                }
                .foregroundStyle(.secondary)

                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: item.status.icon)
                            .font(.system(size: 10))
                            .foregroundStyle(item.status.tint)
                        Text(item.content)
                            .font(.callout)
                            .strikethrough(item.status == .completed, color: .secondary)
                            .foregroundStyle(item.status == .completed ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.leading, Theme.gutter)
    }
}

/// The plan as one line while the plan panel shows it in full: "Plan updated — 3 of 7 done · Show".
private struct CollapsedTodoCard: View {
    let items: [TodoItem]
    @State private var expanded = false

    var body: some View {
        if expanded {
            VStack(alignment: .leading, spacing: 4) {
                TodoCard(items: items)
                Button("Hide") { expanded = false }
                    .buttonStyle(.plain).font(Theme.metaFont).foregroundStyle(.tint)
                    .padding(.leading, Theme.gutter)
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "checklist").font(.system(size: 11))
                Text("Plan updated — \(items.filter { $0.status == .completed }.count) of \(items.count) done")
                    .font(Theme.metaFont)
                Text("·").font(Theme.metaFont)
                Button("Show") { expanded = true }
                    .buttonStyle(.plain).font(Theme.metaFont).foregroundStyle(.tint)
            }
            .foregroundStyle(.secondary)
            .padding(.leading, Theme.gutter)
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
                        .font(Theme.mono(11))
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
struct PhaseCard: View {
    let state: TurnPhaseState
    /// Whether the turn is still running. A turn that was stopped, or that failed, leaves its card in whatever
    /// phase it had reached: it then says so, instead of "Executing" with a spinner and a runtime that counts on.
    var live = true
    /// Keeps the runtime ticking and the badge animating.
    @State private var tick = Date()
    @State private var pulse = false
    @State private var showSteps = false
    @State private var showDraft = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The phase strip: done phases tick, the live one animates.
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
                    Text("Ended early").font(Theme.mono(10)).foregroundStyle(.secondary)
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
                    .font(.system(size: 11))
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
        .task(id: "\(state.phase)-\(live)") {
            // One timer per phase: the runtime line and the pulsing badge. Nothing ticks once the turn is over.
            while !Task.isCancelled, live, state.phase != .results {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                tick = Date()
                pulse.toggle()
            }
        }
    }

    /// The turn is over without having reached its results.
    private var ended: Bool { !live && state.phase != .results }

    // MARK: Pieces

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(.tertiary)
    }

    private func phaseChip(_ phase: TurnPhaseState.Phase) -> some View {
        let isLive = phase == state.phase && !ended
        let isDone = state.phase == .results ||
            (state.phase == .validation && phase == .planning) ||
            (state.phase == .validation && phase == .execution && false) ||
            (state.phase == .results && phase != .results)
        return HStack(spacing: 4) {
            if isLive, state.phase != .planning {
                Circle()
                    .fill(Theme.successTint)
                    .frame(width: 7, height: 7)
                    .scaleEffect(pulse ? 1.2 : 0.9)
                    .animation(.easeInOut(duration: 0.6), value: pulse)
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

    private var runtime: some View {
        Group {
            if let start = state.startedAt {
                let elapsed = Int(Date().timeIntervalSince(start))
                Text("runtime \(elapsed / 60)m\(elapsed % 60 < 10 ? "0" : "")\(elapsed % 60)s")
                    .font(Theme.mono(10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var outline: Color {
        switch state.phase {
        case .planning: Color.accentColor.opacity(0.35)
        case .execution, .validation: Theme.successTint.opacity(0.4)
        case .results: Theme.successTint.opacity(0.55)
        }
    }

    // MARK: Planning

    private var planningBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Drafting the plan")
                    .font(.system(size: 11, weight: .semibold))
                ProgressView().controlSize(.small).scaleEffect(0.6)
                if let kind = state.taskKind {
                    Text(kind.label).font(Theme.metaFont).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if state.draft.isEmpty {
                Text("Reading the ask…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 8)
            } else {
                // The live draft: the plan being written right now.
                Text(state.draft)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(showDraft ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
                Button(showDraft ? "Show less" : "Show the draft") { showDraft.toggle() }
                    .buttonStyle(.plain)
                    .font(Theme.metaFont)
                    .foregroundStyle(.tint)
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
                // The green, semi-animated working badge. Pulsed by the 1s
                // tick below — deliberately NOT a .repeatForever animation,
                // which re-arms on every tick and makes the icon bounce clean
                // out of its row (the "bouncing hammer" bug).
                Image(systemName: "hammer.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.successTint)
                    .opacity(pulse ? 1 : 0.55)
                    .animation(.easeInOut(duration: 0.9), value: pulse)
                Text("Executing")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.successTint)
                if let eta = state.etaSeconds {
                    Text("· est. \(TurnPhaseState.phrase(eta))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button(showSteps ? "Hide what it's doing" : "What it's doing") { showSteps.toggle() }
                    .buttonStyle(.plain)
                    .font(Theme.metaFont)
                    .foregroundStyle(.tint)
            }
            if let failure = state.lastValidationFailure, state.loopbacks > 0 {
                Text("Validation sent it back (\(state.loopbacks)\(state.loopbackCap.map { " of \($0)" } ?? "") retries): \(failure)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.noticeTint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showSteps {
                // Timestamped steps, newest last — what drilling into the badge shows.
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(state.steps.suffix(40).enumerated().reversed()), id: \.offset) { _, step in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(step.at, style: .time)
                                .font(Theme.mono(9.5))
                                .foregroundStyle(.tertiary)
                            Text(step.text)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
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
                .font(.system(size: 11))
                .foregroundStyle(Theme.successTint)
            Text("Validating the work against the plan…")
                .font(.system(size: 11, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    // MARK: Results

    private var resultsBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.successTint)
                Text("Completed with results")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.successTint)
                Spacer()
                if let finished = state.finishedAt {
                    Text(finished, style: .time)
                        .font(Theme.mono(10))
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
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(item.title)
                                    .font(.system(size: 11, weight: .medium))
                                Text(item.at, style: .time)
                                    .font(Theme.mono(9.5))
                                    .foregroundStyle(.tertiary)
                            }
                            if !item.detail.isEmpty {
                                Text(item.detail)
                                    .font(.system(size: 10.5))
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

/// One quiet line under a finished turn: how many prompts this chat has taken, and the way into their history
/// (sorted by time, copyable, with the files and screenshots each one carried). The list itself lives in the
/// Prompt History window — a long chat's prompts don't belong at the bottom of its transcript.
struct PromptHistoryView: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        Button {
            model.openPromptHistory(chatID: session.id)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "clock.arrow.circlepath")
                Text("\(session.promptHistory.count) prompts in this chat")
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("This chat's prompts: sort by time, copy them out, reopen what you attached (⇧⌘H)")
    }
}

/// Files this session's tools touched.
private struct ProducedFilesRow: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Files changed")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            FlowLayout(spacing: 6) {
                ForEach(session.changedFiles, id: \.url) { change in
                    Button {
                        model.mode = .code
                        model.code.reveal(change.url)
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(change.kind.tint).frame(width: 6, height: 6)
                            Text(name(change.url))
                                .font(Theme.mono(11))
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
        .padding(.leading, Theme.gutter)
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
        let limit = transport.contextLimit()
        let used = transport.contextUsed(for: session.id, draft: draft)
        let fraction = limit > 0 ? Double(used) / Double(limit) : 0
        let color = tint(Self.level(fraction))
        let percent = Self.percent(used: used, limit: limit)
        return HStack(spacing: 5) {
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
                .foregroundStyle(Self.level(fraction) == .roomy ? Color.secondary : color)
            if !compact {
                Text("\(Self.short(used)) / \(Self.short(limit))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .help(helpText(used: used, limit: limit, percent: percent, transport: transport))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context window")
        .accessibilityValue("\(percent) used, \(used.formatted()) of \(limit.formatted()) tokens")
        // A model change (or the first look) asks the server what window it serves; the meter follows the answer.
        .task(id: transport.activeModelID ?? "") { transport.ensureContextProbe() }
    }

    private func helpText(used: Int, limit: Int, percent: String, transport: AppTransport) -> String {
        let name = transport.activeModelID ?? "this model"
        let left = max(limit - used, 0)
        return "Context window for \(name): \(used.formatted()) of \(limit.formatted()) tokens in use (\(percent)), "
            + "\(left.formatted()) left. Where the window size comes from: \(transport.contextSource()). "
            + "Amber from 70%, red from 90%; the conversation is compacted automatically at "
            + "\(Int(Compaction.triggerFraction * 100))%. Type /compact to free space now, /context for the figures."
    }

    private func tint(_ level: Level) -> Color {
        switch level {
        case .full: Theme.errorTint
        case .filling: Theme.noticeTint
        case .roomy: Theme.accent
        }
    }
}

/// Shown while the agent is busy: what it's doing, and — for reasoning
/// models — a live tail of its thinking. The icon is steady (a bouncing
/// "working" icon reads as motion the user didn't ask for); the countdown
/// refreshes once a second only while a retry is pending.
private struct ThinkingRow: View {
    let session: SessionVM
    @State private var now = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: session.reasoning.isEmpty ? "sparkle" : "brain")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(headline)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            if !session.reasoning.isEmpty {
                Text(tail)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .padding(.leading, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task {
            // One wake per second, only to keep the retry countdown honest.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                now = Date()
            }
        }
    }

    private var headline: String {
        if session.stopping { return "Stopping…" }
        if let retry = session.retry {
            let wait = Int(retry.nextAttempt.timeIntervalSince(now).rounded(.up))
            let when = wait > 0 ? "retrying in \(wait)s" : "retrying now"
            return "Model unavailable (\(retry.reason)) — \(when) · attempt \(retry.attempt + 1). Stop to give up."
        }
        if let activity = session.activity { return activity }
        if !session.reasoning.isEmpty, let start = session.reasoningStarted {
            return "Thinking… \(Int(now.timeIntervalSince(start)))s"
        }
        return "Working…"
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
        HStack(spacing: 8) {
            Image(systemName: "target")
                .foregroundStyle(Color.accentColor)
            Text("Goal · round \(goal.round)")
                .font(.system(size: 11, weight: .semibold))
            Text(goal.text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Text("⌘. to stop")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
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
                        Text(info.usage).font(Theme.mono(11))
                        Text(info.summary).font(.system(size: 11)).foregroundStyle(.secondary)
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
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

/// Per-chat thinking level, next to the permission preset.
private struct ThinkingMenu: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        let fallback = model.config.activeProvider?.thinking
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
private struct GateCard: View {
    @Environment(AppModel.self) private var model
    let gate: GateVM
    let session: SessionVM

    var body: some View {
        Card(fill: Theme.noticeTint.opacity(0.12)) {
            VStack(alignment: .leading, spacing: 8) {
                Label("The agent needs permission", systemImage: "exclamationmark.shield.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.noticeTint)
                Text(gate.detail)
                    .font(Theme.mono(11))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(Theme.toolLabel(gate.name))
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                    Spacer()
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
            }
        }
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
                    Text(model.config.activeProvider.map { "Running on \($0.displayName)" }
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
            skills = model.transport.skills(for: session)
                .filter { !$0.shadowed && !disabled.contains($0.id) && $0.kind == .skill && $0.origin != .builtin }
        }
    }
}

/// Wraps chips onto as many lines as they need.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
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

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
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
        let current = model.transport.activeModelID ?? model.config.activeProvider?.model ?? "No model"
        let displayed = GuardianLocalModel.modelName(from: current)
        let limit = model.transport.contextLimit()
        ModelPickerButton {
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

/// Live progress while a box switches models, above the composer.
private struct SparkSwapBanner: View {
    @Environment(AppModel.self) private var model
    @State private var tick = Date()

    var body: some View {
        let lines = model.spark.progressLines
        if !lines.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                Spacer()
                Text(tick, style: .time).hidden()   // keeps the timer line redrawing
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Theme.noticeTint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    tick = Date()
                }
            }
        }
    }
}
