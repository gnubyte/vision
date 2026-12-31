import SwiftUI
import AppKit
import VisionHarnessCore

/// The left side: a big New Chat, search, then chats under collapsible
/// projects, or newest-first with one click. Agent mode lists its threads and
/// Guardian's people instead.
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: String?
    /// The chat whose deletion is waiting for "Delete".
    @State private var deleting: SessionVM?
    @State private var search = ""
    /// `search`, a moment after typing stops.
    @State private var query = ""

    private var transport: AppTransport { model.transport }
    private var config: AppConfig { model.config }
    private var isAgentMode: Bool { model.mode == .agent }

    var body: some View {
        VStack(spacing: 0) {
            NewChatButton()
                .padding(.horizontal, 10)
                .padding(.top, 8)
            searchField
                .padding(.horizontal, 10)
                .padding(.top, 8)
            // Everything working right now, in every mode, with a stop for each.
            ActiveAgentsPanel()
                .padding(.horizontal, 6)
                .padding(.top, 4)
            // A line under the buttons, so a list scrolled part-way reads as scrolled, not as tucked under them.
            Divider().padding(.top, 4)

            List(selection: Binding(
                get: { transport.selectedID },
                set: { model.select($0) }
            )) {
                if isAgentMode {
                    agentList
                } else if config.sidebarByRecent {
                    recentList
                } else {
                    projectList
                }
            }
            .listStyle(.sidebar)
            // A colour theme with its own sidebar fill shows it behind the rows (the default keeps the translucency).
            .scrollContentBackground(ThemeStore.current.sidebar == nil ? .automatic : .hidden)
            // Rows scrolled past the top stay out from under the buttons above the list.
            .clipped()
        }
        .safeAreaInset(edge: .bottom) { footer }
        .background {
            if ThemeStore.current.sidebar != nil {
                Theme.themed(\.sidebarOrCanvas).ignoresSafeArea()
            }
        }
        .confirmationDialog("Delete “\(deleting?.title ?? "this chat")”?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let session = deleting { transport.deleteSession(session.id) }
                deleting = nil
            }
            if let session = deleting, !session.running {
                Button("Archive Instead") {
                    transport.archiveSession(session.id, reason: "Archived from the sidebar")
                    deleting = nil
                }
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text(deleting.map(deleteMessage) ?? "")
        }
        .task(id: search) {
            try? await Task.sleep(nanoseconds: 180_000_000)
            if !Task.isCancelled { query = search }
        }
    }

    // MARK: Top

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
            TextField("Search chats", text: $search)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !search.isEmpty {
                Button { search = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
            }
            if !isAgentMode { sortMenu }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }

    /// Projects or Recent: a small menu at the end of the search field rather than a row of its own.
    private var sortMenu: some View {
        Menu {
            Picker("Show Chats", selection: Binding(get: { config.sidebarByRecent }, set: { config.sidebarByRecent = $0 })) {
                Label("By Project", systemImage: "folder").tag(false)
                Label("Most Recent", systemImage: "clock").tag(true)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: config.sidebarByRecent ? "clock" : "folder")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(config.sidebarByRecent ? "Chats newest first — or group them under their projects"
                                     : "Chats grouped under their projects — or list them newest first")
        .accessibilityLabel("Show chats by project or most recent")
    }

    // MARK: Which chats

    /// Chat mode and code mode keep separate histories: chat is the
    /// conversation list (ChatGPT-style, including no-project chats), code is
    /// project work. Agent mode has its own list above.
    ///
    /// Working chats first, then the rest in the transport's order (newest first as of each one's last finished
    /// turn). Nothing here reads `updatedAt`: it changes with every tool call in every chat, and reading it made
    /// the whole sidebar re-sort (and running rows trade places under the pointer) several times a second while
    /// agents worked in the background. Only a row's own label reads it.
    private var chats: [SessionVM] {
        SidebarLayout.runningFirst(transport.sessions.filter { !$0.isAgent && bucketMatches($0) && matches($0) },
                                   isRunning: { $0.running })
    }

    private func bucketMatches(_ session: SessionVM) -> Bool {
        switch model.mode {
        case .chat: return session.historyBucket == .chat || session.isPlain
        case .code: return session.historyBucket == .code
        default: return true
        }
    }

    private func matches(_ session: SessionVM) -> Bool {
        // (No search: nothing to read — a title changing then doesn't redraw the list, only its row.)
        guard !query.isEmpty else { return true }
        return ModelSearch.matches(query: query, fields: [session.title, session.projectName ?? "", session.worktree?.branch ?? ""])
    }

    // MARK: By project

    private struct ProjectGroup: Identifiable {
        let id: String
        let url: URL?
        var name: String { url?.lastPathComponent ?? "Without a Project" }
        var chats: [SessionVM]
    }

    /// Projects in the order of their first chat (so a project with a working chat comes first); opened projects
    /// with no chats after them.
    private var groups: [ProjectGroup] {
        let grouped = SidebarLayout.grouped(chats, key: { $0.projectKey })
        var groups = grouped.map { group in
            ProjectGroup(id: group.key, url: group.key.isEmpty ? nil : URL(fileURLWithPath: group.key), chats: group.items)
        }
        if query.isEmpty {
            let present = Set(grouped.map(\.key))
            for url in LiveRecentProjects.urls(config.recentProjects) {
                let key = url.standardizedFileURL.path
                if !present.contains(key) { groups.append(ProjectGroup(id: key, url: url, chats: [])) }
            }
        }
        return groups
    }

    @ViewBuilder
    private var projectList: some View {
        let groups = groups
        if groups.isEmpty {
            Text(query.isEmpty ? "No chats yet" : "No chats match")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        let current = model.project?.standardizedFileURL.path
        ForEach(groups) { group in
            ProjectHeader(url: group.url, name: group.name, count: group.chats.count,
                          isCurrent: group.url != nil && group.id == current,
                          isExpanded: isExpanded(group), toggle: { toggle(group) })
            if isExpanded(group) {
                ForEach(group.chats) { session in
                    row(session)
                }
            }
        }
    }

    private func isExpanded(_ group: ProjectGroup) -> Bool {
        !query.isEmpty || !config.sidebarCollapsed.contains(group.id)
    }

    private func toggle(_ group: ProjectGroup) {
        if config.sidebarCollapsed.contains(group.id) {
            config.sidebarCollapsed.remove(group.id)
        } else {
            config.sidebarCollapsed.insert(group.id)
        }
    }

    // MARK: Most recent

    @ViewBuilder
    private var recentList: some View {
        let sorted = chats
        if sorted.isEmpty {
            Text(query.isEmpty ? "No chats yet" : "No chats match")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        ForEach(sorted) { session in
            row(session, showProject: true)
        }
    }

    // MARK: Agent mode

    @ViewBuilder
    private var agentList: some View {
        let threads = transport.sessions.filter { $0.isAgent && matches($0) }
        Section("Threads") {
            // The main thread on top, then people (in the transport's newest-first order).
            ForEach(SidebarLayout.runningFirst(threads, isRunning: { $0.person == nil })) { session in
                row(session)
            }
        }
        let people = model.guardianPeople.filter { person in
            !threads.contains { $0.person?.id == person.id }
                && ModelSearch.matches(query: query, fields: [person.displayName, person.title ?? ""])
        }
        if !people.isEmpty {
            Section("People in Guardian") {
                ForEach(people) { person in
                    Button {
                        model.openThread(with: person)
                    } label: {
                        HStack(spacing: 7) {
                            PersonAvatar(person: person, size: 18)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(person.displayName).font(.system(size: 12)).lineLimit(1)
                                if let title = person.title {
                                    Text(title).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Rows

    private func row(_ session: SessionVM, showProject: Bool = false) -> some View {
        // Equatable: when the list itself changes, rows whose inputs didn't are left alone (the rename closure is
        // new every pass and would otherwise redraw them all). What a row shows of its chat it watches itself.
        SessionRow(session: session, showProject: showProject,
                   isSelected: transport.selectedID == session.id,
                   isRenaming: renaming == session.id,
                   commitRename: commitRename)
            .equatable()
            .tag(session.id)
            .contextMenu { menu(for: session) }
    }

    @ViewBuilder
    private func menu(for session: SessionVM) -> some View {
        Button("Rename…") { renaming = session.id }
        // The model names the chat from what it is about now; the title then keeps up with the chat again.
        Button("Rename with AI") { transport.renameWithAI(session.id) }
            .disabled(session.person != nil)
        if session.running {
            Button("Stop Agent") { transport.stopSession(session.id) }
        }
        Button("Add Folder to This Chat…") { model.addFolder(to: session) }
        if model.guardian.isSignedIn {
            Button("Send to Guardian…") { model.sendingToGuardian = session }
        }
        if let cwd = session.workspaceURL, !session.isAgent {
            Button("Reveal Project in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([cwd])
            }
        } else if !session.isAgent {
            Button("Reveal Chat Folder in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([transport.scratchFolder(for: session, create: true)])
            }
        }
        Divider()
        if session.worktree != nil {
            // Archiving alone would strand the worktree; finishing deals with it.
            Button("Finish Worktree…") { model.finishingWorktree = session }
                .disabled(session.running)
            if model.transport.worktreePreferences.cleanUpWhenArchived {
                // Removes the worktree only when it holds nothing unmerged; otherwise Finish… opens.
                Button("Archive") { model.archiveWorktreeChat(session) }
                    .disabled(session.running)
            }
        } else {
            Button("Archive") { transport.archiveSession(session.id, reason: "Archived from the sidebar") }
                .disabled(session.running)
            // Deleting is for good (and takes a chat's own folder with it): it asks first.
            Button("Delete…", role: .destructive) { deleting = session }
        }
    }

    /// What deleting `session` takes with it, for the confirmation.
    private func deleteMessage(_ session: SessionVM) -> String {
        var parts = ["The conversation is deleted for good."]
        if session.running { parts.append("The agent is still working in it and will be stopped.") }
        if session.isPlain, !session.isAgent {
            parts.append("Its own folder goes too, with any files the agent made there.")
        }
        parts.append("Archive keeps it out of the sidebar and lets you restore it later.")
        return parts.joined(separator: " ")
    }

    private func commitRename(_ session: SessionVM, _ text: String) {
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { transport.renameSession(session.id, to: title) }
        renaming = nil
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if let email = model.guardian.accountEmail {
                    Image(systemName: "shield.lefthalf.filled").font(.system(size: 11)).foregroundStyle(.secondary)
                        .help("Signed in to Guardian as \(email)")
                    Text(email).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .layoutPriority(-1)
                }
                Spacer(minLength: 0)
                // What used to be four rows above the chats; each is also in the menus (and most have a key).
                footerButton("folder.badge.plus", help: "Open a project folder (⌘O)") { model.chooseProject() }
                footerButton("clock.arrow.circlepath", help: "Prompt history (⌃⌘P)") { model.openPromptHistory(chatID: nil) }
                footerButton("archivebox", help: "Chat archive") { model.showArchive = true }
                footerButton("brain", help: "Memory & skills (⇧⌘M)") { model.showMemoryAndSkills = true }
                footerButton("gearshape", help: "Settings (⌘,)") { model.showSettings = true }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func footerButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The New Chat button, top left, in the app's accent. The arrow beside it offers a worktree.
private struct NewChatButton: View {
    @Environment(AppModel.self) private var model

    private static let height: CGFloat = 32

    var body: some View {
        HStack(spacing: 1) {
            Button {
                let session = model.newChat()
                model.select(session.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: model.mode == .agent ? "brain.head.profile" : "plus.bubble.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text(model.mode == .agent ? "New Thread" : "New Chat")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 12)
                .frame(height: Self.height)
                .frame(maxWidth: .infinity)
                .background(Theme.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New chat (⌘N)")

            if model.mode != .agent {
                Menu {
                    Button("New Chat") { model.select(model.newChat().id) }
                    Button("New Chat Without a Project") { model.select(model.newPlainChat().id) }
                    Button("New Chat in a Worktree…") { model.requestWorktreeChat() }
                        .disabled(model.project == nil)
                    UseWorktreesMenuToggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 30, height: Self.height)
                        .background(Theme.accent)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 30, height: Self.height)
                .background(Theme.accent)
                .help("More ways to start a chat")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
        // Whether the project is a git repository, for the menu's "Use Worktrees" checkbox (git, in the background).
        .task(id: model.worktreeChoiceFolder) {
            if let folder = model.worktreeChoiceFolder { await model.transport.worktreePreferences.resolve(folder) }
        }
    }
}

/// One project's row: folds its chats, starts a new one.
private struct ProjectHeader: View {
    @Environment(AppModel.self) private var model
    let url: URL?
    let name: String
    let count: Int
    let isCurrent: Bool
    let isExpanded: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: SidebarLayout.chevronSpacing) {
            Button {
                // Selecting a project is also focusing it: New Chat and the Code file tree must not stay in the
                // previously opened project. Reopening the same root is a no-op for editors and terminals.
                if let url { model.openProject(url, activateSession: false) }
                toggle()
            } label: {
                HStack(spacing: SidebarLayout.chevronSpacing) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: SidebarLayout.chevronWidth)
                    Image(systemName: isCurrent ? "folder.fill" : "folder")
                        .font(.system(size: 11))
                        .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    Text(name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if !isExpanded && count > 0 {
                        Text("\(count)").font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if hovering, let url {
                Button {
                    model.openProject(url, activateSession: false)
                    model.select(model.newChat().id)
                } label: {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("New chat in \(name)")
            }
        }
        .padding(.top, 4)
        .onHover { hovering = $0 }
        .help(url?.path ?? "Chats with no project folder")
        .contextMenu {
            if let url {
                Button("New Chat") {
                    model.openProject(url, activateSession: false)
                    model.select(model.newChat().id)
                }
                Button("New Chat in a Worktree…") { model.requestWorktreeChat(project: url) }
                Divider()
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.path, forType: .string)
                }
                if count == 0 {
                    Divider()
                    Button("Remove from List") { model.forgetProject(url) }
                }
            }
        }
    }
}

/// One chat in the list. It watches only what it shows of its chat — so a chat working in the background redraws
/// its own row, not the list — and is `Equatable` on what the list hands it.
private struct SessionRow: View, Equatable {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    var showProject = false
    let isSelected: Bool
    let isRenaming: Bool
    let commitRename: (SessionVM, String) -> Void
    @State private var draft = ""
    @State private var hovering = false

    nonisolated static func == (a: SessionRow, b: SessionRow) -> Bool {
        a.session === b.session && a.showProject == b.showProject && a.isSelected == b.isSelected
            && a.isRenaming == b.isRenaming
    }

    var body: some View {
        HStack(spacing: 7) {
            icon
            VStack(alignment: .leading, spacing: 1) {
                if isRenaming {
                    TextField("Title", text: $draft, onCommit: { commitRename(session, draft) })
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onAppear { draft = session.title }
                } else {
                    Text(session.title)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                meta
            }

            Spacer(minLength: 0)

            // Stopping is a hover (or the open chat) away: a column of red buttons beside every working chat was
            // noise, and one sat right next to the click that opens the chat.
            if session.running, hovering || isSelected {
                Button {
                    model.transport.stopSession(session.id)
                } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.errorTint)
                .help("Stop this agent")
                .accessibilityLabel("Stop this agent")
            }
        }
        .padding(.vertical, 2)
        .padding(.leading, session.isAgent || showProject ? 0 : SidebarLayout.treeIndent)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // VoiceOver can't hover: the stop is an action of the row while the chat works.
        .accessibilityActions {
            if session.running {
                Button("Stop this agent") { model.transport.stopSession(session.id) }
            }
        }
        .help(startedHelp)
    }

    /// "project · 5m ago" on one line: the project gives way first, the time never wraps.
    private var meta: some View {
        HStack(spacing: 4) {
            if showProject, let project = session.projectName {
                Text(project)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Text("·").foregroundStyle(.tertiary)
            }
            // Ticks once a minute by itself, so "just now" doesn't wait for something else to redraw the list.
            TimelineView(.everyMinute) { context in
                Text(SidebarLayout.relativeLabel(session.updatedAt, now: context.date))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .layoutPriority(1)
        }
        .font(.system(size: 10))
        .lineLimit(1)
    }

    /// When the chat began (the row used to say it beside the update time; now it's here).
    private var startedHelp: String {
        guard let started = TranscriptStamp.known(session.startedAt) else { return "" }
        return "Started \(SessionRowStamp.of(started).full)"
    }

    @ViewBuilder
    private var icon: some View {
        if !session.pendingGates.isEmpty {
            // Waiting on a yes or no: not the same as working, and easy to miss in a chat that isn't open.
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.noticeTint)
                .frame(width: 12)
                .help("Waiting for your permission")
                .accessibilityLabel("Waiting for your permission")
        } else if session.running {
            // A still dot rather than a spinner: with several agents working the list was a column of them. The
            // Active Agents list above keeps the live detail.
            Circle()
                .fill(Theme.accent)
                .frame(width: 6, height: 6)
                .frame(width: 12)
                .help("Working")
                .accessibilityLabel("Working")
        } else if let person = session.person {
            PersonAvatar(person: person, size: 16)
        } else {
            Image(systemName: session.isAgent ? "brain.head.profile"
                  : session.worktree != nil ? "arrow.triangle.branch" : "bubble.left")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 12)
                .help(session.worktree.map { "In worktree branch \($0.branch)" } ?? "")
        }
    }
}

/// A person's picture when it's a usable address, otherwise their initials.
struct PersonAvatar: View {
    let person: GuardianPerson
    let size: CGFloat

    private var initials: String {
        person.displayName.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    var body: some View {
        Group {
            if let raw = person.avatarUrl, raw.hasPrefix("https://"), let url = URL(string: raw) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    placeholder
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var placeholder: some View {
        ZStack {
            Circle().fill(Theme.accent.opacity(0.25))
            Text(initials).font(.system(size: size * 0.42, weight: .semibold))
        }
    }
}

/// A chat's start time as its sidebar row's tooltip shows it, formatted once: a chat's start never moves.
private enum SessionRowStamp {
    struct Stamp: Sendable { let short: String; let full: String }
    private static let cache = BoundedCache<String, Stamp>(capacity: 2_048)

    static func of(_ date: Date) -> Stamp {
        // (The time zone is in the key: moving to another one shows the times anew.)
        cache.value(for: "\(date.timeIntervalSinceReferenceDate)|\(TimeZone.current.identifier)") {
            Stamp(short: TranscriptStamp.short(date), full: TranscriptStamp.full(date))
        }
    }
}

/// The sidebar's ordering and labels, apart from the views so they can be checked on their own.
enum SidebarLayout {
    /// The project header's chevron column and the gap after it; a chat row under a project is indented by both,
    /// so its icon lines up under the folder icon.
    static let chevronWidth: CGFloat = 12
    static let chevronSpacing: CGFloat = 5
    static let treeIndent: CGFloat = chevronWidth + chevronSpacing

    /// The items for which `isRunning` holds first, each part keeping its order (a stable partition): a working
    /// chat comes to the top without the working ones trading places among themselves.
    static func runningFirst<T>(_ items: [T], isRunning: (T) -> Bool) -> [T] {
        var running: [T] = []
        var rest: [T] = []
        for item in items {
            if isRunning(item) { running.append(item) } else { rest.append(item) }
        }
        return running + rest
    }

    /// The items grouped by `key`, groups in the order their first item comes, items in their order.
    static func grouped<T>(_ items: [T], key: (T) -> String) -> [(key: String, items: [T])] {
        var order: [String] = []
        var byKey: [String: [T]] = [:]
        for item in items {
            let k = key(item)
            if byKey[k] == nil { order.append(k) }
            byKey[k, default: []].append(item)
        }
        return order.map { ($0, byKey[$0] ?? []) }
    }

    /// "just now", "2m ago", "yesterday", "3 Dec".
    @MainActor
    static func relativeLabel(_ date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        if seconds < 172_800 { return "yesterday" }
        return dayFormatter.string(from: date)
    }

    @MainActor private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM"
        return f
    }()
}

/// The recent projects still on disk, checked at most every few seconds rather than on every sidebar pass (a
/// folder on a slow or disconnected volume can block a `fileExists`).
@MainActor
enum LiveRecentProjects {
    private static var cached: (paths: [String], urls: [URL], at: Date)?
    static let maxAge: TimeInterval = 15

    static func urls(_ paths: [String], now: Date = .now) -> [URL] {
        if let cached, cached.paths == paths, now.timeIntervalSince(cached.at) < maxAge { return cached.urls }
        let urls = paths.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        cached = (paths, urls, now)
        return urls
    }
}
