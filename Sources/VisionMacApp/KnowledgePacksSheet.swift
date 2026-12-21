import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VisionHarnessCore

/// The knowledge packs: what the user's private models should know (facts) and how they should answer (behaviours).
/// Facts the chat's model proposed wait here for the user to confirm; only confirmed facts reach chats and Periscope.
struct KnowledgePacksSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var packs: [KnowledgePack] = []
    @State private var selected: String?
    @State private var filter = "proposed"
    @State private var facts: [[String: Any]] = []
    @State private var newFact = ""
    @State private var newPack = ""
    @State private var error: String?

    private var pack: KnowledgePack? { packs.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Knowledge Packs").font(.title3.weight(.semibold))
                Spacer()
                Button("Make My Own Model…", action: startWorkshop)
                    .help("Pick a model file (.gguf); the chat's model walks you through making your own version of it with these packs, using Periscope")
                Button("Open Folder") {
                    let root = model.config.knowledgeRoots.first!
                    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(pack?.url ?? root)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            HSplitView {
                packList.frame(minWidth: 210, idealWidth: 230, maxWidth: 300)
                detail.frame(minWidth: 460)
            }
        }
        .frame(width: 860, height: 560)
        .onAppear(perform: reload)
        .onChange(of: model.transport.knowledgeRevision) { reload() }
        .onChange(of: selected) { loadFacts() }
        .onChange(of: filter) { loadFacts() }
    }

    private var packList: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: $selected) {
                ForEach(packs, id: \.id) { p in
                    let s = p.summary()
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(s.name).fontWeight(.medium)
                            if s.name == model.config.knowledgeDefaultPack {
                                Text("default").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Text("\(s.confirmedFacts) facts · \(s.behaviours) behaviours" + (s.proposedFacts > 0 ? " · \(s.proposedFacts) to confirm" : ""))
                            .font(.caption).foregroundStyle(s.proposedFacts > 0 ? Theme.noticeTint : .secondary)
                    }
                    .tag(p.id as String?)
                    .contextMenu {
                        Button("Make Default") { model.config.knowledgeDefaultPack = p.name; reload() }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([p.url]) }
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("New pack", text: $newPack).textFieldStyle(.roundedBorder)
                    .onSubmit(createPack)
                Button("Add", action: createPack).disabled(newPack.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(8)
        }
    }

    @ViewBuilder private var detail: some View {
        if let pack {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pack.name).font(.headline)
                        Text("v\(pack.version) · \(pack.url.path)").font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Picker("", selection: $filter) {
                        Text("To confirm").tag("proposed")
                        Text("Confirmed").tag("confirmed")
                        Text("Rejected").tag("rejected")
                    }
                    .pickerStyle(.segmented).frame(width: 280)
                }
                if filter == "proposed", !facts.isEmpty {
                    HStack {
                        Text("Proposed by your teacher model or an import. Only confirmed facts reach chats and Periscope.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Confirm All") { setStatus("confirmed", facts.compactMap { $0["id"] as? String }) }
                    }
                }
                List {
                    ForEach(Array(facts.enumerated()), id: \.offset) { _, f in
                        FactRow(fact: f, filter: filter) { status in
                            if let id = f["id"] as? String { setStatus(status, [id]) }
                        }
                    }
                    if facts.isEmpty {
                        Text(filter == "proposed" ? "Nothing waiting. /teach in a chat has the model propose facts from it."
                             : "No \(filter) facts.").foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    TextField("Add a fact, e.g. “In Godot 4, CharacterBody2D replaces KinematicBody2D.”", text: $newFact)
                        .textFieldStyle(.roundedBorder).onSubmit(addFact)
                    Button("Add Fact", action: addFact).disabled(newFact.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let error { Text(error).font(.caption).foregroundStyle(Theme.errorTint) }
                Text("Periscope tests packs against your models and trains them in (Periscope ▸ Strands, or ask a chat to use the periscope tool). Python: `from periscope.packs import PackStore`.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
        } else {
            VStack(spacing: 8) {
                Text("No pack selected").font(.headline)
                Text("“Teach This Answer to My Models” on a reply, or /teach in a chat, starts “\(model.config.knowledgeDefaultPack)”.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        }
    }

    /// Pick a model file and start the model-workshop skill in the open chat, with the selected pack.
    private func startWorkshop() {
        guard let session = model.selectedSession else { error = "Open a chat first: the Workshop runs in a chat."; return }
        guard !session.running else { error = "This chat is busy. Wait for it to finish, or open another chat."; return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let gguf = UTType(filenameExtension: "gguf") { panel.allowedContentTypes = [gguf] }
        panel.prompt = "Use This Model"
        panel.message = "Choose the model file (.gguf) you want your own version of."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let packName = pack?.name ?? model.config.knowledgeDefaultPack
        let text = "/workshop \(Self.quoted(url.path)) using the pack “\(packName)”"
        if model.send(text, in: session) { dismiss() } else { error = "The chat didn't take it. Try again in a moment." }
    }

    /// A path as one shell-style argument: quoted when it has spaces or quotes.
    static func quoted(_ path: String) -> String {
        guard path.contains(where: { $0 == " " || $0 == "\"" || $0 == "'" }) else { return path }
        return "\"" + path.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func reload() {
        packs = KnowledgePacks.list(roots: model.config.knowledgeRoots)
        if selected == nil || !packs.contains(where: { $0.id == selected }) {
            selected = (packs.first { $0.name == model.config.knowledgeDefaultPack } ?? packs.first)?.id
        }
        loadFacts()
    }

    private func loadFacts() {
        guard let pack else { facts = []; return }
        facts = pack.allFacts().filter { $0["status"] as? String == filter }.reversed()
    }

    private func setStatus(_ status: String, _ ids: [String]) {
        guard let pack else { return }
        do {
            try pack.setStatus(status, facts: ids, by: "user")
            model.transport.knowledgeRevision &+= 1
            error = nil
        } catch { self.error = error.localizedDescription }
        loadFacts()
    }

    private func addFact() {
        let text = newFact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pack, !text.isEmpty else { return }
        do {
            try pack.addFacts([["statement": text, "source": ["kind": "note"]]], by: "user")
            newFact = ""
            model.transport.knowledgeRevision &+= 1
            error = nil
        } catch { self.error = error.localizedDescription }
        loadFacts()
    }

    private func createPack() {
        let name = newPack.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        do {
            let p = try KnowledgePacks.create(name: name, roots: model.config.knowledgeRoots, by: "user")
            newPack = ""
            reload()
            selected = p.id
        } catch { self.error = error.localizedDescription }
    }
}

private struct FactRow: View {
    let fact: [String: Any]
    let filter: String
    let set: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(fact["statement"] as? String ?? "").textSelection(.enabled)
                Text(meta).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            if filter != "confirmed" {
                Button("Confirm") { set("confirmed") }
            }
            if filter != "rejected" {
                Button("Reject") { set("rejected") }
            } else {
                Button("Back to proposed") { set("proposed") }
            }
        }
        .padding(.vertical, 3)
    }

    private var meta: String {
        var parts: [String] = []
        if let by = fact["added_by"] as? String { parts.append("by \(by)") }
        if let source = fact["source"] as? [String: Any] {
            if let kind = source["kind"] as? String { parts.append(kind) }
            if let span = source["span"] as? String, !span.isEmpty { parts.append("“\(span.prefix(120))”") }
        }
        if let kind = fact["kind"] as? String, kind != "new" { parts.append(kind) }
        return parts.joined(separator: " · ")
    }
}
