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
        .onDisappear { parsed = nil; plan = nil }
    }

    @ViewBuilder
    private var content: some View {
        if let failure {
            Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.system(size: 12))
        } else if let imported {
            VStack(alignment: .leading, spacing: 6) {
                Label("Imported \(imported) credential\(imported == 1 ? "" : "s").", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("They're tagged “keeper”. Delete the export file now that it's in the vault — it holds every password in plain text.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        } else if let plan, let parsed {
            KeeperImportPreview(plan: plan, parsed: parsed, policy: $policy, access: $access)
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
                let count = plan?.drafts(policy: policy, access: access).count ?? 0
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
        let url = file.url, vault = vault
        let result = await Task.detached { () -> Result<(KeeperImport.Parsed, VaultImportPlan), Error> in
            Result {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let parsed = try KeeperImport.load(from: url)
                return (parsed, VaultImportPlan(records: parsed.records, existing: vault.all))
            }
        }.value
        switch result {
        case .success(let (p, pl)): parsed = p; plan = pl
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
            onImported(n)
        case .failure(let e):
            failure = e.localizedDescription
        }
    }
}

/// The counts, the conflicts and the choices, before anything is written.
@MainActor
private struct KeeperImportPreview: View {
    let plan: VaultImportPlan
    let parsed: KeeperImport.Parsed
    @Binding var policy: VaultImportPlan.ConflictPolicy
    @Binding var access: VaultEntry.AgentAccess

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                counts
                if parsed.unreadableCodes > 0 {
                    Text("\(parsed.unreadableCodes) one-time code\(parsed.unreadableCodes == 1 ? "" : "s") couldn't be read (not a time-based otpauth link); those records come in without one.")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                }
                if !plan.conflicts.isEmpty { conflicts }
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Agent access", selection: $access) {
                        ForEach(VaultEntry.AgentAccess.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("Applies to every imported credential; change any of them later in the vault.")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                if !plan.duplicates.isEmpty {
                    DisclosureGroup("Already in the vault (\(plan.duplicates.count))") {
                        list(plan.duplicates.map { item -> String in
                            if case .duplicate(let name) = item.status, name != item.record.title {
                                return "\(item.record.title) — same as \(name)"
                            }
                            return "\(item.record.title) — repeated in the file"
                        })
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
            row("Records in the file", plan.items.count + parsed.skipped.count)
            row("New", plan.newCount)
            row("With a one-time code", plan.withCodeCount(policy: policy))
            row("Already in the vault", plan.duplicates.count)
            row("Skipped", parsed.skipped.count)
            row("Name conflicts", plan.conflicts.count)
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
            list(plan.conflicts.map { item in
                var line = item.name
                if let user = item.record.username { line += " (\(user))" }
                return line
            })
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
