import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// One entry in the project tree. Children load on first expansion, so opening
/// a large repository costs one directory read rather than a full walk.
@MainActor
@Observable
final class FileNode: Identifiable {
    let url: URL
    let isDirectory: Bool
    /// nil until the directory has been read.
    var children: [FileNode]?
    var isExpanded = false

    nonisolated var id: String { url.path }
    nonisolated var name: String { url.lastPathComponent }

    init(url: URL, isDirectory: Bool) {
        self.url = url
        self.isDirectory = isDirectory
    }

    /// One entry of a directory listing, read off the main actor.
    struct Entry: Sendable, Equatable {
        let url: URL
        let isDirectory: Bool
    }

    /// The directory's visible entries — filtered and in Finder order (folders first, then case-insensitive by
    /// name). Touches only the disk, so it can run on any thread.
    nonisolated static func listing(of url: URL) -> [Entry] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsSubdirectoryDescendants]
        )) ?? []
        var listed: [Entry] = []
        listed.reserveCapacity(entries.count)
        for entry in entries {
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard !FileFilter.isIgnored(entry, isDirectory: isDirectory) else { continue }
            listed.append(Entry(url: entry, isDirectory: isDirectory))
        }
        listed.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        return listed
    }

    /// Take a fresh listing, keeping the nodes (and so the expansion state) of entries that survive. `children` is
    /// only assigned when the entries actually changed: every refresh used to hand the List a new array and make it
    /// re-diff the whole visible tree, a few times a second while agents write files.
    /// Returns the nodes that were kept (their own listings may need refreshing).
    @discardableResult
    func apply(_ listing: [Entry]) -> [FileNode] {
        let previous = Dictionary((children ?? []).map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        var kept: [FileNode] = []
        let loaded = listing.map { entry -> FileNode in
            if let existing = previous[entry.url.path], existing.isDirectory == entry.isDirectory {
                kept.append(existing)
                return existing
            }
            return FileNode(url: entry.url, isDirectory: entry.isDirectory)
        }
        if let children, children.count == loaded.count, zip(children, loaded).allSatisfy({ $0 === $1 }) {
            return kept
        }
        children = loaded
        return kept
    }

    /// Read this directory now, keeping the expansion state of children that survive the refresh; `force`
    /// re-reads it (and every open directory under it, once each) even when it was already read.
    func load(force: Bool = false) {
        guard isDirectory, force || children == nil else { return }
        for node in apply(Self.listing(of: url)) where force && node.isExpanded {
            node.load(force: true)
        }
    }

    /// Read this directory off the main actor (expanding a folder with thousands of entries froze the window).
    func loadAsync() async {
        guard isDirectory else { return }
        let url = url
        let listing = await Task.detached(priority: .userInitiated) { FileNode.listing(of: url) }.value
        apply(listing)
    }

    /// This directory and every open directory under it that has been read, parents before children.
    func openDirectories() -> [FileNode] {
        guard isDirectory, children != nil else { return [] }
        var found: [FileNode] = [self]
        for child in children ?? [] where child.isDirectory && child.isExpanded {
            found += child.openDirectories()
        }
        return found
    }

    /// Open every directory down to `target` so it can be revealed.
    @discardableResult
    func expand(toward target: URL) -> Bool {
        guard isDirectory else { return url == target }
        guard target.path.hasPrefix(url.path + "/") || target == url else { return false }
        if target == url { return true }
        load()
        isExpanded = true
        for child in children ?? [] where child.expand(toward: target) {
            return true
        }
        return false
    }

    /// `expand(toward:)` with each folder on the way read off the main actor: a project opened at a file deep in a big
    /// tree doesn't hitch the window.
    func expandAsync(toward target: URL) async {
        guard isDirectory, target.path.hasPrefix(url.path + "/") else { return }
        if children == nil { await loadAsync() }
        isExpanded = true
        guard let next = children?.first(where: { $0.isDirectory && target.path.hasPrefix($0.url.path + "/") }) else { return }
        await next.expandAsync(toward: target)
    }

    /// SF Symbol for this entry, chosen from its extension.
    var icon: String {
        guard !isDirectory else { return isExpanded ? "folder.fill" : "folder" }
        switch url.pathExtension.lowercased() {
        case "swift": return "swift"
        case "md", "markdown", "mdx", "txt", "rst": return "doc.text"
        case "json", "yaml", "yml", "toml", "plist", "xml": return "curlybraces"
        case "png", "jpg", "jpeg", "gif", "svg", "heic", "webp", "icns": return "photo"
        case "sh", "bash", "zsh", "fish": return "terminal"
        case "pdf": return "doc.richtext"
        case "zip", "gz", "tar", "dmg": return "shippingbox"
        case "html", "htm", "css", "scss": return "chevron.left.forwardslash.chevron.right"
        case "js", "jsx", "ts", "tsx", "py", "rb", "go", "rs", "c", "h", "cpp", "java":
            return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }

    var iconTint: Color {
        if isDirectory { return Theme.accent.opacity(0.85) }
        switch url.pathExtension.lowercased() {
        case "swift": return .orange
        case "md", "markdown", "txt": return .secondary
        case "json", "yaml", "yml", "toml": return .yellow
        case "png", "jpg", "jpeg", "gif", "svg", "heic": return .purple
        case "sh", "bash", "zsh": return .green
        default: return .secondary
        }
    }
}

// MARK: - View

/// The project navigator: a VS Code-style tree with a filter field.
struct FileTreeView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = ""

    private var code: CodeWorkspace { model.code }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let root = code.tree {
                if filter.isEmpty {
                    List(selection: Binding(
                        get: { code.selection },
                        set: { if let url = $0 { code.selectFromTree(url) } }
                    )) {
                        ForEach(root.children ?? []) { node in
                            FileRow(node: node, depth: 0)
                        }
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                    .environment(\.defaultMinListRowHeight, 22)
                    .fileContextMenu(code: code, root: root.url)
                } else {
                    FilterResults(root: root.url, query: filter)
                }
            } else {
                EmptyStateView(icon: "folder.badge.questionmark",
                               title: "No project open",
                               message: "Open a folder to browse and edit its files.") {
                    Button("Open Folder…") { model.chooseProject() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .background(Theme.canvas)
    }

    /// The filter field, with Refresh and the click preference tucked into one menu (the tree refreshes itself as
    /// files change; how a click opens files is a setting, not an action).
    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(.secondary)
            TextField("Filter files", text: $filter)
                .textFieldStyle(.plain)
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Clear the filter")
            }
            Menu {
                Button("Refresh") { code.refreshTree() }
                Divider()
                Picker("Open Files With", selection: Binding(get: { code.opensOnSingleClick },
                                                             set: { code.opensOnSingleClick = $0 })) {
                    Text("A Single Click").tag(true)
                    Text("A Double Click").tag(false)
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .help("Tree options")
        }
        .font(Theme.paneHeaderFont)
        .padding(.horizontal, 10)
        .frame(height: Theme.paneHeaderHeight)
    }
}

extension View {
    /// The tree's context menu, from the List's own selection (right-click a row, or the background for the
    /// project), and its primary action: a double-click or Return opens the file.
    func fileContextMenu(code: CodeWorkspace, root: URL) -> some View {
        contextMenu(forSelectionType: URL.self) { urls in
            if let url = urls.first {
                FileMenu(url: url, isDirectory: FileMenu.isDirectory(url))
            } else {
                Button("New File…") { code.promptNewFile(in: root) }
                Button("New Folder…") { code.promptNewFolder(in: root) }
                Divider()
                Button("Refresh") { code.refreshTree() }
            }
        } primaryAction: { urls in
            for url in urls where !FileMenu.isDirectory(url) { code.openFile(url) }
        }
    }
}

/// One row plus, for an open directory, its children.
private struct FileRow: View {
    @Environment(AppModel.self) private var model
    let node: FileNode
    let depth: Int

    var body: some View {
        Group {
            row
            if node.isDirectory, node.isExpanded {
                ForEach(node.children ?? []) { child in
                    FileRow(node: child, depth: depth + 1)
                }
            }
        }
    }

    private var row: some View {
        HStack(spacing: 4) {
            if node.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                    // Only the chevron animates; the rows go in without an animated insertion.
                    .animation(.easeOut(duration: 0.12), value: node.isExpanded)
                    .frame(width: 10)
            } else {
                Spacer().frame(width: 10)
            }
            Image(systemName: node.icon)
                .font(.system(size: 11))
                .foregroundStyle(node.iconTint)
                .frame(width: 14)
            Text(node.name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if model.code.isDirty(node.url) {
                Circle().fill(Theme.accent).frame(width: 6, height: 6)
            }
        }
        .padding(.leading, CGFloat(depth) * 12)
        .contentShape(Rectangle())
        .tag(node.url)
        // One single-tap gesture, never paired with a double-tap one: the pair made every click wait out the
        // double-click interval. A double-click on a file is the List's primary action (`fileContextMenu`); in
        // double-click mode a single click is the List's own selection.
        .modifier(RowTap(enabled: node.isDirectory || model.code.opensOnSingleClick, action: activate))
    }

    private func activate() {
        if node.isDirectory {
            if node.children == nil {
                node.isExpanded = true
                Task { await node.loadAsync() }
            } else {
                node.isExpanded.toggle()
            }
            model.code.selection = node.url
        } else {
            model.code.openFile(node.url)
        }
    }
}

/// A tap gesture only where one is wanted (so the List keeps its own click handling elsewhere).
private struct RowTap: ViewModifier {
    let enabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.onTapGesture(perform: action)
        } else {
            content
        }
    }
}

