import Foundation
import VisionHarnessCore

// MARK: - What waits unsent in the prompt box
//
// Each chat keeps what was typed in its box and not sent. A new chat nobody has used doesn't: it goes when the user
// leaves it (AppTransport+NewChats.swift), so its text belongs to where they were typing instead — the mode and the
// project — and is there again in the next new chat there. The first thing done in the chat makes the text the chat's.
//
// The words are on disk a moment after typing stops (`AppTransport.saveDraft`), with pictures, files and folders as
// lines that name them by path. While the app runs the cards themselves are kept here, so they come back as cards.

/// What waits unsent in a prompt box: the words, and the pictures, files and folders above them.
struct PromptBox: Sendable {
    var text = ""
    var attachments: [MessageAttachment] = []
    /// Folders that join the chat with the next message, by path.
    var folders: [String] = []
    /// Files the message will name, by path.
    var fileLinks: [String] = []

    var hasCards: Bool { !attachments.isEmpty || !folders.isEmpty || !fileLinks.isEmpty }
    var isEmpty: Bool { text.isEmpty && !hasCards }

    /// Several boxes in one: their words in the order given with a blank line between, the same words once, and every
    /// card once.
    static func joined(_ boxes: [PromptBox]) -> PromptBox {
        var out = PromptBox()
        var words: [String] = []
        for box in boxes {
            let text = box.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, !words.contains(text) {
                words.append(text)
                // A single text stays exactly as it was typed.
                out.text = words.count == 1 ? box.text : words.joined(separator: "\n\n")
            }
            for item in box.attachments where !out.attachments.contains(item) { out.attachments.append(item) }
            for folder in box.folders where !out.folders.contains(folder) { out.folders.append(folder) }
            for file in box.fileLinks where !out.fileLinks.contains(file) { out.fileLinks.append(file) }
        }
        return out
    }
}

/// Which box something still being read goes into once it is there (a large picture takes a second, and another chat
/// may be on screen by then).
struct BoxPlace: Equatable, Sendable {
    let chatID: String
    /// The box the chat shared as a new one nobody had used, for when it has gone by then; nil for any other chat.
    let newChats: String?
}

/// A box as `AppTransport` holds it.
struct HeldBox {
    var box = PromptBox()
    /// Where its pictures and files are kept on disk, by `trayID`: the saved text names them there, so a relaunch
    /// brings them back as lines.
    var kept: [String: String] = [:]
    /// The ones being kept right now.
    var keeping: Set<String> = []
    /// Changed since it was last written.
    var unsaved = false

    /// Its cards as links, as far as they are on disk.
    var links: [ComposerLink] {
        let pictures = box.attachments.compactMap { item -> ComposerLink? in
            guard let path = kept[item.trayID] else { return nil }
            return item.kind == .image ? .image(path) : .file(path)
        }
        return box.folders.map(ComposerLink.folder) + box.fileLinks.map(ComposerLink.file) + pictures
    }

    /// The text as it is saved: the cards written out as their lines. Without cards it is exactly what was typed
    /// (`compose` trims the end, which would eat a newline still being typed).
    var forDisk: String {
        let links = links
        return links.isEmpty ? box.text : ComposerLinks.compose(box.text, links: links)
    }
}

/// The box the new chats of one mode and project share: what was typed in one that went is there in the next, and never
/// in another project's or another mode's.
enum NewChatBox {
    /// The key it is kept under, beside the chats' own (which are their ids). The project is its folder's path, hashed
    /// (the key is a file's name); two folders with the same name in different places stay apart.
    static func key(isAgent: Bool, inCode: Bool, project: String?) -> String {
        let mode = isAgent ? "agent" : (inCode ? "code" : "chat")
        guard let project, !project.isEmpty, let path = folder(home(of: project)) else {
            // Keep the folderless Agent key stable so drafts written by earlier versions still open.
            return isAgent ? "new.agent" : "new.\(mode).none"
        }
        // An explicitly foldered Agent thread shares neither the folderless Agent box nor Chat/Code's box for that
        // folder. Used chats always have their own box; this separates only drafts of new, unused threads.
        return "new.\(mode).\(ChatBlobs.ref(for: path).prefix(16))"
    }

    @MainActor
    static func key(for vm: SessionVM) -> String {
        key(isAgent: vm.isAgent, inCode: vm.historyBucket == .code, project: vm.projectPath)
    }

    /// The project a new chat in `folder` is about: for a worktree the app made, its repository. The worktree is removed
    /// when its chat is finished, and text kept under it would be out of reach then.
    private static func home(of folder: String) -> String {
        guard let repo = GitWorktrees.repository(ofWorktree: URL(fileURLWithPath: folder)),
              FileManager.default.fileExists(atPath: repo.path) else { return folder }
        return repo.path
    }

    /// A project's folder as one path, however it was opened (through a link to it, with a slash at the end); nil
    /// without a project.
    static func folder(_ project: String?) -> String? {
        guard let project, !project.isEmpty else { return nil }
        return URL(fileURLWithPath: project).resolvingSymlinksInPath().path
    }

