import SwiftUI
import AppKit
import VisionHarnessCore

/// The least each of code mode's panes can show itself in. Together they fit the smallest window.
enum CodePaneWidths {
    static let tree: CGFloat = 150
    static let center: CGFloat = 240
    static let chat: CGFloat = 290
}

/// Code mode: the agent, with the project navigator, a tabbed editor and an
/// integrated terminal beside it when they are wanted. By default only the
/// conversation shows — the tree (⌘B), the editor (⌥⌘E) and the terminal (⌃`)
/// are a key away, and opening a file brings the editor. The other arrangement,
/// the VS Code layout (⌥⌘L, `VSCodeLayoutView`), has them all on screen.
struct CodeModeView: View {
    @Environment(AppModel.self) private var model
    @State private var chatVisible = true
    /// Whether the window is wide enough for the tree, with and without a centre pane. Only a threshold crossing
    /// changes it, so resizing the window does not rebuild the split (a GeometryReader around it used to, on every
    /// pixel, resetting the dividers whenever the answer flipped).
    @State private var treeRoom = TreeRoom(withCenter: true, withoutCenter: true)

    struct TreeRoom: Equatable {
        var withCenter: Bool
        var withoutCenter: Bool
    }

    private var code: CodeWorkspace { model.code }

    /// Whether the editor pane is showing (see `EditorPaneMode`).
    private var editorVisible: Bool {
        Self.editorVisible(mode: model.config.editorPane, openFiles: code.buffers.count)
    }

    /// The editor pane's rule, on its own so it can be tested.
    nonisolated static func editorVisible(mode: EditorPaneMode, openFiles: Int) -> Bool {
        switch mode {
        case .always: true
        case .hidden: false
        case .whenFileOpen: openFiles > 0
        }
    }

    /// The mode the editor button moves to: it always does what it looks like it will — hide a pane that is
    /// showing, show one that is not (an empty one included, when no file is open).
    nonisolated static func toggledEditorMode(from mode: EditorPaneMode, openFiles: Int) -> EditorPaneMode {
        if editorVisible(mode: mode, openFiles: openFiles) { return .hidden }
        return openFiles > 0 ? .whenFileOpen : .always
    }

    /// The editor or the terminal sits between the tree and the agent.
    private var centerVisible: Bool { editorVisible || code.terminalVisible }

    /// Whether the file tree has room: in a window too small for every pane it steps aside first (the agent
    /// and the file being edited are what the window is for), rather than every pane being cut off at the edges.
    nonisolated static func treeFits(width: CGFloat, centerVisible: Bool) -> Bool {
        width >= CodePaneWidths.tree + CodePaneWidths.chat + (centerVisible ? CodePaneWidths.center : 0)
    }

    var body: some View {
        Group {
            // The VS Code layout (⌥⌘L) is the other arrangement of the same panes.
            if model.config.windowLayout == .vscode {
                VSCodeLayoutView()
            } else {
                let fits = centerVisible ? treeRoom.withCenter : treeRoom.withoutCenter
                panes(showTree: code.showTree && fits)
                    .onGeometryChange(for: TreeRoom.self) { proxy in
                        TreeRoom(withCenter: Self.treeFits(width: proxy.size.width, centerVisible: true),
                                 withoutCenter: Self.treeFits(width: proxy.size.width, centerVisible: false))
                    } action: { room in
                        treeRoom = room
                    }
            }
        }
        .alert("Something went wrong",
               isPresented: Binding(get: { code.errorMessage != nil },
                                    set: { if !$0 { code.errorMessage = nil } })) {
            Button("OK") { code.errorMessage = nil }
        } message: {
            Text(code.errorMessage ?? "")
        }
    }

