import SwiftUI
import AppKit
import VisionHarnessCore

// MARK: - Times and turn footers

/// When a prompt was sent or a reply came, in the user's own time zone ("Dec 15, 2:41 PM"); the full date and time,
/// to the second, on hover. Nothing for a row stored without a time.
struct MessageStamp: View, Equatable {
    let at: Date

    var body: some View {
        if let date = TranscriptStamp.known(at) {
            let text = StampText.texts(for: date)
            Text(text.short)
                .font(Theme.stampFont)
                .foregroundStyle(.tertiary)
                .help(text.full)
        }
    }
}

/// A row's two stamp texts, formatted once per time shown: a transcript draws them for every visible row, and each
/// one builds a calendar and two format styles. Keyed by the second (the hover text shows seconds), the current
/// year (the short form adds the year when it isn't this one) and the time zone (a trip changes every stamp, and the
/// hover text names the zone).
enum StampText {
    struct Key: Hashable, Sendable {
        let second: Int
        let year: Int
        let zone: String
    }

    struct Texts: Sendable, Equatable {
        let short: String
        let full: String
    }

    private static let cache = BoundedCache<Key, Texts>(capacity: 2_000)

    static func texts(for date: Date, now: Date = .now) -> Texts {
        let key = Key(second: Int(date.timeIntervalSince1970.rounded(.down)),
                      year: Calendar.current.component(.year, from: now), zone: TimeZone.current.identifier)
        return cache.value(for: key) {
            Texts(short: TranscriptStamp.short(date, now: now), full: TranscriptStamp.full(date))
        }
    }
}

/// Under a reply: when it came and, on a turn's last answer, what the turn took — output tokens, decode speed, time
/// to the first token, and the whole turn's duration.
struct ReplyFooter: View, Equatable {
    let at: Date
    let stats: GenerationStats?

    var body: some View {
        HStack(spacing: 6) {
            MessageStamp(at: at).equatable()
            if let stats {
                if TranscriptStamp.known(at) != nil {
                    Text("·").font(Theme.stampFont).foregroundStyle(.tertiary)
                }
                Label(stats.summary, systemImage: "gauge.with.dots.needle.67percent")
                    .labelStyle(.titleAndIcon)
                    .font(Theme.stampFont.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .help(stats.explanation)
            }
        }
    }
}

// MARK: - The changed-files panel

/// The changed-files panel (⇧⌘E, or the toolbar's document button): every file the selected chat's agent created,
/// edited or deleted, worked out from its tool calls — for the latest prompt's turn or the whole chat. A row opens
/// the file in code mode (or shows it in Finder when it is outside the project); its diff button shows what git
/// says changed.
struct ChangedFilesPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage("changedFiles.scope.v1") private var scope: Scope = .latest

    static let width: CGFloat = 300

    enum Scope: String, CaseIterable, Identifiable {
        case latest, whole
        var id: String { rawValue }
        var label: String { self == .latest ? "Latest prompt" : "Whole chat" }
    }

