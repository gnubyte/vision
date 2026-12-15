import SwiftUI
import VisionHarnessCore

/// Every memory the harness has saved, as one timeline: newest first, grouped
/// by day, each with the time it was saved and the chat it came from (when
/// that is known). Search narrows it; each memory can be edited or deleted,
/// which changes the memory files the model reads.
struct MemoryTimelineView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var entries: [MemoryEntry] = []
    @State private var loading = true
    @State private var query = ""
    @State private var editingID: String?
    @State private var editBuffer = ""
    @State private var deleting: MemoryEntry?
    @State private var failure: String?

    private var memory: HarnessMemory { model.transport.memory }

    private var visible: [MemoryEntry] { entries.filter { $0.matches(query) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search memories", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Spacer()
                Text(countLabel).font(.caption).foregroundStyle(.secondary)
                Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain)
                    .help("Read the memory files again")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
            if let failure {
                Text(failure).font(.caption).foregroundStyle(Theme.errorTint)
            }
            content
        }
        .padding(12)
        .task { reload() }
        .confirmationDialog("Delete this memory?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { entry in
            Button("Delete", role: .destructive) { delete(entry) }
        } message: { entry in
            Text("“\(entry.text.prefix(160))” is removed from \(entry.fileName). The model won't see it any more.")
        }
    }

    private var countLabel: String {
        let shown = visible.count
        return query.isEmpty ? "\(shown) memor\(shown == 1 ? "y" : "ies")" : "\(shown) of \(entries.count)"
    }

    @ViewBuilder
    private var content: some View {
        if loading && entries.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty {
            EmptyStateView(icon: "clock.arrow.circlepath", title: "No memories yet",
                           message: "When the agent saves something with `save_memory`, or a long chat is compacted, it shows up here — newest first, with the chat it came from.") {}
        } else if visible.isEmpty {
            EmptyStateView(icon: "magnifyingglass", title: "Nothing matches",
                           message: "No memory mentions “\(query)”.") {}
        } else {
            List {
                ForEach(Self.groups(visible), id: \.key) { group in
                    Section(group.title) {
                        ForEach(group.entries) { entry in
                            row(entry)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: Rows

    private func row(_ entry: MemoryEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(entry.exactTime ? (entry.at?.formatted(date: .omitted, time: .shortened) ?? "") : "—")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
                .help(entry.exactTime ? "Saved at this time" : "Saved before the timeline kept times")
            VStack(alignment: .leading, spacing: 3) {
                if editingID == entry.id {
                    TextField("Memory", text: $editBuffer, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveEdit(entry) }
                    HStack {
                        Button("Save") { saveEdit(entry) }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                        Button("Cancel") { editingID = nil }.controlSize(.small)
                    }
                } else {
                    Text(entry.text)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    chip(entry.durable ? "durable" : "day log", system: entry.durable ? "pin" : "calendar")
                    if entry.imported { chip("imported", system: "square.and.arrow.down") }
                    if let source = entry.source {
                        Button {
                            open(source)
                        } label: {
                            chip("from " + title(of: source), system: "bubble.left")
                        }
                        .buttonStyle(.plain)
                        .disabled(!isOpenChat(source))
                        .help(isOpenChat(source) ? "Open the chat this came from" : "That chat is archived or deleted")
                    }
                }
            }
            Spacer(minLength: 4)
            if editingID != entry.id {
                Button { startEdit(entry) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Edit")
                Button { deleting = entry } label: { Image(systemName: "trash") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Delete")
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Edit") { startEdit(entry) }
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.text, forType: .string)
            }
            Divider()
            Button("Delete…", role: .destructive) { deleting = entry }
        }
    }

    private func chip(_ text: String, system: String) -> some View {
        Label(text, systemImage: system)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.06), in: Capsule())
    }

    // MARK: Chats

    private func isOpenChat(_ source: MemorySource) -> Bool {
        model.transport.sessions.contains { $0.id == source.chatID }
    }

    /// The chat's title now (it may have been renamed since), else as it was then.
    private func title(of source: MemorySource) -> String {
        if let vm = model.transport.sessions.first(where: { $0.id == source.chatID }) { return vm.title }
        return source.chatTitle ?? "a chat"
    }

    private func open(_ source: MemorySource) {
        guard isOpenChat(source) else { return }
        // (In the mode that lists it: an Agent thread isn't in Chat mode's sidebar.)
        model.reveal(sessionID: source.chatID)
        dismiss()
    }

    // MARK: Grouping

    struct DayGroup {
        let key: String
        let title: String
        let entries: [MemoryEntry]
    }

    /// Consecutive entries of one day under one heading; undated ones last.
    static func groups(_ entries: [MemoryEntry], calendar: Calendar = .current, now: Date = .now) -> [DayGroup] {
        var out: [DayGroup] = []
        var current: (key: String, title: String, items: [MemoryEntry])?
        for entry in entries {
            let key: String
            let title: String
            if let at = entry.at {
                let day = calendar.startOfDay(for: at)
                key = entry.day ?? HarnessMemory.dayStamp(day)
                if calendar.isDate(day, inSameDayAs: now) {
                    title = "Today"
                } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                          calendar.isDate(day, inSameDayAs: yesterday) {
                    title = "Yesterday"
                } else {
                    title = day.formatted(date: .complete, time: .omitted)
                }
            } else {
                key = "undated"
                title = "Undated"
            }
            if current?.key == key {
                current?.items.append(entry)
            } else {
                if let current { out.append(DayGroup(key: current.key, title: current.title, entries: current.items)) }
                current = (key, title, [entry])
            }
        }
        if let current { out.append(DayGroup(key: current.key, title: current.title, entries: current.items)) }
        return out
    }

    // MARK: Loading and changing (file work off the main thread)

    private func reload() {
        let memory = self.memory
        loading = true
        Task {
            let read = await Task.detached(priority: .userInitiated) { memory.timeline() }.value
            entries = read
            loading = false
        }
    }

    private func startEdit(_ entry: MemoryEntry) {
        editBuffer = entry.text
        editingID = entry.id
    }

    private func saveEdit(_ entry: MemoryEntry) {
        let text = editBuffer
        let memory = self.memory
        editingID = nil
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != entry.text else { return }
        Task {
            let ok = await Task.detached(priority: .userInitiated) { memory.editMemory(entry, to: text) }.value
            failure = ok ? nil : "Couldn't save that edit: \(entry.fileName) changed. Reloaded — try again."
            reload()
        }
    }

    private func delete(_ entry: MemoryEntry) {
        let memory = self.memory
        deleting = nil
        Task {
            let ok = await Task.detached(priority: .userInitiated) { memory.deleteMemory(entry) }.value
            failure = ok ? nil : "Couldn't delete that memory: \(entry.fileName) changed. Reloaded — try again."
            reload()
        }
    }
}