    private func panes(showTree: Bool) -> some View {
        // Split views size children to their ideal height unless told to
        // fill, which otherwise leaves the panes floating in a band.
        HSplitView {
            if showTree {
                FileTreeView()
                    .frame(minWidth: CodePaneWidths.tree, idealWidth: 230, maxWidth: 460,
                           maxHeight: .infinity)
            }

            if centerVisible {
                VSplitView {
                    if editorVisible {
                        EditorArea()
                            .frame(minHeight: 140, maxHeight: .infinity)
                    }
                    if code.terminalVisible {
                        TerminalPanel()
                            .frame(minHeight: 100, idealHeight: editorVisible ? 240 : nil, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: CodePaneWidths.center, maxWidth: .infinity, maxHeight: .infinity)
            }

            // With nothing in the middle the agent takes the whole width (and can't be hidden: something
            // has to be on screen).
            if chatVisible || !centerVisible {
                // (A wide ideal when it is alone with the tree, so the split gives the spare room to the agent
                // rather than stretching the tree to its maximum.)
                chatPane
                    .frame(minWidth: CodePaneWidths.chat, idealWidth: centerVisible ? 400 : 1_100,
                           maxWidth: centerVisible ? 640 : .infinity,
                           maxHeight: .infinity)
                    .layoutPriority(centerVisible ? 0 : 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: code.editorRequests) { _, _ in
            // A file was opened by hand (the tree, a "files changed" chip): that is asking to see it.
            if model.config.editorPane == .hidden { model.config.editorPane = .whenFileOpen }
        }
        .toolbar {
            // Four pane switches, each showing whether its pane is on the same way (a pressed button).
            ToolbarItemGroup(placement: .automatic) {
                Toggle(isOn: Binding(get: { code.showTree }, set: { _ in code.showTree.toggle() })) {
                    Image(systemName: "sidebar.squares.left")
                }
                .toggleStyle(.button)
                .help(code.showTree ? "Hide the file tree (⌘B)" : "Show the file tree (⌘B)")

                Toggle(isOn: Binding(get: { editorVisible }, set: { _ in model.toggleEditorPane() })) {
                    Image(systemName: "doc.plaintext")
                }
                .toggleStyle(.button)
                .help(editorVisible ? "Hide the editor (⌥⌘E)" : "Show the editor (⌥⌘E)")

                Toggle(isOn: Binding(get: { code.terminalVisible }, set: { _ in code.toggleTerminal() })) {
                    Image(systemName: "apple.terminal")
                }
                .toggleStyle(.button)
                .help(code.terminalVisible ? "Hide the terminal (⌃`)" : "Show the terminal (⌃`)")

                Toggle(isOn: Binding(get: { chatVisible || !centerVisible }, set: { _ in chatVisible.toggle() })) {
                    Image(systemName: "sidebar.right")
                }
                .toggleStyle(.button)
                .help(chatVisible ? "Hide the agent" : "Show the agent")
                .disabled(!centerVisible)
            }
        }
    }

    @ViewBuilder
    private var chatPane: some View {
        if let session = model.selectedSession {
            ChatView(session: session)
        } else {
            EmptyStateView(icon: "bubble.left.and.bubble.right",
                           title: "No chat open",
                           message: "Start a chat to work on this project with the agent.") {
                Button("New Chat") { model.newChat() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

// MARK: - Editor

/// Tab bar plus the active buffer.
struct EditorArea: View {
    @Environment(AppModel.self) private var model
    /// The VS Code layout has a status bar of its own along the window's bottom (with the caret and language), so it
    /// turns this one off rather than stacking two.
    var showsStatusBar = true

    private var code: CodeWorkspace { model.code }

    var body: some View {
        VStack(spacing: 0) {
            if !code.buffers.isEmpty {
                EditorTabBar(code: code)
                Divider()
            }
            if let buffer = code.activeBuffer {
                // Above the text, not over it: laid over the editor it hid the first lines of the file, which can
                // not be scrolled out from under it — and they are what the user needs to see to choose.
                EditorConflictBanner(buffer: buffer)
                CodeEditorView(buffer: buffer,
                               fontSize: model.config.editorFontSize,
                               wraps: model.config.editorWraps,
                               showsLineNumbers: model.config.editorLineNumbers)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsStatusBar {
                    EditorStatusBar(buffer: buffer, path: code.relativePath(buffer.url)) { code.save(buffer) }
                }
            } else {
                EmptyStateView(icon: "doc.text",
                               title: "No file open",
                               message: model.project == nil
                                   ? "Open a project folder, then pick a file from the tree."
                                   : "Pick a file from the tree to start editing.") {
                    if model.project == nil {
                        Button("Open Folder…") { model.chooseProject() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .background(Theme.editorBackground)
    }
}

/// The open files.
private struct EditorTabBar: View {
    let code: CodeWorkspace

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(code.buffers) { buffer in
                    EditorTab(buffer: buffer,
                              isActive: buffer.id == code.activeBufferID,
                              select: { code.activeBufferID = buffer.id },
                              close: { code.closeBuffer(buffer.id) })
                }
            }
        }
        .frame(height: Theme.paneHeaderHeight)
        .background(.bar)
    }
}

/// The agent (or anything else) rewrote a file that has unsaved edits. Its own view, so only it re-renders when
/// the flag flips.
private struct EditorConflictBanner: View {
    let buffer: EditorBuffer

    var body: some View {
        Group {
            if buffer.diskConflict {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.noticeTint)
                    Text("\(buffer.name) changed on disk while you had unsaved edits.")
                        .font(.system(size: 11))
                    Spacer()
                    Button("Keep Mine") { buffer.keepMine() }
                        .controlSize(.small)
                    Button("Reload from Disk") { buffer.reloadFromDisk() }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.noticeTint.opacity(0.14))
                .overlay(alignment: .bottom) { Divider() }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: buffer.diskConflict)
    }
}

/// Path, Save, language and caret under the editor. Its own view: the caret changes on every keystroke, and only
/// this line should re-render for it (the whole editor area used to, and it counted every character of the file to
/// show "N chars").
private struct EditorStatusBar: View {
    let buffer: EditorBuffer
    let path: String
    let save: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(path)
                .lineLimit(1)
                .truncationMode(.head)
                .help(buffer.url.path)
            Spacer()
            if buffer.isDirty {
                Button("Save", action: save)
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
            }
            Text(buffer.language.name)
            EditorCaretLabel(buffer: buffer)
        }
        .font(Theme.metaFont)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
    }
}

/// "Ln 12, Col 4", on its own so a caret move re-renders just this text.
struct EditorCaretLabel: View {
    let buffer: EditorBuffer

    var body: some View {
        Text("Ln \(buffer.caret.line), Col \(buffer.caret.column)")
            .monospacedDigit()
            .help("Line and column of the caret")
    }
}

private struct EditorTab: View {
    let buffer: EditorBuffer
    let isActive: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Text(buffer.name)
                .font(Theme.paneHeaderFont)
                .lineLimit(1)
            Group {
                if hovering {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    }
                    .buttonStyle(.plain)
                } else if buffer.isDirty {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6)
                } else {
                    Color.clear.frame(width: 6, height: 6)
                }
            }
            .frame(width: 12)
        }
        .padding(.horizontal, 10)
        .frame(height: Theme.paneHeaderHeight)
        .background(isActive ? Theme.editorBackground : Color.clear)
        .foregroundStyle(isActive ? .primary : .secondary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isActive ? Theme.accent : .clear)
                .frame(height: 2)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .help(buffer.url.path)
    }
}

// MARK: - Terminal panel

struct TerminalPanel: View {
    @Environment(AppModel.self) private var model

    private var code: CodeWorkspace { model.code }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let terminal = code.activeTerminal {
                TerminalScreen(session: terminal, fontSize: model.config.terminalFontSize)
                    .id(terminal.id)
            } else {
                EmptyStateView(icon: "apple.terminal",
                               title: "No terminal",
                               message: "Open a shell in the project folder.") {
                    Button("New Terminal") { code.newTerminal() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .background(Theme.editorBackground)
    }

    private var header: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(code.terminals) { terminal in
                        TerminalTab(terminal: terminal,
                                    isActive: terminal.id == code.activeTerminalID,
                                    select: {
                                        terminal.wantsFocus = true
                                        code.activeTerminalID = terminal.id
                                    },
                                    close: { code.closeTerminal(terminal.id) })
                    }
                }
            }
            Spacer(minLength: 0)
            Button { code.newTerminal() } label: { Image(systemName: "plus") }
                .buttonStyle(.plain)
                .help("New terminal")
            Button { code.activeTerminal?.clear() } label: { Image(systemName: "clear") }
                .buttonStyle(.plain)
                .help("Clear (⌘K)")
                .disabled(code.activeTerminal == nil)
            Button { code.terminalVisible = false } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.plain)
                .help("Hide the terminal")
        }
        .font(Theme.paneHeaderFont)
        .foregroundStyle(.secondary)
        .padding(.trailing, 10)
        .frame(height: Theme.paneHeaderHeight)
        .background(.bar)
    }
}

/// A terminal tab, styled like the editor's: an accent underline when active, × on hover.
private struct TerminalTab: View {
    let terminal: TerminalSession
    let isActive: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: terminal.isRunning ? "apple.terminal.fill" : "apple.terminal")
                .font(.system(size: 9))
            Text(terminal.title)
                .font(Theme.paneHeaderFont)
                .lineLimit(1)
            Group {
                if hovering {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .help("Close this terminal")
                } else {
                    Color.clear.frame(width: 6, height: 6)
                }
            }
            .frame(width: 12)
        }
        .padding(.horizontal, 10)
        .frame(height: Theme.paneHeaderHeight)
        .background(isActive ? Theme.editorBackground : Color.clear)
        .foregroundStyle(isActive ? .primary : .secondary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isActive ? Theme.accent : .clear)
                .frame(height: 2)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .help(terminal.cwd.path)
        // The × shows only under the pointer; keyboard and VoiceOver users close the tab through these.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { select() }
        .accessibilityAction(named: "Close Terminal") { close() }
    }
}
