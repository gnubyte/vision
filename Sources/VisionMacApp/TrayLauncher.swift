import AppKit
import SwiftUI
import VisionHarnessCore

// MARK: - Dictation hook

/// A dictation service the launcher's mic button can use. The launcher compiles and works without one: the button
/// only shows once something has set `TrayDictation.provider`.
@MainActor
protocol TrayDictationProvider: AnyObject {
    /// Listening right now (an @Observable provider makes the button follow it).
    var isListening: Bool { get }
    /// Start listening. `update` gets everything heard so far in this dictation, each call replacing the last.
    func startDictation(update: @escaping @MainActor (String) -> Void)
    func stopDictation()
}

@MainActor
enum TrayDictation {
    /// Set at launch by the app's dictation controller.
    static weak var provider: (any TrayDictationProvider)?
}

// MARK: - The menu-bar icon

/// The brain in the menu bar: filled while anything works, and with the number of chats that need the user (a
/// permission prompt, an error nobody has seen) beside it — seen from any app, with the window closed. It also hands
/// `MainWindow` SwiftUI's "open a window", which a link or Siri needs once every window is closed.
struct TrayIcon: View {
    let running: Bool
    var attention = 0
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: running ? "brain.fill" : "brain")
            if attention > 0 {
                Text("\(attention)")
            }
        }
        .accessibilityLabel(attention > 0 ? "\(AppIdentity.name): \(attention) need\(attention == 1 ? "s" : "") you" : AppIdentity.name)
        .onAppear {
            let openWindow = openWindow
            MainWindow.openNew = { openWindow(id: MainWindow.id) }
        }
    }
}

// MARK: - The launcher

/// What the launcher starts with when it opens: the window's mode (Automations means code) and its project.
enum TrayDefaults {
    static func mode(for workspace: WorkspaceMode) -> AgentLaunchMode {
        switch workspace {
        case .chat: .chat
        case .agent: .agent
        case .code, .automations: .code
        }
    }

    /// The projects to offer: the open one first (a worktree isn't in the recents), then the recent ones.
    static func projects(current: String?, recent: [String]) -> [String] {
        var list = recent
        if let current {
            list.removeAll { $0 == current }
            list.insert(current, at: 0)
        }
        return list
    }

    /// What "Start" sends: the project only where the mode uses one, and code mode with no project is a plain chat.
    static func request(prompt: String, project: String?, mode: AgentLaunchMode, goal: Bool,
                        projects: [String]) throws(LaunchInputError) -> AgentLaunchRequest {
        let effective: AgentLaunchMode = mode == .code && project == nil ? .chat : mode
        return try AgentLaunchRequest.validated(prompt: prompt, project: effective == .agent ? nil : project,
                                                mode: effective.rawValue, goal: goal, recentProjects: projects)
    }
}

