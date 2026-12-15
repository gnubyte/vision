import SwiftUI
import AppKit
import Observation
import VisionHarnessCore

/// Everything code mode owns: the file tree, the open editors, the terminal
/// tabs, and the watcher that keeps all three honest about what is on disk.
@MainActor
@Observable
final class CodeWorkspace {
    private(set) var root: URL?
    private(set) var tree: FileNode?

    var buffers: [EditorBuffer] = []
    var activeBufferID: String?
    var selection: URL?

    var terminals: [TerminalSession] = []
    var activeTerminalID: String?
    var terminalVisible = false

    /// Off until asked for (⌘B): code mode opens on the conversation, with the tree, the editor and the terminal
    /// one key away. A project remembers its own choice.
    var showTree = false
    /// Counts the files opened by hand. Code mode watches it: opening a file while the editor pane is hidden
    /// brings the pane back.
    private(set) var editorRequests = 0
    /// Told when a file is opened by hand, wherever the window is (the app shows the editor pane for it: code mode
    /// may not be on screen to see `editorRequests` change).
    @ObservationIgnored var onOpenByHand: (() -> Void)?
    /// How a click in the file tree opens a file. True (the default): a
    /// single click opens it, like today. False: a single click only selects
    /// and a double-click opens — for those who navigate a lot and edit
    /// rarely, or the other way round.
    var opensOnSingleClick: Bool = (IsolatedRun.defaults.object(forKey: "code.opensOnSingleClick") as? Bool) ?? true {
        didSet { IsolatedRun.defaults.set(opensOnSingleClick, forKey: "code.opensOnSingleClick") }
    }
    /// Set when the user asks to mention a file in chat; the composer picks it
    /// up and clears it.
    var pendingMention: String?
    /// Raised when a file could not be opened, renamed, or deleted.
    var errorMessage: String?

    @ObservationIgnored private var watcher: FSWatcher?
    @ObservationIgnored private var pendingTreeRefresh: DispatchWorkItem?
    /// Open files reported changed, reloaded together once the burst settles (the agent's write arrives twice: from
    /// its tool result and from the watcher).
    @ObservationIgnored private var pendingReloads: Set<String> = []
    @ObservationIgnored private var pendingReloadWork: DispatchWorkItem?
    @ObservationIgnored private var treeRefreshInFlight = false
    @ObservationIgnored private var treeRefreshAgain = false
    /// Bumped by every synchronous re-read, so listings an asynchronous refresh took before it never land over it.
    @ObservationIgnored private var treeGeneration = 0
    /// Set while restoring, so reopening tabs does not write the state back
    /// half-built.
    @ObservationIgnored private var restoring = false

    var activeBuffer: EditorBuffer? {
        guard let activeBufferID else { return nil }
        return buffers.first { $0.id == activeBufferID }
    }

    var activeTerminal: TerminalSession? {
        guard let activeTerminalID else { return nil }
        return terminals.first { $0.id == activeTerminalID }
    }

    var hasUnsavedChanges: Bool { buffers.contains { $0.isDirty } }

    // MARK: - Project lifecycle

    /// The workspace whose editors are open, for the quit check (the app has one).
    static weak var current: CodeWorkspace?

    func open(root url: URL) {
        guard url != root else { return }
        close()
        Self.current = self
        root = url
        let node = FileNode(url: url, isDirectory: true)
        node.isExpanded = true
        tree = node
        // Read off the main actor: a root with thousands of entries hitched the window on every project switch.
        Task { await node.loadAsync() }
        watcher = FSWatcher(root: url) { [weak self] changed in
            Task { @MainActor in self?.filesChangedOnDisk(changed, fromWatcher: true) }
        }
        restoreState(for: url)
    }