    var body: some View {
        let session = model.selectedSession
        let rows = session.map { Self.rows(for: $0, scope: scope) } ?? []
        VStack(spacing: 0) {
            header(session, rows: rows)
            Divider()
            if rows.isEmpty {
                empty(session)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { file in
                            ChangedFileRow(file: file, root: Self.root(of: session, in: model.transport), session: session)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .frame(width: Self.width)
        .background(Theme.canvas)
    }

    /// The panel's rows for `scope`. Reads only `fileEdits` and `latestPromptID`, which change when a tool call
    /// finishes or a prompt is sent — never per streamed token.
    static func rows(for session: SessionVM, scope: Scope) -> [ChangedFile] {
        switch scope {
        case .whole: return FileEdits.summarize(session.fileEdits, promptID: nil)
        case .latest:
            guard let prompt = session.latestPromptID else { return [] }
            return FileEdits.summarize(session.fileEdits, promptID: prompt)
        }
    }

    /// The folder the rows' names are shown from: the one the chat's agent works in.
    static func root(of session: SessionVM?, in transport: AppTransport) -> String? {
        session.map { transport.workingFolder(of: $0).path }
    }

    private func header(_ session: SessionVM?, rows: [ChangedFile]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Changed Files").font(.headline)
                    Text(session?.title ?? "No chat open")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer()
                Button {
                    model.toggleChangedFiles()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Hide the changed files (⇧⌘E)")
            }
            Picker("Show", selection: $scope) {
                ForEach(Scope.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            if !rows.isEmpty {
                Text(Self.totals(rows))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// "4 files · +120 −35".
    static func totals(_ rows: [ChangedFile]) -> String {
        var text = "\(rows.count) file\(rows.count == 1 ? "" : "s")"
        let added = rows.compactMap(\.added).reduce(0, +)
        let removed = rows.compactMap(\.removed).reduce(0, +)
        if rows.contains(where: { $0.added != nil || $0.removed != nil }) { text += " · +\(added) −\(removed)" }
        return text
    }

    private func empty(_ session: SessionVM?) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 22))
                .foregroundStyle(.tertiary)
            Text(session == nil ? "No chat open."
                 : scope == .latest ? "The latest prompt hasn't changed any files."
                 : "No files changed in this chat yet.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text("Files the agent writes, edits or deletes — with its file tools or with commands like rm, mv and sed -i — appear here.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One file in the panel: what happened to it, where it is, and how many lines went in and out.
private struct ChangedFileRow: View {
    @Environment(AppModel.self) private var model
    let file: ChangedFile
    let root: String?
    let session: SessionVM?
    @State private var hovering = false
    @State private var showingDiff = false

    private var url: URL { URL(fileURLWithPath: file.path) }
    private var shown: String { FileEdits.displayPath(file.path, root: root) }

    var body: some View {
        HStack(spacing: 8) {
            OperationBadge(operation: file.operation)
            VStack(alignment: .leading, spacing: 1) {
                Text(url.lastPathComponent)
                    .font(.system(size: 12, weight: .medium))
                    .strikethrough(file.operation == .deleted)
                    .lineLimit(1).truncationMode(.middle)
                let folder = (shown as NSString).deletingLastPathComponent
                if !folder.isEmpty {
                    Text(folder)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            LineCounts(added: file.added, removed: file.removed)
            Button {
                showingDiff = true
            } label: {
                Image(systemName: "plusminus")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .opacity(hovering || showingDiff ? 1 : 0)
            .help("Show what changed (git diff)")
            .popover(isPresented: $showingDiff, arrowEdge: .leading) {
                FileDiffView(path: file.path, title: shown)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(hovering ? Theme.surface : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { open() }
        .help("\(file.path)\n\(file.operation.label)\(file.touches > 1 ? " in \(file.touches) steps" : "") · last \(TranscriptStamp.short(file.lastAt))")
        .contextMenu {
            Button(file.operation == .deleted ? "Show Folder in Finder" : "Open") { open() }
            Button("Show Diff") { showingDiff = true }
            Button("Reveal in Finder") { reveal() }
                .disabled(file.operation == .deleted)
            Divider()
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
            }
        }
    }

    /// Into code mode's editor when the file is in the project or the chat's folder; otherwise Finder shows it.
    private func open() {
        guard file.operation != .deleted else {
            NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
            return
        }
        let folders = [model.project?.path, session?.cwd].compactMap { $0 }
        if folders.contains(where: { file.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) {
            model.mode = .code
            model.code.reveal(url)
        } else {
            reveal()
        }
    }

    private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// "A", "M" or "D" in the operation's colour.
private struct OperationBadge: View {
    let operation: FileEdit.Operation

    var body: some View {
        Text(letter)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(tint)
            .frame(width: 16, height: 16)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
            .help(operation.label)
    }

    private var letter: String {
        switch operation {
        case .created: "A"
        case .modified: "M"
        case .deleted: "D"
        }
    }

    private var tint: Color {
        switch operation {
        case .created: .green
        case .modified: Theme.accent
        case .deleted: .red
        }
    }
}

/// "+12 −3", each side only when it is known.
private struct LineCounts: View {
    let added: Int?
    let removed: Int?

    var body: some View {
        HStack(spacing: 4) {
            if let added { Text("+\(added)").foregroundStyle(.green) }
            if let removed { Text("−\(removed)").foregroundStyle(.red) }
        }
        .font(.system(size: 10, design: .monospaced))
    }
}

/// A file's `git diff` against HEAD — or, for a file git doesn't track yet, the whole file as new. Loaded off the
/// main thread when the popover opens.
private struct FileDiffView: View {
    let path: String
    let title: String
    @State private var diff: ChangedFileDiff.Result?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
                .padding(10)
            Divider()
            Group {
                switch diff {
                case nil:
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .message(let text)?:
                    Text(text)
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                case .lines(let lines)?:
                    ScrollView([.vertical, .horizontal]) {
                        // Lazy: a diff can run to thousands of lines, laid out only as they scroll into view.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(Theme.mono(11)).fontDesign(.monospaced)
                                    .foregroundStyle(ChangedFileDiff.tint(line))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(ChangedFileDiff.tint(line).opacity(line.hasPrefix("+") || line.hasPrefix("-") ? 0.08 : 0))
                            }
                        }
                        .textSelection(.enabled)
                        .padding(8)
                    }
                }
            }
        }
        .frame(width: 560, height: 420)
        .task(id: path) {
            let path = path
            diff = await Task.detached(priority: .userInitiated) { await ChangedFileDiff.load(path) }.value
        }
    }
}

/// Asking git what changed in one file.
enum ChangedFileDiff {
    enum Result: Equatable {
        case lines([String])
        case message(String)
    }

    /// The most lines the popover shows.
    static let maxLines = 4_000

    static func load(_ path: String, run: GitSync.Runner = GitSync.processRunner()) async -> Result {
        let url = URL(fileURLWithPath: path)
        // Run from the nearest folder that still exists (a deleted file's own folder may be gone too).
        var folder = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" {
            folder = folder.deletingLastPathComponent()
        }
        let top = await run(folder.path, ["rev-parse", "--show-toplevel"], 10)
        guard top.code == 0 else {
            return .message("This file isn't in a git repository, so there's no diff to show.")
        }
        let tracked = await run(folder.path, ["diff", "--no-color", "HEAD", "--", path], 15)
        if tracked.code == 0, !tracked.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .lines(trimmed(tracked.output))
        }
        if FileManager.default.fileExists(atPath: path),
           await run(folder.path, ["ls-files", "--error-unmatch", "--", path], 10).code != 0 {
            // Untracked: the whole file is new. (`--no-index` exits 1 when the files differ.)
            let fresh = await run(folder.path, ["diff", "--no-color", "--no-index", "--", "/dev/null", path], 15)
            if fresh.output.contains("@@") { return .lines(trimmed(fresh.output)) }
        }
        return .message("No difference from the last commit — the change may already be committed.")
    }

    static func trimmed(_ output: String) -> [String] {
        var lines = output.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        if lines.count > maxLines {
            let more = lines.count - maxLines
            lines = Array(lines.prefix(maxLines)) + ["… \(more) more lines"]
        }
        return lines
    }

    static func tint(_ line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
            return .secondary
        }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        if line.hasPrefix("@@") { return Theme.accent }
        return .primary
    }
}