/// The menu-bar launcher: a prompt field that starts an agent (Return) or a /goal (⌘Return) in the chosen mode and
/// project without bringing the window forward, the agents working now, the task queue, and the way back to the
/// window. While it is closed it does nothing: the agents list only follows the chats while it is open.
struct TrayLauncherView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    @State private var prompt = ""
    @State private var projectPath: String?
    @State private var mode: AgentLaunchMode = .code
    @State private var projects: [String] = []
    @State private var registry = ActiveAgentsRegistry()
    /// The last launch: its chat (for "Open"), and what to say about it.
    @State private var lastLaunch: (sessionID: String?, message: String, failed: Bool)?
    /// The text typed before dictation started; what is heard goes after it.
    @State private var dictationBase: String?
    @State private var isOpen = false
    /// When the last launch was asked for: Return reaches both the field and the Start button.
    @State private var lastLaunchAt = Date.distantPast
    @FocusState private var promptFocused: Bool

    static let width: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            launcher
                .padding(12)
            Divider()
            agents
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            Divider()
            queue
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            Divider()
            footer
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        }
        .frame(width: Self.width)
        .background(TrayWindowObserver { visible in visible ? opened() : closed() })
        .onAppear {
            let openWindow = openWindow
            MainWindow.openNew = { openWindow(id: MainWindow.id) }
            // Opening is the panel becoming key (TrayWindowObserver), not appearing: SwiftUI may build the content
            // before it is ever shown, and the registry must not run for a panel nobody opened.
        }
        .onDisappear { closed() }
    }

    // MARK: Opening and closing

    private func opened() {
        guard !isOpen else { return }
        isOpen = true
        registry.start(model.transport)
        projects = TrayDefaults.projects(current: model.project?.path,
                                         recent: model.config.liveRecentProjects.map(\.path))
        // A half-typed prompt keeps the choices that went with it.
        if prompt.isEmpty {
            mode = TrayDefaults.mode(for: model.mode)
            projectPath = model.project?.path
        }
        promptFocused = true
    }

    private func closed() {
        guard isOpen else { return }
        isOpen = false
        registry.stop()
        if dictationBase != nil { stopDictation() }
    }

    // MARK: The prompt

    private var launcher: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                TextField(mode == .agent ? "Ask the agent…" : "Start an agent…", text: $prompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...6)
                    .focused($promptFocused)
                    .onSubmit { launch(goal: false) }
                if TrayDictation.provider != nil { micButton }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner)
                .strokeBorder(promptFocused ? Theme.accent.opacity(0.6) : Theme.hairline))

            HStack(spacing: 8) {
                Picker("Mode", selection: $mode) {
                    ForEach(AgentLaunchMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Chat, Code (in the project) or an Agent thread")

                Picker("Project", selection: $projectPath) {
                    Text("No project").tag(String?.none)
                    if !projects.isEmpty { Divider() }
                    ForEach(projects, id: \.self) { path in
                        Text(URL(fileURLWithPath: path).lastPathComponent).tag(Optional(path))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .disabled(mode == .agent)
                .help(mode == .agent ? "Agent threads work in their own folder" : (projectPath ?? "A chat without a project"))
            }

            HStack(spacing: 8) {
                if let last = lastLaunch {
                    Image(systemName: last.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(last.failed ? Theme.errorTint : Theme.successTint)
                        .font(.system(size: 11))
                    Text(last.message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let id = last.sessionID {
                        Button("Open") { open(sessionID: id) }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                    }
                }
                Spacer(minLength: 4)
                // Only the launch buttons wait for a prompt: the last launch's "Open" works with the field empty.
                Group {
                    Button("Run as Goal") { launch(goal: true) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .controlSize(.small)
                        .help("Start it as /goal: the agent keeps working until it's done (⌘Return)")
                    Button("Start") { launch(goal: false) }
                        .keyboardShortcut(.defaultAction)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .help("Start an agent in the background (Return)")
                }
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var micButton: some View {
        let listening = TrayDictation.provider?.isListening ?? false
        return Button {
            if listening || dictationBase != nil { stopDictation() } else { startDictation() }
        } label: {
            Image(systemName: listening ? "mic.fill" : "mic")
                .foregroundStyle(listening ? Theme.errorTint : .secondary)
        }
        .buttonStyle(.plain)
        .help(listening ? "Stop dictating" : "Dictate the task")
        .accessibilityLabel(listening ? "Stop dictating" : "Dictate")
    }

    private func startDictation() {
        guard let provider = TrayDictation.provider else { return }
        let base = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        dictationBase = base
        provider.startDictation { heard in
            prompt = base.isEmpty ? heard : base + " " + heard
        }
    }

    private func stopDictation() {
        TrayDictation.provider?.stopDictation()
        dictationBase = nil
    }

    private func launch(goal: Bool) {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Date().timeIntervalSince(lastLaunchAt) > 0.5 else { return }
        lastLaunchAt = Date()
        if dictationBase != nil { stopDictation() }
        do {
            let request = try TrayDefaults.request(prompt: prompt, project: projectPath, mode: mode, goal: goal,
                                                   projects: projects)
            switch model.launchAgent(request) {
            case .started(let session):
                let projectName = session.isAgent ? nil : session.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
                lastLaunch = (session.id, LaunchReplies.started(request, projectName: projectName), false)
                prompt = ""
                // Show it in the list straight away rather than at the next throttled refresh.
                registry.refresh()
            case .failed(let why):
                lastLaunch = (nil, why, true)
            }
        } catch {
            lastLaunch = (nil, error.message, true)
        }
    }

    private func open(sessionID: String) {
        model.reveal(sessionID: sessionID)
        MainWindow.open()
    }

    // MARK: Agents

    private var agents: some View {
        let list = registry.agents
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(list.isEmpty ? "ACTIVE AGENTS" : "ACTIVE AGENTS · \(list.count)")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                Spacer()
                if !list.isEmpty {
                    Button("Stop All") { model.stopAll() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.errorTint)
                        .help("Stop every agent, the queue included")
                }
            }
            .padding(.horizontal, 8)
            if list.isEmpty {
                Text("Nothing is working right now")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
            } else if list.count > 6 {
                ScrollView {
                    agentRows(list)
                }
                .frame(height: 170)
            } else {
                agentRows(list)
            }
        }
    }

    private func agentRows(_ list: [ActiveAgent]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(list) { agent in
                ActiveAgentRow(agent: agent, onOpen: { MainWindow.open() })
            }
        }
    }

    // MARK: Queue

    private var queue: some View {
        let stats = model.transport.queue.stats()
        let running = model.transport.queueRunningNow
        return HStack(spacing: 8) {
            Image(systemName: running ? "play.circle.fill" : "list.bullet.rectangle")
                .foregroundStyle(running ? Theme.accent : .secondary)
                .font(.system(size: 12))
            Text("Queue: \(stats.queued) waiting · \(stats.completed) done")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            if running {
                Button("Stop") { model.transport.stopQueue() }
                    .controlSize(.small)
            } else if stats.queued > 0 {
                Button("Start") { model.transport.startQueue() }
                    .controlSize(.small)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 2) {
            footerButton("Open \(AppIdentity.name)", systemImage: "macwindow") { MainWindow.open() }
            footerButton("Settings…", systemImage: "gearshape") {
                model.showSettings = true
                MainWindow.open()
            }
            Spacer()
            if model.apiServerRunning {
                Text("API :\(model.apiServerPort ?? model.config.apiServerPort)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .help("The local API server is running")
            }
            footerButton("Quit", systemImage: "power") { NSApp.terminate(nil) }
        }
    }

    private func footerButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }
}

/// Says when the launcher's panel opens (becomes key) and closes (stops being key), so the agents list follows the
/// chats only while it can be seen.
private struct TrayWindowObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var tokens: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach { NotificationCenter.default.removeObserver($0) }
            tokens = []
            guard let window else { return }
            // Already key (shown before this view joined it): say so after this layout pass, not during it.
            if window.isKeyWindow {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { if self?.window?.isKeyWindow == true { self?.onChange?(true) } }
                }
            }
            for (name, visible) in [(NSWindow.didBecomeKeyNotification, true), (NSWindow.didResignKeyNotification, false)] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onChange?(visible) }
                })
            }
        }
    }
}
