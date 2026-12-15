import SwiftUI
import VisionHarnessCore

/// A Keeper export the user picked, waiting to be previewed.
struct KeeperImportFile: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Import a Keeper Security export (JSON, or CSV) into the vault.
///
/// The file is read and parsed off the main thread, then compared with the
/// vault (by name and fingerprint — no secret is read for that) and shown as a
/// preview: how many records there are, how many carry a one-time code, which
/// are already in the vault, which were skipped, and which would take the name
/// of a different credential. The user settles conflicts and the access the
/// agent gets, then imports in one Keychain write. What was parsed is dropped
/// as soon as the sheet is done with it.
@MainActor
struct KeeperImportSheet: View {
    let file: KeeperImportFile
    let vault: CredentialVault
    /// After a successful import, with how many credentials were added or replaced.
    let onImported: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var parsed: KeeperImport.Parsed?
    @State private var plan: VaultImportPlan?
    @State private var failure: String?
    @State private var policy: VaultImportPlan.ConflictPolicy = .keepBoth
    @State private var access: VaultEntry.AgentAccess = .ask
    @State private var importing = false
    @State private var imported: Int?
    /// What the preview and the Import button show, worked out once when the plan is read (and the policy-dependent
    /// counts again when the policy changes) instead of several passes over every record per render.
    @State private var summary: KeeperImportSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "square.and.arrow.down.on.square").foregroundStyle(.secondary)
                Text("Import from Keeper").font(.headline)
                Spacer()
                Text(file.url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            content
            Spacer(minLength: 0)
            buttons
        }
        .padding(18)
        .frame(width: 520, height: 520)
        .task { await read() }
        .onChange(of: policy) { _, policy in
            if let plan { summary?.update(plan, policy: policy) }
        }
        .onDisappear { parsed = nil; plan = nil; summary = nil }
    }

    @ViewBuilder
    private var content: some View {
        if let failure {
            Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.errorTint).font(.callout)
        } else if let imported {
            VStack(alignment: .leading, spacing: 6) {
                Label("Imported \(imported) credential\(imported == 1 ? "" : "s").", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Theme.successTint)
                Text("They're tagged “keeper”. Delete the export file now that it's in the vault — it holds every password in plain text.")
                    .font(Theme.metaFont).foregroundStyle(.secondary)
            }
        } else if plan != nil, let parsed, let summary {
            KeeperImportPreview(summary: summary, parsed: parsed, policy: $policy, access: $access)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading the export…").foregroundStyle(.secondary)
            }
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            if imported != nil || failure != nil {
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                let count = summary?.drafts ?? 0
                Button(importing ? "Importing…" : "Import \(count) Credential\(count == 1 ? "" : "s")") {
                    // Mark it now, not inside the task: a second click before the task starts
                    // would otherwise run the import twice (and report the second's name clash).
                    guard !importing else { return }
                    importing = true
                    Task { await runImport() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(plan == nil || count == 0 || importing)
            }
        }
    }

    private func read() async {
        let url = file.url, vault = vault, policy = policy
        let result = await Task.detached { () -> Result<(KeeperImport.Parsed, VaultImportPlan, KeeperImportSummary), Error> in
            Result {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let parsed = try KeeperImport.load(from: url)
                let plan = VaultImportPlan(records: parsed.records, existing: vault.all)
                return (parsed, plan, KeeperImportSummary(plan, policy: policy))
            }
        }.value
        switch result {
        case .success(let (p, pl, sum)):
            parsed = p
            plan = pl
            summary = sum
            if policy != sum.policy { summary?.update(pl, policy: policy) }
        case .failure(let e): failure = e.localizedDescription
        }
    }

    private func runImport() async {
        guard let plan else { importing = false; return }
        let drafts = plan.drafts(policy: policy, access: access)
        let vault = vault
        let result = await Task.detached { () -> Result<Int, Error> in
            Result { try vault.addAll(drafts).count }
        }.value
        importing = false
        switch result {
        case .success(let n):
            imported = n
            parsed = nil
            self.plan = nil
            summary = nil
            onImported(n)
        case .failure(let e):
            failure = e.localizedDescription
        }
    }
}

/// A plan's counts and lists for the preview.
struct KeeperImportSummary: Sendable {
    let total: Int
    let newCount: Int
    let duplicates: [String]
    let conflicts: [String]
    /// What depends on the conflict policy.
    private(set) var policy: VaultImportPlan.ConflictPolicy
    private(set) var drafts = 0
    private(set) var withCode = 0

    init(_ plan: VaultImportPlan, policy: VaultImportPlan.ConflictPolicy) {
        total = plan.items.count
        newCount = plan.newCount
        duplicates = plan.duplicates.map { item -> String in
            if case .duplicate(let name) = item.status, name != item.record.title {
                return "\(item.record.title) — same as \(name)"
            }
            return "\(item.record.title) — repeated in the file"
        }
        conflicts = plan.conflicts.map { item in
            var line = item.name
            if let user = item.record.username { line += " (\(user))" }
            return line
        }
        self.policy = policy
        update(plan, policy: policy)
    }

    /// The draft counts for another policy: one pass over the plan.
    mutating func update(_ plan: VaultImportPlan, policy: VaultImportPlan.ConflictPolicy) {
        self.policy = policy
        let made = plan.drafts(policy: policy, access: .ask)
        drafts = made.count
        withCode = made.filter { $0.oneTimeCode != nil }.count
    }
}

/// The counts, the conflicts and the choices, before anything is written.
@MainActor
private struct KeeperImportPreview: View {
    let summary: KeeperImportSummary
    let parsed: KeeperImport.Parsed
    @Binding var policy: VaultImportPlan.ConflictPolicy
    @Binding var access: VaultEntry.AgentAccess

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                counts
                if parsed.unreadableCodes > 0 {
                    Text("\(parsed.unreadableCodes) one-time code\(parsed.unreadableCodes == 1 ? "" : "s") couldn't be read (not a time-based otpauth link); those records come in without one.")
                        .font(Theme.metaFont).foregroundStyle(Theme.noticeTint)
                }
                if !summary.conflicts.isEmpty { conflicts }
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Agent access", selection: $access) {
                        ForEach(VaultEntry.AgentAccess.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("Applies to every imported credential; change any of them later in the vault.")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                if !summary.duplicates.isEmpty {
                    DisclosureGroup("Already in the vault (\(summary.duplicates.count))") {
                        list(summary.duplicates)
                    }
                    .font(.system(size: 12))
                }
                if !parsed.skipped.isEmpty {
                    DisclosureGroup("Skipped (\(parsed.skipped.count))") {
                        list(parsed.skipped.map { "\($0.title) — \($0.reason)" })
                    }
                    .font(.system(size: 12))
                }
            }
        }
    }

    private var counts: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            row("Records in the file", summary.total + parsed.skipped.count)
            row("New", summary.newCount)
            row("With a one-time code", summary.withCode)
            row("Already in the vault", summary.duplicates.count)
            row("Skipped", parsed.skipped.count)
            row("Name conflicts", summary.conflicts.count)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ label: String, _ value: Int) -> some View {
        GridRow {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Text("\(value)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
        }
    }

    private var conflicts: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Name conflicts").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Text("These take the name of a different credential in the vault, or match one that has no one-time code yet:")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            list(summary.conflicts)
            Picker("Conflicts", selection: $policy) {
                ForEach(VaultImportPlan.ConflictPolicy.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }

    private func list(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.prefix(50).enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 11)).lineLimit(1)
            }
            if lines.count > 50 {
                Text("… and \(lines.count - 50) more").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