    /// Where older text waits that turned up while the box itself was on screen (the clean-up at launch): what is on
    /// screen would write over it. The next new chat there brings the two together.
    static func beside(_ key: String) -> String { key + ".more" }
}

extension AppTransport {
    // MARK: For the composer

    /// What waits in `vm`'s box, now that its composer is on screen.
    func openBox(for vm: SessionVM) -> PromptBox {
        composers[vm.id, default: 0] += 1
        return contents(ofBox: boxKey(for: vm))
    }

    /// Give a new chat a box of its own from the start, so it opens empty: what is said to voice input isn't sent along
    /// with something left unsent before. (That waits for the next new chat; so does this one's, if it isn't used.)
    func startWithEmptyBox(_ vm: SessionVM) {
        boxesInUse[vm.id] = vm.id
    }

    /// What the box holds changed (a keystroke, a card). In memory at once; `saveBox` puts it on disk.
    func keepBox(_ box: PromptBox, for chatID: String) {
        let key: String
        if let inUse = boxesInUse[chatID] {
            key = inUse
        } else if let vm = sessions.first(where: { $0.id == chatID }) {
            key = boxKey(for: vm)
        } else {
            return      // Deleted or archived with the box it had.
        }
        hold(box, under: key)
    }

    /// Put what the chat's box holds on disk now.
    func saveBox(for chatID: String) {
        if let vm = sessions.first(where: { $0.id == chatID }) {
            writeBox(boxKey(for: vm))
        } else if let key = boxesInUse[chatID] {
            // A new chat that went: its text waits for the next one.
            writeBox(key)
        }
    }

    /// The composer moved on to another chat, or went. A chat that stays keeps its place: the same chat may be on screen
    /// in another view already (code mode changing its layout), whose Send has to clear the right box.
    func closeBox(for chatID: String) {
        saveBox(for: chatID)
        let showing = composers[chatID] ?? 0
        composers[chatID] = showing > 1 ? showing - 1 : nil
        if let vm = sessions.first(where: { $0.id == chatID }) {
            // (Handed back in the very moment this composer went, so it wasn't taken.)
            if composers[chatID] == nil { boxReturned(vm) }
        } else {
            boxesInUse[chatID] = nil
        }
    }

    /// The box was sent, or cleared: nothing waits any more, here or on disk.
    func clearBox(for chatID: String) {
        if let key = boxesInUse[chatID], key != chatID { dropBox(key) }
        dropBox(chatID)
    }

    /// Put every box on disk (the app is quitting).
    func saveBoxes() {
        for vm in sessions { boxReturned(vm) }
        for chatID in Array(boxesInUse.keys) { saveBox(for: chatID) }
        for key in Array(heldBoxes.keys) { writeBox(key) }
    }

    // MARK: Handed back

    /// Give a message that never reached the model back to `vm`'s box. In the open chat its composer takes it, ahead of
    /// what is typed there. For any other chat it goes into the box here, and on disk: nothing else still holds it, and
    /// the chat says it is back.
    func handBack(_ text: String, to vm: SessionVM) {
        guard !text.isEmpty else { return }
        // (After one that is still waiting to be taken.)
        vm.returnedDraft = vm.returnedDraft.map { $0 + "\n\n" + text } ?? text
        if vm.id != selectedID, composers[vm.id] == nil { boxReturned(vm) }
    }

    /// Put what was handed back to `vm`, and no composer took, into its box, ahead of what waits there.
    func boxReturned(_ vm: SessionVM) {
        guard let text = vm.returnedDraft, sessions.contains(where: { $0 === vm }) else { return }
        // (Asked before it is taken: a chat with a message handed back has a box of its own.)
        let key = boxKey(for: vm)
        vm.returnedDraft = nil
        guard !text.isEmpty else { return }
        var box = contents(ofBox: key)
        box.text = box.text.isEmpty ? text : text + "\n\n" + box.text
        hold(box, under: key)
        writeBox(key)
    }

    // MARK: Put in a moment later

    /// The box of `chatID` as it is now, for something that is still being read for it.
    func place(of chatID: String) -> BoxPlace? {
        guard let vm = sessions.first(where: { $0.id == chatID }) else { return nil }
        return BoxPlace(chatID: chatID, newChats: isUnused(vm) ? NewChatBox.key(for: vm) : nil)
    }

    /// Whether the box a composer shows for `chatID` is the one at `place`: that chat's, or, when that was a new chat
    /// that has gone, the next new chat's there.
    func shows(_ place: BoxPlace, in chatID: String?) -> Bool {
        guard let chatID else { return false }
        if chatID == place.chatID { return true }
        guard let key = boxKey(at: place) else { return false }
        return boxesInUse[chatID] == key
    }

    /// Put pictures, files or folders into a box no composer shows.
    func add(_ cards: PromptBox, to place: BoxPlace) {
        guard let key = boxKey(at: place) else { return }
        hold(PromptBox.joined([contents(ofBox: key), cards]), under: key)
        writeBox(key)
    }

