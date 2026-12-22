import SwiftUI
import VisionHarnessCore

/// Settings ▸ Guardian: sign in with the guardian.503cm.com login, and the
/// syncs that follow from it — prompts (automatic on submit), skills both
/// ways, chats exported and imported, code projects uploaded to the account's
/// repo store.
struct GuardianSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var address = GuardianService.defaultURL
    @State private var email = ""
    @State private var password = ""
    @State private var twoFactorCode = ""
    @State private var signingIn = false
    /// The last action's outcome, shown once, beside the action that produced it.
    @State private var status: String?
    @State private var statusArea: Area = .account
    @State private var isSyncingSkills = false
    @State private var isDepositing = false
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var isUploading = false

    /// Where a status line belongs.
    private enum Area { case account, skills, chats, code }

    var body: some View {
        let guardian = model.guardian
        Form {
            Section("Account") {
                if guardian.isSignedIn {
                    HStack {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.successTint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Signed in as \(guardian.accountEmail ?? "")")
                            Text("Prompts you send in chats sync to Guardian's history automatically.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Sign Out", role: .destructive) {
                            guardian.signOut()
                            status = nil
                        }
                    }
                } else if guardian.pendingTwoFactorChallenge != nil {
                    // A sign-in is waiting on the authenticator code.
                    TextField("Email", text: $email)
                        .autocorrectionDisabled()
                    HStack {
                        TextField("6-digit code", text: $twoFactorCode)
                            .autocorrectionDisabled()
                            .onSubmit { Task { await submitTwoFactor() } }
                        Button {
                            Task { await submitTwoFactor() }
                        } label: {
                            if signingIn { ProgressView().controlSize(.small) } else { Text("Verify") }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(signingIn || twoFactorCode.count != 6)
                        statusLine(.account)
                    }
                    Text("Enter the 6-digit code from your authenticator app. Codes rotate every 30 seconds.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Start over") {
                        guardian.cancelTwoFactor()
                        twoFactorCode = ""
                        status = nil
                    }
                    .font(.caption)
                } else {
                    TextField("Guardian address", text: $address)
                        .autocorrectionDisabled()
                    TextField("Email", text: $email)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                    HStack {
                        Button {
                            signingIn = true
                            status = nil
                            Task {
                                let ok = await guardian.signIn(address: address, email: email, password: password)
                                signingIn = false
                                report(ok ? "Signed in." : (guardian.lastError ?? "Sign-in failed."), in: .account)
                                if ok { password = "" }
                            }
                        } label: {
                            if signingIn { ProgressView().controlSize(.small) } else { Text("Sign In") }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(signingIn || email.isEmpty || password.isEmpty)
                        statusLine(.account)
                    }
                    Text("Your password is exchanged for a session token and never stored — the token lives in your Keychain and calls only guardian endpoints you sign in to.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if guardian.isSignedIn {
                signedInSections
            } else {
                Section {
                    Text("Signing in also lets you import and deposit skills, export and import chats, and upload code projects to your account.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The syncs that need an account.
    @ViewBuilder private var signedInSections: some View {
        Section("Skills") {
            HStack {
                busyButton("Import skills from Guardian", busy: isSyncingSkills) {
                    isSyncingSkills = true
                    Task {
                        await syncSkillsDown()
                        isSyncingSkills = false
                    }
                }
                busyButton("Deposit this project's skills", busy: isDepositing) {
                    isDepositing = true
                    Task {
                        await depositSkills()
                        isDepositing = false
                    }
                }
                .disabled(model.project == nil)
                statusLine(.skills)
            }
            Text("A skill imported here is a copy; depositing publishes the project's .vision/skills to the account, where any Vision harness can take it.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("Chats") {
            HStack {
                busyButton("Export all chats to Guardian", busy: isExporting) {
                    isExporting = true
                    Task { await exportChats() }
                }
                busyButton("Import a chat from Guardian…", busy: isImporting) {
                    isImporting = true
                    Task { await importChats() }
                }
                statusLine(.chats)
            }
            Text("Exported chats appear in Guardian under your account; importing them back restores them into this app's chat list.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("Code projects") {
            HStack {
                busyButton("Upload the open project to Guardian", busy: isUploading) {
                    isUploading = true
                    Task {
                        await uploadProject()
                        isUploading = false
                    }
                }
                .disabled(model.project == nil)
                statusLine(.code)
            }
            Text("The project's text files go to your account's private repo store — Guardian's own place for code, whatever GitHub it may or may not have — from where the AI Coders module can be pointed at it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// A button that shows a spinner, and can't be pressed again, while its work runs.
    private func busyButton(_ title: String, busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if busy { ProgressView().controlSize(.small) } else { Text(title) }
        }
        .disabled(busy)
    }

    @ViewBuilder private func statusLine(_ area: Area) -> some View {
        if let status, statusArea == area {
            Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private func report(_ text: String, in area: Area) {
        status = text
        statusArea = area
    }

    private static func message(_ error: Error) -> String {
        (error as? GuardianError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: Actions

    /// The second half of a 2FA sign-in: verify the authenticator code.
    private func submitTwoFactor() async {
        guard !twoFactorCode.isEmpty else { return }
        signingIn = true
        status = nil
        let ok = await model.guardian.verifyTwoFactor(code: twoFactorCode)
        signingIn = false
        if ok {
            twoFactorCode = ""
            report("Signed in.", in: .account)
        } else {
            report(model.guardian.lastError ?? "That code didn't take — codes rotate every 30 seconds.", in: .account)
        }
    }

    private func syncSkillsDown() async {
        guard let client = model.guardian.client else { return }
        do {
            let remote = try await client.skills()
            let folder = model.transport.skillLocations.userSkills
            // The files are written off the main thread.
            let imported = try await Task.detached(priority: .userInitiated) {
                try Self.writeSkills(remote.map { ($0.name, $0.files) }, into: folder)
            }.value
            model.transport.refreshDrafts()
            report("Imported \(imported) skill\(imported == 1 ? "" : "s") from Guardian.", in: .skills)
        } catch {
            report(Self.message(error), in: .skills)
        }
    }

    /// Write skills (name, relative path → text) under a skills folder. Returns how many were written.
    nonisolated static func writeSkills(_ skills: [(name: String, files: [String: String])], into root: URL) throws -> Int {
        var imported = 0
        let fileManager = FileManager.default
        for skill in skills where !skill.name.isEmpty {
            let folder = root.appendingPathComponent(skill.name, isDirectory: true)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            for (path, text) in skill.files {
                let file = folder.appendingPathComponent(path)
                try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: file, atomically: true, encoding: .utf8)
            }
            imported += 1
        }
        return imported
    }

    private func depositSkills() async {
        guard let client = model.guardian.client, let project = model.project else { return }
        let folder = AppPaths.projectFolder(project, "skills")
        // Read off the main thread.
        let found = await Task.detached(priority: .userInitiated) { Self.readSkills(in: folder) }.value
        guard let skills = found else {
            report("This project has no .vision/skills to deposit.", in: .skills)
            return
        }
        var deposited = 0
        for skill in skills {
            do {
                try await client.putSkill(name: skill.id, description: skill.description, files: skill.files)
                deposited += 1
            } catch {
                report(Self.message(error), in: .skills)
                return
            }
        }
        report("Deposited \(deposited) skill\(deposited == 1 ? "" : "s") to Guardian.", in: .skills)
    }

    struct LocalSkill: Sendable {
        var id: String
        var description: String
        var files: [String: String]
    }

    /// The skill folders under `folder`, each with its text files; nil when the folder can't be listed.
    nonisolated static func readSkills(in folder: URL) -> [LocalSkill]? {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        var skills: [LocalSkill] = []
        for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let skillID = entry.lastPathComponent
            var files: [String: String] = [:]
            if let enumerator = fileManager.enumerator(at: entry, includingPropertiesForKeys: nil) {
                while let next = enumerator.nextObject() {
                    guard let file = next as? URL,
                          let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                    files[String(file.path.dropFirst(entry.path.count + 1))] = text
                }
            }
            let description = (try? String(contentsOf: entry.appendingPathComponent("SKILL.md"), encoding: .utf8))?
                .split(separator: "\n").filter { $0.contains("description:") }.first.map { String($0) } ?? skillID
            skills.append(LocalSkill(id: skillID, description: description, files: files))
        }
        return skills
    }

    private func exportChats() async {
        defer { isExporting = false }
        guard let client = model.guardian.client else { return }
        // Loaded timelines only; unloaded chats export on their next open.
        let sessions = model.transport.sessions.filter(\.loaded)
        var exported = 0
        for vm in sessions {
            // The rows are snapshotted here; the JSON is encoded off the main thread.
            let chat = Self.chatPayload(vm)
            let payload = await Task.detached(priority: .userInitiated) { Self.encode(chat) }.value
            do {
                try await client.putChat(id: vm.id, title: vm.title, updatedAt: vm.updatedAt, payload: payload)
                exported += 1
            } catch {
                report(Self.message(error), in: .chats)
                return
            }
        }
        report("Exported \(exported) chat\(exported == 1 ? "" : "s") to Guardian.", in: .chats)
    }

    private func importChats() async {
        defer { isImporting = false }
        guard let client = model.guardian.client else { return }
        do {
            let remote = try await client.chats()
            report(remote.isEmpty
                ? "Guardian holds no exported chats yet."
                : "Guardian holds \(remote.count) chat\(remote.count == 1 ? "" : "s") — importing the 20 most recent.",
                in: .chats)
            for chat in remote.prefix(20) {
                let payload = try await client.chat(id: chat.id)
                Self.restoreChat(id: chat.id, title: chat.title, updatedAt: chat.updatedAt, payload: payload,
                                 transport: model.transport)
            }
            model.transport.reload()
        } catch {
            report(Self.message(error), in: .chats)
        }
    }

    private func uploadProject() async {
        guard let client = model.guardian.client, let project = model.project else { return }
        let files = await Task.detached(priority: .userInitiated) { Self.projectFiles(in: project) }.value
        do {
            try await client.putProject(name: project.lastPathComponent, files: files)
            report("Uploaded \(files.count) files from \(project.lastPathComponent) to Guardian.", in: .code)
        } catch {
            report(Self.message(error), in: .code)
        }
    }

    /// Folders an upload never goes into.
    nonisolated static let skippedFolders: Set<String> = ["node_modules", ".git", ".build", "dist", ".venv", "__pycache__", ".next"]
    nonisolated static let maxUploadFiles = 2_000
    nonisolated static let maxUploadBytes = 400_000

    /// A project's text files by relative path, for an upload: skipped folders aren't descended into, and files
    /// that aren't regular or are too big aren't read.
    nonisolated static func projectFiles(in project: URL) -> [String: String] {
        var files: [String: String] = [:]
        // From the resolved folder, so the paths the enumerator hands back start with it (/var vs /private/var).
        let base = project.resolvingSymlinksInPath()
        let root = base.path
        guard let enumerator = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]) else { return files }
        while let next = enumerator.nextObject() {
            guard let url = next as? URL else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                if skippedFolders.contains(url.lastPathComponent) { enumerator.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true, (values?.fileSize ?? 0) < maxUploadBytes,
                  let text = try? String(contentsOf: url, encoding: .utf8),
                  text.utf8.count < maxUploadBytes else { continue }
            let path = url.path.hasPrefix(root + "/") ? url.path : url.resolvingSymlinksInPath().path
            guard path.hasPrefix(root + "/") else { continue }
            files[String(path.dropFirst(root.count + 1))] = text
            if files.count >= maxUploadFiles { break }
        }
        return files
    }

    // MARK: Chat (de)serialization — the harness's own transcript rows

    /// One chat as Guardian stores it: the log rows plus the chat's title.
    static func chatJSON(_ vm: SessionVM) -> Data {
        encode(chatPayload(vm))
    }

    fileprivate nonisolated static func encode(_ chat: GuardianChatPayload) -> Data {
        (try? JSONEncoder().encode(chat)) ?? Data()
    }

    fileprivate static func chatPayload(_ vm: SessionVM) -> GuardianChatPayload {
        typealias Chat = GuardianChatPayload
        // (A message still waiting for the agent's next step isn't part of the chat yet: see `logRows`.)
        let rows = vm.entries.filter { $0.message?.steer != .waiting }.map { entry -> Chat.Row in
            switch entry.kind {
            case .message(let body):
                return .init(kind: body.role.rawValue, text: body.text, toolName: nil, argSummary: nil,
                             output: nil, isError: false, at: entry.at, stats: body.stats,
                             steered: body.steer != nil ? true : nil)
            case .tool(let tool):
                return .init(kind: "tool", text: tool.summary, toolName: tool.name, argSummary: tool.preview,
                             output: tool.output, isError: tool.isOk == false, at: entry.at,
                             edits: tool.edits.isEmpty ? nil : tool.edits)
            case .todos(let items):
                return .init(kind: "todos", text: items.map(\.content).joined(separator: "\n"), toolName: nil,
                             argSummary: nil, output: WorkPlan.stored(items), isError: false, at: entry.at)
            case .ticks(let ticks):
                return .init(kind: "ticks", text: "✓ \(ticks.line)", toolName: nil, argSummary: nil,
                             output: ticks.stored, isError: false, at: entry.at)
            case .compaction(let note):
                return .init(kind: "compaction", text: note.summary, toolName: nil, argSummary: "\(note.removed)",
                             output: nil, isError: false, at: entry.at)
            case .shots(let shots):
                return .init(kind: "shots", text: shots.goal, toolName: nil, argSummary: shots.subject,
                             output: shots.stored, isError: false, at: entry.at)
            }
        }
        return Chat(id: vm.id, title: vm.title, cwd: vm.cwd, rows: rows)
    }

    /// Restore an exported chat into the app's list.
    static func restoreChat(id: String, title: String, updatedAt: Date, payload: Data, transport: AppTransport) {
        typealias Chat = GuardianChatPayload
        guard let chat = try? JSONDecoder().decode(Chat.self, from: payload) else { return }
        let log = transport.log
        var entries: [ChatEntry] = []
        for row in chat.rows {
            let at = row.at
            switch row.kind {
            case "user":
                entries.append(ChatEntry(at: at, kind: .message(
                    .init(role: .user, text: row.text ?? "", steer: row.steered == true ? .read : nil))))
            case "assistant":
                entries.append(ChatEntry(at: at, kind: .message(
                    .init(role: .assistant, text: row.text ?? "", stats: row.stats))))
            case "notice": entries.append(ChatEntry(at: at, kind: .message(.init(role: .notice, text: row.text ?? ""))))
            case "error": entries.append(ChatEntry(at: at, kind: .message(.init(role: .error, text: row.text ?? ""))))
            case "tool":
                entries.append(ChatEntry(at: at, kind: .tool(.logged(name: row.toolName, preview: row.argSummary,
                                                                     summary: row.text, output: row.output,
                                                                     isOk: !row.isError, edits: row.edits ?? []))))
            case "todos":
                // (Older exports have the steps without their marks.)
                let words = row.text?.split(separator: "\n").map { TodoItem(id: UUID().uuidString, content: String($0)) }
                entries.append(ChatEntry(at: at, kind: .todos(WorkPlan.read(row.output) ?? words ?? [])))
            case "ticks":
                if let ticks = PlanTicks(stored: row.output) {
                    entries.append(ChatEntry(at: at, kind: .ticks(ticks)))
                }
            case "compaction":
                entries.append(ChatEntry(at: at, kind: .compaction(
                    .init(removed: Int(row.argSummary ?? "") ?? 0, summary: row.text ?? "", at: at))))
            case "shots":
                if let shots = WorkShots(goal: row.text, subject: row.argSummary, stored: row.output) {
                    entries.append(ChatEntry(at: at, kind: .shots(shots)))
                }
            default: break
            }
        }
        if transport.sessions.contains(where: { $0.id == chat.id }) { return }
        log.store(LogSession(id: chat.id, title: title, cwd: chat.cwd,
                             preset: PermissionPreset.workspaceWrite.rawValue, updatedAt: updatedAt,
                             startedAt: chat.rows.first.flatMap { TranscriptStamp.known($0.at) }),
                  items: AppTransport.logRows(for: entries, sessionID: chat.id))
    }

}

/// One chat as Guardian stores it: the log rows plus the chat's title. Fields added later are optional, so chats
/// exported by older builds still restore.
private struct GuardianChatPayload: Codable, Sendable {
    var id: String
    var title: String
    var cwd: String?
    var rows: [Row]
    struct Row: Codable, Sendable {
        var kind: String
        var text: String?
        var toolName: String?
        var argSummary: String?
        var output: String?
        var isError: Bool
        var at: Date
        /// On an assistant row: the turn's footer.
        var stats: GenerationStats?
        /// On a tool row: the files the call changed.
        var edits: [FileEdit]?
        /// On a user row: sent into a running turn.
        var steered: Bool?
    }
}
