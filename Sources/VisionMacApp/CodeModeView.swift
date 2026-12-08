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
                GeometryReader { proxy in
                    panes(showTree: code.showTree && Self.treeFits(width: proxy.size.width, centerVisible: centerVisible))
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
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    code.showTree.toggle()
                } label: {
                    Image(systemName: "sidebar.squares.left")
                }
                .help("Show or hide the file tree (⌘B)")

                Button {
                    model.toggleEditorPane()
                } label: {
                    Image(systemName: editorVisible ? "doc.plaintext.fill" : "doc.plaintext")
                }
                .help(editorVisible ? "Hide the editor (⌥⌘E)" : "Show the editor (⌥⌘E)")

                Button {
                    code.toggleTerminal()
                } label: {
                    Image(systemName: "apple.terminal")
                }
                .help("Toggle the terminal (⌃`)")

                Button {
                    chatVisible.toggle()
                } label: {
                    Image(systemName: chatVisible ? "sidebar.right" : "bubble.left.and.bubble.right")
                }
                .help("Show or hide the agent")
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

    private var code: CodeWorkspace { model.code }

    var body: some View {
        VStack(spacing: 0) {
            if !code.buffers.isEmpty {
                tabBar
                Divider()
            }
            if let buffer = code.activeBuffer {
                if buffer.diskConflict { conflictBar(buffer) }
                CodeEditorView(buffer: buffer,
                               fontSize: model.config.editorFontSize,
                               wraps: model.config.editorWraps,
                               showsLineNumbers: model.config.editorLineNumbers)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                statusBar(buffer)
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
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var tabBar: some View {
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
        .frame(height: 30)
        .background(.bar)
    }

    /// The agent (or anything else) rewrote a file that has unsaved edits.
    private func conflictBar(_ buffer: EditorBuffer) -> some View {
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
    }

    private func statusBar(_ buffer: EditorBuffer) -> some View {
        HStack(spacing: 12) {
            Text(code.relativePath(buffer.url))
                .lineLimit(1)
                .truncationMode(.head)
                .help(buffer.url.path)
            Spacer()
            if buffer.isDirty {
                Button("Save") { code.save(buffer) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
            }
            Text(buffer.language.name)
            Text("\(buffer.text.count.formatted()) chars").monospacedDigit()
        }
        .font(Theme.metaFont)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
    }
}

private struct EditorTab: View {
    @Bindable var buffer: EditorBuffer
    let isActive: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Text(buffer.name)
                .font(.system(size: 11))
                .lineLimit(1)
            Group {
                if hovering {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    }
                    .buttonStyle(.plain)
                } else if buffer.isDirty {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                } else {
                    Color.clear.frame(width: 6, height: 6)
                }
            }
            .frame(width: 12)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(isActive ? Color(nsColor: .textBackgroundColor) : Color.clear)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isActive ? Color.accentColor : .clear)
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
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(code.terminals) { terminal in
                        TerminalTab(terminal: terminal,
                                    isActive: terminal.id == code.activeTerminalID,
                                    select: { code.activeTerminalID = terminal.id },
                                    close: { code.closeTerminal(terminal.id) })
                    }
                }
                .padding(.horizontal, 6)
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
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.bar)
    }
}

private struct TerminalTab: View {
    let terminal: TerminalSession
    let isActive: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: terminal.isRunning ? "apple.terminal.fill" : "apple.terminal")
                .font(.system(size: 9))
            Text(terminal.title)
                .font(.system(size: 11))
                .lineLimit(1)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(isActive ? Theme.surfaceStrong : .clear, in: RoundedRectangle(cornerRadius: 5))
        .foregroundStyle(isActive ? .primary : .secondary)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .help(terminal.cwd.path)
    }
}