/// Flat results while the filter field has text.
private struct FilterResults: View {
    @Environment(AppModel.self) private var model
    let root: URL
    let query: String
    @State private var matches: [URL] = []
    @State private var searching = false
    /// The query `matches` answers (results stay up while the next search runs, marked as in progress).
    @State private var answered: String?

    var body: some View {
        List(matches, id: \.self, selection: Binding(
            get: { model.code.selection },
            set: { if let url = $0 { model.code.selectFromTree(url) } }
        )) { url in
            HStack(spacing: 6) {
                Image(systemName: "doc")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 12))
                        .lineLimit(1)
                    Text(relative(url))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .contentShape(Rectangle())
            .tag(url)
            .modifier(RowTap(enabled: model.code.opensOnSingleClick) { model.code.openFile(url) })
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .fileContextMenu(code: model.code, root: root)
        .task(id: query) { await search() }
        .overlay {
            if matches.isEmpty {
                if searching || answered != query {
                    ProgressView().controlSize(.small)
                } else {
                    Text("No matches").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .overlay(alignment: .top) {
            if searching, !matches.isEmpty {
                ProgressView().controlSize(.mini).padding(.top, 4)
            }
        }
    }

    private func relative(_ url: URL) -> String {
        String(url.path.dropFirst(root.path.count).drop(while: { $0 == "/" }))
    }

    /// Walk the tree off the main actor — a big repo would otherwise stutter the field on every keystroke. Waits
    /// for typing to pause, and a newer query cancels the walk in flight (it used to run every one to the end).
    private func search() async {
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        searching = true
        // A walk cancelled by a newer query can unwind after that one has started: only the newest clears the flag.
        defer { if !Task.isCancelled { searching = false } }
        let needle = query.lowercased()
        let walk = Task.detached(priority: .utility) { FilterResults.walk(root, matching: needle) }
        let found = await withTaskCancellationHandler { await walk.value } onCancel: { walk.cancel() }
        guard !Task.isCancelled, let found else { return }
        matches = found
        answered = query
    }

    /// Up to 200 files under `root` whose name contains `needle`; nil when cancelled.
    nonisolated static func walk(_ root: URL, matching needle: String) -> [URL]? {
        var out: [URL] = []
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: root,
                                         includingPropertiesForKeys: [.isDirectoryKey],
                                         options: [.skipsHiddenFiles]) else { return [] }
        var seen = 0
        while let url = walker.nextObject() as? URL {
            seen += 1
            if seen % 64 == 0, Task.isCancelled { return nil }
            if out.count >= 200 { break }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                if FileFilter.isIgnored(url, isDirectory: true) { walker.skipDescendants() }
                continue
            }
            if url.lastPathComponent.lowercased().contains(needle) { out.append(url) }
        }
        return out
    }
}

/// Shared context menu for a tree entry.
struct FileMenu: View {
    @Environment(AppModel.self) private var model
    let url: URL
    let isDirectory: Bool

    static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? url.hasDirectoryPath
    }

    var body: some View {
        if !isDirectory {
            Button("Open") { model.code.openFile(url) }
        }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Copy Path") { NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string) }
        Button("Copy Relative Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.code.relativePath(url), forType: .string)
        }
        Divider()
        Button("Mention in Chat") { model.code.mentionInChat(url) }
        if isDirectory {
            Button("Open Terminal Here") { model.code.newTerminal(cwd: url) }
        }
        Divider()
        Button("New File…") { model.code.promptNewFile(in: isDirectory ? url : url.deletingLastPathComponent()) }
        Button("New Folder…") { model.code.promptNewFolder(in: isDirectory ? url : url.deletingLastPathComponent()) }
        Button("Rename…") { model.code.promptRename(url) }
        Divider()
        Button("Move to Trash") { model.code.trash(url) }
    }
}
