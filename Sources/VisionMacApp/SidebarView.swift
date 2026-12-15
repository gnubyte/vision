import SwiftUI
import AppKit
import VisionHarnessCore

/// The left side: a big New Chat, search, then chats under collapsible
/// projects, or newest-first with one click. Agent mode lists its threads and
/// Guardian's people instead.
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: String?
    @State private var renameText = ""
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
            navigation
                .padding(.horizontal, 6)
                .padding(.top, 6)
            // Everything working right now, in every mode, with a stop for each.
            ActiveAgentsPanel()
                .padding(.horizontal, 6)
            if !isAgentMode { sortPicker.padding(.horizontal, 10).padding(.top, 8) }
            // A line under the buttons, so a list scrolled part-way reads as scrolled, not as tucked under them.
            Divider().padding(.top, 8)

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
            // Rows scrolled past the top stay out from under the buttons above the list.
            .clipped()
        }
        .safeAreaInset(edge: .bottom) { footer }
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
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            navRow("Open Folder…", icon: "folder.badge.plus") { model.chooseProject() }
            navRow("Prompt History", icon: "clock.arrow.circlepath", count: model.transport.promptHistory.count) {
                model.openPromptHistory(chatID: nil)
            }
            navRow("Chat Archive", icon: "archivebox", count: transport.archive.chats.count) { model.showArchive = true }
            navRow("Memory & Skills", icon: "brain") { model.showMemoryAndSkills = true }
        }
    }

    private func navRow(_ title: String, icon: String, count: Int = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 12)).frame(width: 18).foregroundStyle(.secondary)
                Text(title).font(.system(size: 12))
                Spacer()
                if count > 0 {
                    Text("\(count)").font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var sortPicker: some View {
        Picker("Show chats", selection: Binding(get: { config.sidebarByRecent }, set: { config.sidebarByRecent = $0 })) {
            Text("Projects").tag(false)
            Text("Recent").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .help("Group chats under their projects, or list them newest first")
    }

    // MARK: Which chats

    /// Chat mode and code mode keep separate histories: chat is the
    /// conversation list (ChatGPT-style, including no-project chats), code is
    /// project work. Agent mode has its own list above.
    private var chats: [SessionVM] {
        transport.sessions.filter { !$0.isAgent && matches($0) && bucketMatches($0) }
    }

    private func bucketMatches(_ session: SessionVM) -> Bool {
        switch model.mode {
        case .chat: return session.historyBucket == .chat || session.isPlain
        case .code: return session.historyBucket == .code
        default: return true
        }
    }

    private func matches(_ session: SessionVM) -> Bool {
        ModelSearch.matches(query: query, fields: [session.title, session.projectName ?? "", session.worktree?.branch ?? ""])
    }

    private static func newestFirst(_ a: SessionVM, _ b: SessionVM) -> Bool {
        if a.running != b.running { return a.running }
        return a.updatedAt > b.updatedAt
    }

    // MARK: By project

    private struct ProjectGroup: Identifiable {
        let id: String
        let url: URL?
        var name: String { url?.lastPathComponent ?? "Without a Project" }
        var chats: [SessionVM]
    }

    /// Projects with the latest activity first; opened projects with no chats after them.
    private var groups: [ProjectGroup] {
        var byPath: [String: [SessionVM]] = [:]
        // Standardized, so a path through a symlink can't make a second group.
        let key: (String) -> String = { URL(fileURLWithPath: $0).standardizedFileURL.path }
        for chat in chats { byPath[chat.projectPath.map(key) ?? "", default: []].append(chat) }
        var groups = byPath.map { path, chats in
            ProjectGroup(id: path, url: path.isEmpty ? nil : URL(fileURLWithPath: path),
                         chats: chats.sorted(by: Self.newestFirst))
        }
        groups.sort { a, b in
            guard let first = a.chats.first, let second = b.chats.first else { return false }
            return Self.newestFirst(first, second)
        }
        if query.isEmpty {
            for url in config.liveRecentProjects where byPath[key(url.path)] == nil {
                groups.append(ProjectGroup(id: key(url.path), url: url, chats: []))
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
        ForEach(groups) { group in
            ProjectHeader(url: group.url, name: group.name, count: group.chats.count,
                          isCurrent: group.url != nil && group.url?.standardizedFileURL == model.project?.standardizedFileURL,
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
        let sorted = chats.sorted(by: Self.newestFirst)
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
            ForEach(threads.sorted(by: Self.threadOrder)) { session in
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

    /// The main thread on top, then people, newest first.
    private static func threadOrder(_ a: SessionVM, _ b: SessionVM) -> Bool {
        if (a.person == nil) != (b.person == nil) { return a.person == nil }
        return a.updatedAt > b.updatedAt
    }

    // MARK: Rows

    private func row(_ session: SessionVM, showProject: Bool = false) -> some View {
        SessionRow(session: session, showProject: showProject,
                   isRenaming: renaming == session.id,
                   renameText: $renameText,
                   commitRename: { commitRename(session) })
            .tag(session.id)
            .contextMenu { menu(for: session) }
    }

    @ViewBuilder
    private func menu(for session: SessionVM) -> some View {
        Button("Rename…") {
            renameText = session.title
            renaming = session.id
        }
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

    private func commitRename(_ session: SessionVM) {
        let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { transport.renameSession(session.id, to: title) }
        renaming = nil
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if let email = model.guardian.accountEmail {
                    Image(systemName: "shield.lefthalf.filled").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(email).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button {
                    model.showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Settings (⌘,)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }
}

/// The big green button, top left. The arrow beside it offers a worktree.
private struct NewChatButton: View {
    @Environment(AppModel.self) private var model

    private static let green = Color(red: 0.11, green: 0.66, blue: 0.33)

    var body: some View {
        HStack(spacing: 1) {
            Button {
                let session = model.newChat()
                model.select(session.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: model.mode == .agent ? "brain.head.profile" : "plus.bubble.fill")
                        .font(.system(size: 16, weight: .semibold))
                    Text(model.mode == .agent ? "New Thread" : "New Chat")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 38)
                .frame(maxWidth: .infinity)
                .background(Self.green)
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
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 38)
                        .background(Self.green)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 32, height: 38)
                .background(Self.green)
                .help("More ways to start a chat")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: Self.green.opacity(0.35), radius: 4, y: 1)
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
        HStack(spacing: 5) {
            Button(action: toggle) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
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

private struct SessionRow: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM
    var showProject = false
    let isRenaming: Bool
    @Binding var renameText: String
    let commitRename: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            icon
            VStack(alignment: .leading, spacing: 1) {
                if isRenaming {
                    TextField("Title", text: $renameText, onCommit: commitRename)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                } else {
                    Text(session.title)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                HStack(spacing: 4) {
                    if showProject, let project = session.projectName {
                        Text(project)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        Text("·").font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    if let started = TranscriptStamp.known(session.startedAt) {
                        let stamp = SessionRowStamp.of(started)
                        Text(stamp.short)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .help("Started \(stamp.full)")
                        Text("·").font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    Text(session.updatedAt.relativeLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 0)

            if session.running {
                Button {
                    model.transport.stopSession(session.id)
                } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.errorTint)
                .help("Stop this agent")
            }
        }
        .padding(.vertical, 2)
        .padding(.leading, session.isAgent || showProject ? 0 : 12)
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
            ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12)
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
            Circle().fill(Color.accentColor.opacity(0.25))
            Text(initials).font(.system(size: size * 0.42, weight: .semibold))
        }
    }
}

/// A chat's start time as its sidebar row shows it, formatted once: the sidebar redraws every row whenever any chat
/// changes, and a chat's start never moves.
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