    /// Where the box at `place` is kept by now; nil when its chat was deleted or archived.
    private func boxKey(at place: BoxPlace) -> String? {
        if let vm = sessions.first(where: { $0.id == place.chatID }) { return boxKey(for: vm) }
        return place.newChats
    }

    // MARK: Where a box is kept

    /// Where `vm`'s unsent text is kept: with the chat, or — while nobody has used it — in the box new chats of its
    /// mode and project share. Asked again whenever the box is saved, since using the chat moves the text to it.
    @discardableResult
    func boxKey(for vm: SessionVM) -> String {
        let before = boxesInUse[vm.id]
        // A chat with a box of its own keeps it, even when what was done in the chat came to nothing.
        if before == vm.id { return vm.id }
        let key = isUnused(vm) ? NewChatBox.key(for: vm) : vm.id
        if before != key {
            // (Opened as a new chat: text an earlier version kept with the chat itself comes to the shared box, and so
            // does what the clean-up at launch set beside it.)
            var from = [before ?? vm.id]
            if key != vm.id { from.append(NewChatBox.beside(key)) }
            gatherBoxes(from, into: key)
            boxesInUse[vm.id] = key
        }
        return key
    }

    /// What is waiting under `key`: as it is in memory, or as the disk has it.
    func contents(ofBox key: String) -> PromptBox {
        guard let held = heldBoxes[key] else { return PromptBox(text: savedDraft(key)) }
        if held.unsaved { return held.box }
        var box = held.box
        // The cards are still here, so their lines come off the saved text.
        box.text = ComposerLinks.restore(savedDraft(key), chips: held.links)
        return box
    }

    /// Take `box` as what waits under `key`. In memory at once; `writeBox` puts it on disk.
    private func hold(_ box: PromptBox, under key: String) {
        var held = heldBoxes[key] ?? HeldBox()
        held.box = box
        held.unsaved = true
        heldBoxes[key] = held
        keepFiles(ofBox: key)
    }

    func writeBox(_ key: String) {
        guard var held = heldBoxes[key], held.unsaved else { return }
        saveDraft(key, held.forDisk)
        held.unsaved = false
        // Words alone are read back from disk; cards stay.
        heldBoxes[key] = held.box.hasCards ? held : nil
    }

    /// Forget what waits under `key`, on disk too.
    func dropBox(_ key: String) {
        heldBoxes[key] = nil
        clearDraft(key)
    }

    /// The chat left the sidebar: nothing of its box stays in memory. A box it shared with other new chats is theirs
    /// too, and stays.
    func forgetBox(_ chatID: String) {
        heldBoxes[chatID] = nil
        if boxesInUse[chatID] == chatID { boxesInUse[chatID] = nil }
    }

    /// Move what waits in the boxes `keys` into `target`. When more than one of them (or `target` itself) holds
    /// something, all of it is kept, the newest words first.
    func gatherBoxes(_ keys: [String], into target: String) {
        var found: [(key: String, box: PromptBox, date: Date)] = []
        var kept: [String: String] = [:]
        for key in keys where key != target {
            let waiting = contents(ofBox: key)
            guard !waiting.isEmpty else { continue }
            // (What was set beside the box is older than anything in it, whenever it was written there.)
            let date = key == NewChatBox.beside(target) ? Date.distantPast : unsentDate(key)
            found.append((key: key, box: waiting, date: date))
            for (id, path) in heldBoxes[key]?.kept ?? [:] { kept[id] = path }
        }
        guard !found.isEmpty else { return }
        let there = contents(ofBox: target)
        if !there.isEmpty { found.append((key: target, box: there, date: unsentDate(target))) }
        for item in found where item.key != target { dropBox(item.key) }
        found.sort { $0.date > $1.date }
        var held = heldBoxes[target] ?? HeldBox()
        held.box = PromptBox.joined(found.map { $0.box })
        for (id, path) in kept { held.kept[id] = path }
        held.unsaved = true
        heldBoxes[target] = held
        keepFiles(ofBox: target)
        writeBox(target)
    }

    /// Keep the box's pictures and files on disk (off the main thread), so its saved text can name them.
    private func keepFiles(ofBox key: String) {
        guard var held = heldBoxes[key], !held.box.attachments.isEmpty else { return }
        let known = Set(held.kept.keys).union(held.keeping)
        let waiting = held.box.attachments.filter { !known.contains($0.trayID) }
        guard !waiting.isEmpty else { return }
        for item in waiting { held.keeping.insert(item.trayID) }
        heldBoxes[key] = held
        let store = attachments
        Task { [weak self] in
            let paths = await Task.detached(priority: .utility) {
                waiting.map { (id: $0.trayID, path: store.reference($0).path) }
            }.value
            // (Sent, cleared or moved meanwhile: nothing to note.)
            guard let self, var held = self.heldBoxes[key] else { return }
            for item in paths {
                guard let path = item.path else { continue }
                held.kept[item.id] = path
                held.keeping.remove(item.id)
            }
            held.unsaved = true
            self.heldBoxes[key] = held
            self.writeBox(key)
        }
    }
}