    /// Editors with unsaved changes are about to go away (another project, the project closing, the app
    /// quitting): ask what to do with them. Returns false only when the user chose Cancel — offered when
    /// `allowCancel`, that is, when what is happening can still be called off — or when a save failed and there is
    /// still something to lose.
    @discardableResult
    func resolveUnsaved(allowCancel: Bool, reason: String) -> Bool {
        let dirty = buffers.filter { $0.isDirty }
        guard !dirty.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = dirty.count == 1 ? "Save changes to \(dirty[0].name)?"
                                             : "Save changes to \(dirty.count) files?"
        alert.informativeText = "\(reason) Your changes will be lost if you don't save them."
        alert.addButton(withTitle: dirty.count == 1 ? "Save" : "Save All")
        alert.addButton(withTitle: "Discard")
        if allowCancel { alert.addButton(withTitle: "Cancel") }
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            saveAll()
            // A save that failed leaves its editor unsaved (`errorMessage` says why): don't go on to close it
            // when there is still a way back.
            return allowCancel ? !hasUnsavedChanges : true
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func close() {
        // Unsaved edits were once dropped here without a word — opening a chat from another project was enough.
        resolveUnsaved(allowCancel: false, reason: root.map { "\($0.lastPathComponent) is closing." } ?? "The project is closing.")
        for terminal in terminals { terminal.terminate() }
        terminals = []
        activeTerminalID = nil
        watcher?.stop()
        watcher = nil
        pendingReloadWork?.cancel()
        pendingReloads = []
        pendingTreeRefresh?.cancel()
        buffers = []
        activeBufferID = nil
        tree = nil
        root = nil
        selection = nil
    }

    func relativePath(_ url: URL) -> String {
        guard let root, url.path.hasPrefix(root.path) else { return url.path }
        return String(url.path.dropFirst(root.path.count).drop(while: { $0 == "/" }))
    }

    // MARK: - Editors

    func openFile(_ url: URL) {
        selection = url
        if !restoring {
            editorRequests += 1
            onOpenByHand?()
        }
        if let existing = buffers.first(where: { $0.url == url }) {
            activeBufferID = existing.id
            return
        }
        guard FileFilter.isTextFile(url) else {
            NSWorkspace.shared.open(url)
            return
        }
        guard let buffer = EditorBuffer(url: url) else {
            errorMessage = "\(url.lastPathComponent) could not be opened as text."
            return
        }
        buffers.append(buffer)
        activeBufferID = buffer.id
        persistState()
    }

    func closeBuffer(_ id: String) {
        guard let index = buffers.firstIndex(where: { $0.id == id }) else { return }
        let buffer = buffers[index]
        if buffer.isDirty, !confirmDiscard(buffer) { return }
        buffers.remove(at: index)
        if activeBufferID == id {
            activeBufferID = buffers.indices.contains(index) ? buffers[index].id : buffers.last?.id
        }
        persistState()
    }

    func closeActiveBuffer() {
        guard let activeBufferID else { return }
        closeBuffer(activeBufferID)
    }

    private func confirmDiscard(_ buffer: EditorBuffer) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Save changes to \(buffer.name)?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            save(buffer)
            return true
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func save(_ buffer: EditorBuffer) {
        do {
            try buffer.save()
        } catch {
            errorMessage = "Could not save \(buffer.name): \(error.localizedDescription)"
        }
    }

    func saveActive() {
        guard let activeBuffer else { return }
        save(activeBuffer)
    }

    func saveAll() {
        for buffer in buffers where buffer.isDirty { save(buffer) }
    }

    func isDirty(_ url: URL) -> Bool {
        buffers.first { $0.url == url }?.isDirty ?? false
    }

    /// Reveal a file in the tree and open it — used by "jump to file" from the
    /// chat's produced-file chips.
    func reveal(_ url: URL) {
        tree?.expand(toward: url)
        selection = url
        if !url.hasDirectoryPath { openFile(url) }
    }

    func selectFromTree(_ url: URL) {
        selection = url
        if buffers.contains(where: { $0.url == url }) {
            activeBufferID = buffers.first { $0.url == url }?.id
        }
    }

    func mentionInChat(_ url: URL) {
        pendingMention = relativePath(url)
    }

    // MARK: - Disk changes

    /// The agent's tool results tell us precisely which files changed; the
    /// watcher covers everything else (a build, a git checkout, another app).
    /// Every chat reports here, including ones in other projects and worktrees.
    func applyExternalChanges(_ changes: [FileChange]) {
        filesChangedOnDisk(changes.map(\.url), fromWatcher: false)
    }

    /// Open files that changed are re-read (off the main actor, once per burst); the tree refreshes when something
    /// under the project changed — the watcher only reports those, a chat's tool results may not.
    private func filesChangedOnDisk(_ urls: [URL], fromWatcher: Bool) {
        let rootPath = root?.path
        let open = Set(buffers.map(\.id))
        var touchesTree = false
        for url in urls {
            let path = url.path
            let underRoot = rootPath.map { path.hasPrefix($0 + "/") } ?? false
            // Noise is judged on the part inside the project, so a project that itself sits in a "build" folder
            // still refreshes.
            let relative = underRoot ? String(path.dropFirst(rootPath!.count)) : path
            guard !FileFilter.isNoise(path: relative) else { continue }
            if open.contains(path) { pendingReloads.insert(path) }
            if fromWatcher || underRoot { touchesTree = true }
        }
        if !pendingReloads.isEmpty { scheduleBufferReloads() }
        if touchesTree { scheduleTreeRefresh() }
    }

    private func scheduleBufferReloads() {
        pendingReloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let paths = self.pendingReloads
                self.pendingReloads = []
                for buffer in self.buffers where paths.contains(buffer.id) {
                    Task { await buffer.externalChangeDetectedAsync() }
                }
            }
        }
        pendingReloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// A build touches thousands of paths; refresh the tree once things settle.
    private func scheduleTreeRefresh() {
        pendingTreeRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.refreshTree() }
        }
        pendingTreeRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Re-read every open directory, off the main actor, then merge the listings in (a node whose entries did not
    /// change is left alone). One refresh at a time; a request during one runs once it is done.
    func refreshTree() {
        guard let tree else { return }
        if treeRefreshInFlight {
            treeRefreshAgain = true
            return
        }
        treeRefreshInFlight = true
        let directories = tree.openDirectories()
        let urls = directories.map(\.url)
        let generation = treeGeneration
        Task { [weak self] in
            let listings = await Task.detached(priority: .utility) {
                urls.map { FileNode.listing(of: $0) }
            }.value
            guard let self else { return }
            if self.tree === tree, generation == self.treeGeneration {
                // Parents first: a kept child is the same node, so its own listing still lands on the tree.
                for (directory, listing) in zip(directories, listings) { directory.apply(listing) }
            }
            self.treeRefreshInFlight = false
            if self.treeRefreshAgain {
                self.treeRefreshAgain = false
                self.refreshTree()
            }
        }
    }

    /// Re-read the tree now, for a file operation whose result is about to be revealed.
    func refreshTreeNow() {
        // A refresh in flight read the disk before this file operation: drop its listings (a just-created file
        // would vanish until the next event) and run it again once it is done.
        treeGeneration &+= 1
        if treeRefreshInFlight { treeRefreshAgain = true }
        tree?.load(force: true)
    }

    // MARK: - Terminals

    @discardableResult
    func newTerminal(cwd: URL? = nil) -> TerminalSession? {
        guard let directory = cwd ?? root else { return nil }
        let session = TerminalSession(cwd: directory)
        terminals.append(session)
        activeTerminalID = session.id
        terminalVisible = true
        return session
    }

    func closeTerminal(_ id: String) {
        guard let index = terminals.firstIndex(where: { $0.id == id }) else { return }
        terminals[index].terminate()
        terminals.remove(at: index)
        if activeTerminalID == id {
            activeTerminalID = terminals.indices.contains(index) ? terminals[index].id : terminals.last?.id
        }
        if terminals.isEmpty { terminalVisible = false }
    }

    /// Toggle the panel, creating the first terminal on demand.
    func toggleTerminal() {
        if terminals.isEmpty {
            newTerminal()
        } else {
            terminalVisible.toggle()
            // Showing the panel is asking for the shell: it takes the keyboard.
            if terminalVisible { activeTerminal?.wantsFocus = true }
        }
        persistState()
    }

    // MARK: - Restore

    /// What code mode reopens with. Terminals are not restored as processes —
    /// only whether the panel was showing — because a shell's state is not
    /// ours to fake.
    private struct SavedState: Codable {
        var files: [String] = []
        var active: String?
        var terminal = false
        var tree = false
    }

    private func stateKey(_ root: URL) -> String { "code.state.\(root.path)" }

    private func persistState() {
        guard !restoring, let root else { return }
        let state = SavedState(files: buffers.map(\.url.path),
                               active: activeBuffer?.url.path,
                               terminal: terminalVisible,
                               tree: showTree)
        guard let data = try? JSONEncoder().encode(state) else { return }
        IsolatedRun.defaults.set(data, forKey: stateKey(root))
    }

    private func restoreState(for root: URL) {
        guard let data = IsolatedRun.defaults.data(forKey: stateKey(root)),
              let state = try? JSONDecoder().decode(SavedState.self, from: data) else { return }
        restoring = true
        defer { restoring = false }

        showTree = state.tree
        let paths = state.files.filter { FileManager.default.fileExists(atPath: $0) }
        // Only the file on screen is read now; the other tabs' files are read off the main actor and join after,
        // so opening a project with many tabs does not hitch.
        let active = state.active.flatMap { paths.contains($0) ? $0 : nil }
        if let active { openFile(URL(fileURLWithPath: active)) }
        if state.terminal { newTerminal() }
        if let first = buffers.first(where: { $0.url.path == active })?.url, let tree {
            // Each folder on the way is read off the main actor too.
            Task { await tree.expandAsync(toward: first) }
        }
        let others = paths.filter { $0 != active }
        guard !others.isEmpty else { return }
        Task { [weak self] in
            let read: [(path: String, contents: String)] = await Task.detached(priority: .utility) {
                others.compactMap { path in
                    let url = URL(fileURLWithPath: path)
                    guard FileFilter.isTextFile(url), let contents = EditorBuffer.readContents(of: url) else { return nil }
                    return (path, contents)
                }
            }.value
            self?.finishRestoring(read, order: paths, root: root, hadActive: active != nil)
        }
    }

    /// The other saved tabs have been read: put them in their saved order (with anything opened meanwhile after).
    private func finishRestoring(_ read: [(path: String, contents: String)], order: [String], root: URL,
                                 hadActive: Bool) {
        guard self.root == root, !read.isEmpty else { return }
        var byPath = Dictionary(buffers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (path, contents) in read where byPath[path] == nil {
            let buffer = EditorBuffer(url: URL(fileURLWithPath: path), contents: contents)
            byPath[buffer.id] = buffer
        }
        let saved = Set(order)
        var ordered = order.compactMap { byPath[$0] }
        ordered += buffers.filter { !saved.contains($0.id) }
        buffers = ordered
        // With no saved active tab, the last one is active (as when each was opened in turn).
        if !hadActive, activeBufferID == nil { activeBufferID = buffers.last?.id }
        persistState()
    }

    // MARK: - File operations

    func promptNewFile(in directory: URL) {
        guard let name = prompt(title: "New File", message: "Name for the new file in \(directory.lastPathComponent):")
        else { return }
        let url = directory.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "\(name) already exists."
            return
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data().write(to: url)
            refreshTreeNow()
            tree?.expand(toward: url)
            openFile(url)
        } catch {
            errorMessage = "Could not create \(name): \(error.localizedDescription)"
        }
    }

    func promptNewFolder(in directory: URL) {
        guard let name = prompt(title: "New Folder", message: "Name for the new folder in \(directory.lastPathComponent):")
        else { return }
        do {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name),
                                                    withIntermediateDirectories: false)
            refreshTreeNow()
        } catch {
            errorMessage = "Could not create \(name): \(error.localizedDescription)"
        }
    }

    func promptRename(_ url: URL) {
        guard let name = prompt(title: "Rename", message: "New name for \(url.lastPathComponent):",
                                initial: url.lastPathComponent) else { return }
        let destination = url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: url, to: destination)
            if let buffer = buffers.firstIndex(where: { $0.url == url }) {
                // A buffer's url is immutable; reopen at the new path.
                let wasActive = activeBufferID == buffers[buffer].id
                let previouslyActive = activeBufferID
                // Unsaved edits ride along to the renamed file's editor (reopening from disk dropped them).
                buffers[buffer].flushPendingEdits()
                let unsaved = buffers[buffer].isDirty ? buffers[buffer].text : nil
                buffers.remove(at: buffer)
                openFile(destination)
                if let unsaved, let reopened = buffers.first(where: { $0.url == destination }) {
                    reopened.text = unsaved
                }
                if !wasActive { activeBufferID = previouslyActive }
            }
            refreshTreeNow()
        } catch {
            errorMessage = "Could not rename: \(error.localizedDescription)"
        }
    }

    func trash(_ url: URL) {
        let alert = NSAlert()
        alert.messageText = "Move \(url.lastPathComponent) to the Trash?"
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            buffers.removeAll { $0.url == url }
            if activeBuffer == nil { activeBufferID = buffers.last?.id }
            refreshTreeNow()
        } catch {
            errorMessage = "Could not delete: \(error.localizedDescription)"
        }
    }

    private func prompt(title: String, message: String, initial: String = "") -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}
