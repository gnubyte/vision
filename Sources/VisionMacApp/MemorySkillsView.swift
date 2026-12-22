import SwiftUI
import AppKit
import VisionHarnessCore

/// Memory and skills — the project's, or, in a chat without a project, your own.
///
/// Both are just files (in the project, or in your home folder), so they diff and review like anything
/// else. This app assembles the system prompt itself, so what is shown here is literally what the model
/// is told.
struct MemorySkillsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var selection: Selection = .instructions
    @State private var editing: URL?
    @State private var buffer = ""
    /// Bumped after a save, so the user's own files are read again.
    @State private var revision = 0
    /// The user's own instruction files (home folder), read off the main thread when the sheet opens and after a
    /// save — not on every render (each keystroke in the editor is one).
    @State private var homeFiles: [InstructionFile] = []
    @State private var homeLoaded = false

    enum Selection: Hashable { case instructions, skills, prompt, harnessMemory, timeline }

    private var context: ProjectContext? { model.transport.projectContext }

    /// The selected chat has no project (or nothing is open): show the user's own, everywhere content.
    private var global: Bool {
        if let session = model.selectedSession { return session.isPlain }
        return model.project == nil
    }

    /// The instruction files shown: the project's, or the user's own from their home folder.
    private var files: [InstructionFile] {
        global ? homeFiles : (context?.instructions ?? [])
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Picker("", selection: $selection) {
                Text("Instructions").tag(Selection.instructions)
                Text("Harness memory").tag(Selection.harnessMemory)
                Text("Timeline").tag(Selection.timeline)
                Text("Skills").tag(Selection.skills)
                Text("System prompt").tag(Selection.prompt)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)

            Divider()
            Group {
                switch selection {
                case .instructions: instructions
                case .harnessMemory: harnessMemory
                case .timeline: MemoryTimelineView()
                case .skills: SkillsManagerView()
                case .prompt: promptPreview
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 780, height: 600)
        .task(id: revision) {
            let home = model.transport.skillLocations.home
            homeFiles = await Task.detached(priority: .userInitiated) { ProjectContext.instructionFiles(root: home) }.value
            homeLoaded = true
        }
    }

    private var header: some View {
        HStack {
            Label("Memory & Skills", systemImage: "brain")
                .font(.headline)
            Spacer()
            if global {
                Text("Yours, everywhere (no project)")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let project = model.project {
                Text(project.lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    private var footer: some View {
        HStack {
            Button("Reload") {
                model.transport.refreshProjectContext()
                revision += 1
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(12)
    }

    // MARK: Harness memory

    /// The harness's own memory (`~/Library/Application Support/Vision/`):
    /// durable facts + today's log, plus `save_memory`'s output. Lives with
    /// the app — never inside a project folder — and rides into every chat.
    @State private var harnessBuffer = ""
    @State private var harnessLoaded = false
    @State private var harnessEditingDurable = true
    /// "Saved", or why it wasn't, after the last Save.
    @State private var harnessSaveNote: String?
    @State private var harnessSaveFailed = false
    /// Result of the last memory import, shown under the editor.
    @State private var importReport: String?

    private var harnessMemory: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("", selection: $harnessEditingDurable) {
                    Text("Durable (MEMORY.md)").tag(true)
                    Text("Today's log").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 320)
                .onChange(of: harnessEditingDurable) { _, durable in
                    harnessBuffer = durable ? model.transport.memory.durable() : model.transport.memory.daily()
                    harnessSaveNote = nil
                }
                Spacer()
                Button("Import Memories…") { importMemories() }
                    .controlSize(.small)
                    .help("Import memories from another install — OpenClaw's ~/.openclaw/memory, a Vision backup, or any MEMORY.md / memory folder — into the harness's general memory (available in every mode and chat).")
            }
            Text("What the harness knows across all chats and projects — the user, people, conventions, decisions. The model adds to it with `save_memory`; compaction folds in each summary's key facts. Kept short: it rides on every request.")
                .font(.caption).foregroundStyle(.secondary)
            if !harnessLoaded {
                // Load once on first appear.
                Color.clear.onAppear {
                    harnessBuffer = harnessEditingDurable ? model.transport.memory.durable() : model.transport.memory.daily()
                    harnessLoaded = true
                }
            }
            TextEditor(text: $harnessBuffer)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
            HStack {
                Button("Save") { saveHarnessMemory() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                if let harnessSaveNote {
                    Label(harnessSaveNote, systemImage: harnessSaveFailed ? "exclamationmark.triangle" : "checkmark")
                        .font(.caption)
                        .foregroundStyle(harnessSaveFailed ? Theme.errorTint : Theme.successTint)
                        .lineLimit(1)
                        .transition(.opacity)
                }
                Spacer()
                // Where it is saved (today's log path doesn't create the file just to be shown).
                Text(harnessEditingDurable
                     ? model.transport.memory.memoryFile.path
                     : model.transport.memory.dailyPath().path)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.head)
            }
            if let importReport {
                Text(importReport)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }

    private func saveHarnessMemory() {
        let memory = model.transport.memory
        let target = harnessEditingDurable ? memory.memoryFile : memory.dailyFile()
        do {
            try harnessBuffer.write(to: target, atomically: true, encoding: .utf8)
            harnessSaveFailed = false
            harnessSaveNote = "Saved"
        } catch {
            harnessSaveFailed = true
            harnessSaveNote = "Couldn't save: \(error.localizedDescription)"
        }
        let note = harnessSaveNote
        Task {
            try? await Task.sleep(for: .seconds(2))
            if harnessSaveNote == note, !harnessSaveFailed { withAnimation { harnessSaveNote = nil } }
        }
    }

    /// Pick a file or folder and fold its memories into the harness's general
    /// memory: date-named logs keep their day, everything else lands in
    /// durable MEMORY.md (or the daily logs). Lines deduplicate.
    private func importMemories() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "The MEMORY.md or memory/ folder to import — OpenClaw's ~/.openclaw/memory, a Vision backup, or the archive on the drive."
        if panel.runModal() == .OK, let url = panel.url {
            let report = model.transport.memory.importMemories(from: url, durable: true)
            importReport = report.filesRead == 0
                ? "No readable .md files under \(url.lastPathComponent)."
                : "Imported \(report.linesAdded) new line\(report.linesAdded == 1 ? "" : "s") from \(report.filesRead) file\(report.filesRead == 1 ? "" : "s") (\(report.linesSkipped) already known)."
            revision += 1
        }
    }

    // MARK: Instructions

    @ViewBuilder
    private var instructions: some View {
        let files = self.files
        if global, !homeLoaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if files.isEmpty, global {
            EmptyStateView(icon: "doc.text",
                           title: "No instruction files of your own",
                           message: """
                           In a chat without a project, AGENTS.md, CLAUDE.md, .claude/CLAUDE.md or MEMORY.md \
                           in your home folder is read into every prompt. None exists yet.
                           """)
        } else if files.isEmpty {
            EmptyStateView(icon: "doc.text",
                           title: "No instruction files",
                           message: """
                           A file named AGENTS.md, QWEN.md, CLAUDE.md, VISION.md, or MEMORY.md in the \
                           project root is loaded into every prompt. Create the memory scaffold to \
                           get started.
                           """) {
                Button("Set Up Memory") { setUpMemory() }
                    .buttonStyle(.borderedProminent)
            }
        } else if let editing, let file = files.first(where: { $0.url == editing }) {
            editor(for: file)
        } else {
            List {
                ForEach(files) { file in
                    Button {
                        buffer = file.text
                        editing = file.url
                    } label: {
                        HStack {
                            Image(systemName: "doc.text").foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(file.label).font(.callout.weight(.medium))
                                Text("\(file.lineCount) lines")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if file.lineCount > 100 {
                                Label("long", systemImage: "exclamationmark.triangle")
                                    .font(.caption).foregroundStyle(Theme.noticeTint)
                                    .help("This is loaded on every request. Move detail into a skill.")
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if !global {
                    Button("Set Up Memory Scaffold") { setUpMemory() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .font(.callout)
                }
            }
        }
    }

    private func editor(for file: InstructionFile) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    editing = nil
                } label: {
                    Label("All files", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .font(.caption)
                Spacer()
                Text(file.label).font(.caption.weight(.medium))
                Spacer()
                Button("Save") { save(to: file.url) }
                    .disabled(buffer == file.text)
            }
            .padding(8)
            Divider()
            TextEditor(text: $buffer)
                .font(Theme.mono(12)).fontDesign(.monospaced)
                .padding(4)
        }
    }

    private func save(to url: URL) {
        try? buffer.write(to: url, atomically: true, encoding: .utf8)
        model.transport.refreshProjectContext()
        revision += 1
        editing = nil
    }

    private func setUpMemory() {
        guard let project = model.project else { return }
        try? ProjectContext.setUpMemory(root: project)
        model.transport.refreshProjectContext()
    }

    // MARK: Prompt preview

    private var promptPreview: some View {
        ScrollView {
            Text(previewText)
                .font(Theme.mono(11)).fontDesign(.monospaced)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
    }

    private var previewText: String {
        let modelName = model.config.activeProvider?.model ?? "model"
        // The prompt says nothing of subagents while no provider allows them.
        let coding = model.config.subagentRoutes.isEmpty
            ? AppTransport.withoutSubagents(AppTransport.defaultSystemPrompt) : AppTransport.defaultSystemPrompt
        if global {
            // What a chat without a project starts from (its skills and the vault are added per chat).
            let chat = model.selectedSession ?? SessionVM(id: "preview", title: "", cwd: nil, preset: model.config.asPreset)
            let folder = model.transport.scratchFolder(for: chat)
            return AppTransport.basePrompt(for: chat, workspace: folder, coding: coding,
                                           model: modelName, projectContext: nil, home: model.transport.skillLocations.home)
        }
        guard let project = model.project else { return "Open a project to see its prompt." }
        let environment = ProjectContext.environmentBlock(workspace: project,
                                                          model: modelName,
                                                          preset: model.config.asPreset)
        let supplement = context?.promptSupplement(environment: environment) ?? environment
        return coding + "\n\n" + supplement
    }
}
