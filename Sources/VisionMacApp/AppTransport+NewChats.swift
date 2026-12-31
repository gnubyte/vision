import Foundation
import VisionHarnessCore

// MARK: - New chats nobody used
//
// New Chat makes a chat before anything is said in it. One the user leaves without doing anything in it goes again,
// however they leave it — another chat, another mode, another project, New Chat itself — and so do the ones an earlier
// run left behind, at the next launch. What was typed in it isn't lost: it waits in the prompt box of the next new chat
// of the same mode and project (PromptBox.swift).
//
// Only the chat being left is ever looked at, and at launch the ones that are there by then. A chat made in the
// background (a queue task, an automation, the menu bar, Siri) is never on its way out before its first turn begins.

/// What makes a chat one to keep. A chat with none of these is a new chat nobody used. Unsent text is not on the list:
/// it is kept without the chat.
enum ChatUse: String, CaseIterable, Sendable {
    /// Something in its timeline, on screen or on disk — or a file that can't be read, so nobody can tell.
    case timeline
    /// A turn running, a question waiting for the user, or an answer on its way.
    case working
    /// A goal, running or unfinished.
    case goal
    /// A message sent and not read yet, or on its way back to the box.
    case message
    /// A queue task that ran here, or works in this chat's folder.
    case task
    case automation
    /// Subagents and background agents.
    case agents
    /// A picture of finished work, offered or being taken.
    case picture
    /// A worktree, one being made, or the choice to do without.
    case worktree
    /// A Guardian person's thread.
    case person
    /// A name it was given.
    case name
    /// Folders added to it.
    case folders
    /// Something set for this chat alone: thinking, skills, git sync.
    case settings
    /// Files in the chat's own folder.
    case files
}

extension AppTransport {
    /// A new chat nobody has used: nothing in it, nothing done in it, nothing set for it.
    func isUnused(_ vm: SessionVM) -> Bool { use(of: vm) == nil }

    /// The first thing that makes `vm` one to keep, or nil for a new chat nobody used. The disk is asked last, and only
    /// about a chat that looks new otherwise: one from an earlier launch shows no timeline until it has been read.
    func use(of vm: SessionVM) -> ChatUse? {
        if let use = useInMemory(of: vm) { return use }
        if log.storedRows(vm.id) != .empty { return .timeline }
        if vm.isPlain, Self.holdsFiles(ownFolder(of: vm.id)) { return .files }
        return nil
    }

    /// The part of `use(of:)` that needs no disk.
    private func useInMemory(of vm: SessionVM) -> ChatUse? {
        let id = vm.id
        if !vm.entries.isEmpty || vm.streamingID != nil { return .timeline }
        if vm.running || vm.stopping || runTasks[id] != nil || !vm.pendingGates.isEmpty { return .working }
        if awaitedAnswers[id] != nil { return .working }
        if vm.goal != nil || vm.lastGoal != nil || vm.goalCheckpoint != nil { return .goal }
        if vm.returnedDraft != nil || returningToBox.contains(id) { return .message }
        if let inbox = steeringInboxes[id], !inbox.waitingMessages.isEmpty { return .message }
        if queueSessions[id] != nil { return .task }
        let folder = ownFolder(of: id).path
        if queue.tasks.contains(where: { $0.sessionID == id || $0.workFolder == folder }) { return .task }
        if automationSessionIDs.contains(id) { return .automation }
        if !vm.agentRuns.isEmpty || !vm.backgroundJobs.isEmpty { return .agents }
        if vm.screenshotOffer != nil || shotRuns[id] != nil { return .picture }
        if vm.worktree != nil || vm.worktreeSetup != nil || vm.worktreeOptOut { return .worktree }
        if vm.person != nil || vm.guardianChatID != nil { return .person }
        if !Self.isPlaceholder(title: vm.title, source: vm.titleSource, isAgent: vm.isAgent) { return .name }
        if !vm.additionalFolders.isEmpty { return .folders }
        if vm.thinking != nil || gitSyncDeclined.contains(id) { return .settings }
        if let skills = config.sessionSkills[id], skills != SessionSkillSelection() { return .settings }
        return nil
    }

    /// Whether a title is still the one New Chat gave: a name the user typed, even "New chat", is theirs. (A chat
    /// stored before where its title came from was kept has no `source`.)
    nonisolated static func isPlaceholder(title: String, source: TitleSource?, isAgent: Bool) -> Bool {
        guard source == nil || source == .auto else { return false }
        return ChatNaming.inferredSource(title: title, firstPrompt: nil, isAgent: isAgent, hasPerson: false) == .auto
    }

