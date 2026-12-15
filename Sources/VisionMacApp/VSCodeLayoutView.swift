import SwiftUI
import AppKit
import VisionHarnessCore

/// Code mode laid out the way VS Code users know it (⌥⌘L, or the toolbar's layout button; remembered): the activity
/// bar on the far left, the explorer beside it, the tabbed editor with the terminal panel under it, the agent as a
/// panel on the right, and a status bar along the bottom — folder, branch, caret, model and how full the context
/// window is. The panes are code mode's own (`FileTreeView`, `EditorArea`, `TerminalPanel`, `ChatView`).
struct VSCodeLayoutView: View {
    @Environment(AppModel.self) private var model
    /// The agent's panel on the right (the activity bar's chat icon shows or hides it).
    @State private var chatVisible = true

    private var code: CodeWorkspace { model.code }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                activityBar
                Divider()
                HSplitView {
                    // The side bar is the file tree's switch (⌘B), as in VS Code.
                    if code.showTree {
                        FileTreeView()
                            .frame(minWidth: CodePaneWidths.tree, idealWidth: 240, maxWidth: 460, maxHeight: .infinity)
                    }
                    VSplitView {
                        // The window's status bar below has the caret and language: no second bar here.
                        EditorArea(showsStatusBar: false)
                            .frame(minHeight: 140, maxHeight: .infinity)
                        if code.terminalVisible {
                            TerminalPanel()
                                .frame(minHeight: 100, idealHeight: 220, maxHeight: .infinity)
                        }
                    }
                    .frame(minWidth: CodePaneWidths.center, maxWidth: .infinity, maxHeight: .infinity)
                    if chatVisible {
                        chatPanel
                            .frame(minWidth: CodePaneWidths.chat, idealWidth: 400, maxWidth: 640, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            VSCodeStatusBar(session: model.selectedSession)
        }
    }

    private var activityBar: some View {
        VStack(spacing: 2) {
            ActivityButton(symbol: "doc.on.doc", label: "Explorer (⌘B)", active: code.showTree) {
                code.showTree.toggle()
            }
            ActivityButton(symbol: "bubble.left.and.bubble.right", label: "Agent", active: chatVisible) {
                chatVisible.toggle()
            }
            ActivityButton(symbol: "apple.terminal", label: "Terminal (⌃`)", active: code.terminalVisible) {
                code.toggleTerminal()
            }
            .disabled(model.project == nil)
            ActivityButton(symbol: "clock.arrow.circlepath", label: "This chat's prompts (⇧⌘H)", active: false) {
                model.openPromptHistory(chatID: model.selectedSession?.id)
            }
            .disabled(model.selectedSession == nil)
            Spacer(minLength: 0)
            ActivityButton(symbol: "rectangle.split.3x1", label: "Back to the chat-first layout (⌥⌘L)", active: false) {
                model.toggleVSCodeLayout()
            }
            ActivityButton(symbol: "gearshape", label: "Settings (⌘,)", active: false) {
                model.showSettings = true
            }
        }
        .padding(.vertical, 6)
        .frame(width: 44)
        .frame(maxHeight: .infinity)
        .background(.bar)
    }

    @ViewBuilder
    private var chatPanel: some View {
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

/// One icon in the activity bar; the active one has the accent's bar on its left edge.
private struct ActivityButton: View {
    let symbol: String
    let label: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .frame(width: 44, height: 38)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(active ? Theme.accent : Color.clear)
                        .frame(width: 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// The VS Code layout's bottom line: the folder and its branch on the left (and whether the agent is working); the
/// caret, the file's language, the model and the context meter on the right.
struct VSCodeStatusBar: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM?
    @State private var branch: String?

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 5) {
                Image(systemName: "folder")
                Text(model.project?.lastPathComponent ?? "No folder")
            }
            .padding(.horizontal, 9)
            .frame(maxHeight: .infinity)
            .background(Theme.accent)
            .foregroundStyle(.white)
            .help(model.project?.path ?? "No folder open")

            if let branch {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .help(session?.worktree != nil ? "This chat's worktree branch" : "The project's Git branch")
                    .layoutPriority(1)
            }
            if session?.running == true {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text((session?.waitingSteerCount ?? 0) > 0 ? "Agent working · message waiting" : "Agent working")
                }
                .layoutPriority(1)
            }
            Spacer(minLength: 8)
            ActiveFileStatus(code: model.code)
            if let modelID = model.transport.activeModelID {
                // Capped, so a long route id cannot crowd out the branch and the working indicator.
                Label(modelID, systemImage: "cpu")
                    .truncationMode(.middle)
                    .frame(maxWidth: 220)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("The model in use: \(modelID)")
            }
            if let session {
                ContextGaugeView(session: session, draft: "")
                    .fixedSize()
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.trailing, 10)
        .frame(height: 22)
        .background(.bar)
        .task(id: branchKey) {
            if let worktreeBranch = session?.worktree?.branch {
                branch = worktreeBranch
                return
            }
            guard let root = model.project else {
                branch = nil
                return
            }
            branch = await Task.detached(priority: .utility) { ProjectContext.gitBranch(at: root) }.value
        }
    }

    /// Read the branch again when the folder or the chat changes, and after each turn (the agent may switch it).
    private var branchKey: String {
        "\(model.project?.path ?? "")|\(session?.worktree?.branch ?? "")|\(session?.running == true)"
    }
}

/// The open file's part of the status bar: Save while it has unsaved edits, the caret and the language. Its own view,
/// so typing and caret moves re-render these few labels rather than the whole bar (branch, model, gauge).
private struct ActiveFileStatus: View {
    let code: CodeWorkspace

    var body: some View {
        if let buffer = code.activeBuffer {
            if buffer.isDirty {
                Button("Save") { code.save(buffer) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .help("Save \(code.relativePath(buffer.url)) (⌘S)")
            }
            EditorCaretLabel(buffer: buffer)
            Text(buffer.language.name)
                .help(code.relativePath(buffer.url))
        }
    }
}