    /// Whether a chat's own folder has anything in it: the user may have put a file there. A folder that can't be
    /// listed counts as having some.
    nonisolated static func holdsFiles(_ folder: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return false }
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return true }
        return names.contains { $0 != ".DS_Store" }
    }

    private func ownFolder(of id: String) -> URL {
        ChatPrompt.scratchFolder(chatID: id, appSupport: skillLocations.appSupport)
    }

    // MARK: Answers on their way

    /// Something was asked in `vm` that will answer there without being a run of the chat's own (`/swap` asking the
    /// servers, a chat going out to Guardian). Until `answerCame` the chat isn't an unused one that may go.
    func awaitAnswer(in vm: SessionVM) { awaitedAnswers[vm.id, default: 0] += 1 }

    func answerCame(in vm: SessionVM) {
        guard let count = awaitedAnswers[vm.id] else { return }     // Deleted meanwhile.
        awaitedAnswers[vm.id] = count > 1 ? count - 1 : nil
        // The user has left it already, and nothing was said in it after all.
        if vm.id != selectedID { letGoIfUnused(vm.id) }
    }

    // MARK: Starting one

    /// An Agent-mode session. Its working directory is nil unless the caller explicitly chose one; the engine gives a
    /// folderless session its own per-chat scratch folder on first use, just as it does for an ordinary plain chat.
    /// Mark it as an Agent before selecting it so selection-driven mode changes can never treat it as a Chat/Code chat.
    @discardableResult
    func newAgentSession(cwd: String? = nil, select: Bool = true) -> SessionVM {
        let vm = newSession(cwd: cwd, select: false)
        vm.isAgent = true
        setBucket(.chat, of: vm)
        log.updateMeta(vm.id) { $0.kind = "agent" }
        if select { selectedID = vm.id }
        return vm
    }

    /// The new chat for New Chat: the one on screen when it is a new one here already (pressing it twice makes one
    /// chat), otherwise a fresh one, selected. `emptyBox` makes a fresh one with nothing in its prompt box.
    func openNewChat(cwd: String?, bucket: SessionVM.HistoryBucket, emptyBox: Bool = false) -> SessionVM {
        // (The folder itself, not the box: a chat in a worktree shares its box with the repository's.)
        if !emptyBox, let open = selected, !open.isAgent, open.historyBucket == bucket,
           NewChatBox.folder(open.cwd) == NewChatBox.folder(cwd), isUnused(open) { return open }
        let vm = newSession(cwd: cwd)
        setBucket(bucket, of: vm)
        if emptyBox { startWithEmptyBox(vm) }
        return vm
    }

    // MARK: Letting them go

    /// The user went to a screen without a chat (Automations): a new one nobody used goes, and until one is opened
    /// again nothing is, whatever the queue does meanwhile. So the way back is to a new chat, with what was typed.
    func leaveNothingOpen() {
        selectedID = nil
        nothingOpenOnPurpose = true
    }

    /// The user moved on from this chat: when it was a new one nobody used, it goes. Returns whether it went.
    @discardableResult
    func letGoIfUnused(_ id: String) -> Bool {
        guard letsUnusedChatsGo, let vm = sessions.first(where: { $0.id == id }), isUnused(vm) else { return false }
        removeUnused([vm])
        return true
    }

    /// At launch: the new chats earlier runs left behind and nobody used go, all but the one on screen. Their files are
    /// looked at off the main thread, and they leave the list in one change. The task ends when they have gone; nil when
    /// there is nothing to look at.
    @discardableResult
    func removeLeftoverNewChats() -> Task<Void, Never>? {
        guard letsUnusedChatsGo else { return nil }
        let candidates = sessions.filter { $0.id != selectedID && useInMemory(of: $0) == nil }
        guard !candidates.isEmpty else { return nil }
        let looks = candidates.map { vm in
            LeftoverLook(id: vm.id, file: log.storedURL(vm.id), folder: vm.isPlain ? ownFolder(of: vm.id) : nil)
        }
        let goals = goalCheckpoints
        return Task { [weak self] in
            let empty = await Task.detached(priority: .utility) {
                Set(looks.filter { $0.isEmpty(goals: goals) }.map { $0.id })
            }.value
            guard let self, !empty.isEmpty else { return }
            // Used, opened or written to while their files were looked at: those stay.
            let gone = self.sessions.filter { vm in
                empty.contains(vm.id) && vm.id != self.selectedID && self.useInMemory(of: vm) == nil
                    && (self.log.itemsInMemory(vm.id) ?? []).isEmpty
            }
            // The chat on screen opens its box first, if its composer hasn't come up yet: then what these held is set
            // beside it, rather than turning up in the middle of what the user was writing.
            if let open = self.selected { self.boxKey(for: open) }
            self.removeUnused(gone)
        }
    }

    /// Take these new chats out: `deleteSession` for chats with nothing in them, so there is nothing to stop, nothing
    /// to ask and nothing to pick to show next (the user is already elsewhere).
    private func removeUnused(_ chats: [SessionVM]) {
        guard !chats.isEmpty else { return }
        // What was typed in them waits for the next new chat of the same mode and project.
        let onScreen = selectedID.flatMap { boxesInUse[$0] }
        for (key, group) in Dictionary(grouping: chats, by: { NewChatBox.key(for: $0) }) {
            let boxes = group.map { boxesInUse[$0.id] ?? $0.id }
            gatherBoxes(boxes, into: key == onScreen ? NewChatBox.beside(key) : key)
            writeBox(key)
            // A composer still showing one of them puts its last words there too.
            for vm in group {
                if let inUse = boxesInUse[vm.id], inUse != vm.id { boxesInUse[vm.id] = key }
            }
        }
        for vm in chats {
            // (Empty: a folder with files in it keeps its chat.)
            if vm.isPlain { try? FileManager.default.removeItem(at: ownFolder(of: vm.id)) }
            forgetSessionState(vm.id)
            if config.sessionSkills[vm.id] != nil { config.sessionSkills[vm.id] = nil }
            log.delete(vm.id)
        }
        removeFromList(Set(chats.map { $0.id }))
    }
}

/// What the launch looks at on disk to tell whether a chat was ever used.
private struct LeftoverLook: Sendable {
    let id: String
    let file: URL
    /// The chat's own folder, for one without a project.
    let folder: URL?

    func isEmpty(goals: GoalCheckpointStore) -> Bool {
        guard ConversationLog.storedRows(at: file) == .empty, goals.load(id) == nil else { return false }
        return folder.map { !AppTransport.holdsFiles($0) } ?? true
    }
}
