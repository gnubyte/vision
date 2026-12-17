import SwiftUI
import AppKit
import VisionHarnessCore

/// A vault credential's one-time code and notes, under its value in the editor.
///
/// Both are secrets kept in the Keychain beside the value, so both wait for
/// the vault window to be unlocked (Touch ID / the login password) before
/// anything is read. Once unlocked, the current code shows with a ring that
/// runs down to the next one and a copy button; locking the window again
/// drops what was read.
@MainActor
struct VaultExtrasSection: View {
    let vault: CredentialVault
    let entry: VaultEntry
    @Binding var unlocked: Bool
    @Binding var error: String?
    /// The code or notes were added, changed or removed.
    let onChange: () -> Void

    @State private var code: OneTimeCode?
    @State private var notes: String?
    @State private var loaded = false
    @State private var codeInput = ""
    @State private var addingCode = false
    @State private var editingNotes = false
    @State private var notesDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            codeSection
            notesSection
        }
        .task(id: unlocked) { await load() }
    }

    // MARK: One-time code

    @ViewBuilder
    private var codeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("One-time code").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            if entry.hasOneTimeCode {
                if unlocked, let code {
                    LiveCode(code: code)
                    HStack {
                        if let issuer = [code.issuer, code.account].compactMap({ $0 }).joined(separator: " · ").nilIfEmpty {
                            Text(issuer).font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button("Replace…") { addingCode = true }.controlSize(.small)
                        Button("Remove", role: .destructive) {
                            guard confirmRemoveCode() else { return }
                            Task { await saveCode(nil) }
                        }
                            .controlSize(.small)
                            .disabled(entry.fingerprint.isEmpty)
                            .help(entry.fingerprint.isEmpty ? "This credential holds only the code" : "Remove the one-time code")
                    }
                } else if !unlocked {
                    Button { Task { await unlock() } } label: { Label("Show code", systemImage: "lock") }
                        .controlSize(.small)
                } else if loaded {
                    Text("The stored code can't be read.").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            } else if !addingCode {
                Button { addingCode = true } label: { Label("Add one-time code", systemImage: "plus") }
                    .controlSize(.small)
            }
            if addingCode { codeEntry }
        }
    }

    private var codeEntry: some View {
        HStack(spacing: 6) {
            SecureField("otpauth://totp/… link or setup key", text: $codeInput)
                .textFieldStyle(.roundedBorder)
                .font(Theme.mono(12)).fontDesign(.monospaced)
            Button("Save") {
                guard let parsed = OneTimeCode(codeInput) else {
                    error = "That isn't an otpauth://totp link or a base32 setup key."
                    return
                }
                Task { await saveCode(parsed) }
            }
            .disabled(codeInput.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel") { addingCode = false; codeInput = "" }
        }
    }

    // MARK: Notes

    @ViewBuilder
    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notes").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            if editingNotes {
                TextEditor(text: $notesDraft)
                    .font(.system(size: 12))
                    .frame(minHeight: 80, maxHeight: 160)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                HStack {
                    Spacer()
                    Button("Cancel") { editingNotes = false }
                    Button("Save Notes") { Task { await saveNotes(notesDraft) } }
                }
            } else if entry.hasNotes {
                if unlocked, let notes {
                    Text(notes)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                    HStack {
                        Spacer()
                        Button("Edit") { notesDraft = notes; editingNotes = true }.controlSize(.small)
                    }
                } else if !unlocked {
                    Button { Task { await unlock() } } label: { Label("Show notes", systemImage: "lock") }
                        .controlSize(.small)
                }
            } else {
                Button {
                    Task {
                        guard await unlock() else { return }
                        notesDraft = ""
                        editingNotes = true
                    }
                } label: { Label("Add notes", systemImage: "plus") }
                .controlSize(.small)
            }
        }
    }

    /// Removing the setup can't be undone, and without it the user may be locked out of the account.
    private func confirmRemoveCode() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Remove the one-time code from \(entry.name)?"
        alert.informativeText = "The setup key is deleted from the Keychain. Unless another authenticator has it, you won't be able to make codes for this account any more."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: Keychain work (off the main thread)

    private func unlock() async -> Bool {
        if unlocked { return true }
        unlocked = await VaultUnlock.authenticate("show a credential from the \(AppIdentity.name) vault")
        return unlocked
    }

    private func load() async {
        guard unlocked, entry.hasOneTimeCode || entry.hasNotes else {
            code = nil
            notes = nil
            loaded = false
            return
        }
        let vault = vault, id = entry.id
        let result = await Task.detached { () -> Result<(OneTimeCode?, String?), Error> in
            Result { (try vault.oneTimeCode(for: id), try vault.notes(for: id)) }
        }.value
        // Locked again (or a newer load started) while the Keychain was read: keep nothing.
        guard !Task.isCancelled, unlocked else { return }
        switch result {
        case .success(let (c, n)): code = c; notes = n
        case .failure(let e): error = e.localizedDescription
        }
        loaded = true
    }

    private func saveCode(_ newCode: OneTimeCode?) async {
        let vault = vault, id = entry.id
        let failure = await Task.detached { () -> String? in
            do { try vault.setOneTimeCode(newCode, for: id); return nil } catch { return error.localizedDescription }
        }.value
        if let failure { error = failure; return }
        error = nil
        code = newCode
        codeInput = ""
        addingCode = false
        onChange()
    }

    private func saveNotes(_ text: String) async {
        let vault = vault, id = entry.id
        let failure = await Task.detached { () -> String? in
            do { try vault.setNotes(text, for: id); return nil } catch { return error.localizedDescription }
        }.value
        if let failure { error = failure; return }
        error = nil
        notes = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        editingNotes = false
        onChange()
    }
}

/// The current code, grouped for reading ("123 456"), with a ring counting
/// down to the next one and a copy button. Ticks once a second.
@MainActor
private struct LiveCode: View {
    let code: OneTimeCode
    @State private var copied = false

    var body: some View {
        // Tick on whole seconds, so the code changes the moment its period ends.
        TimelineView(.periodic(from: Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down)), by: 1)) { context in
            let now = context.date
            let remaining = code.secondsRemaining(at: now)
            let current = code.code(at: now)
            HStack(spacing: 10) {
                Text(Self.grouped(current))
                    .font(Theme.mono(20).weight(.semibold))
                    .monospacedDigit()
                    .textSelection(.enabled)
                Spacer()
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: CGFloat(remaining) / CGFloat(code.period))
                        .stroke(remaining <= 5 ? Color.red : Color.accentColor,
                                style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(remaining)").font(.system(size: 9, weight: .medium)).monospacedDigit()
                }
                .frame(width: 24, height: 24)
                .help("\(remaining)s until the next code")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code.code(at: .now), forType: .string)
                    copied = true
                    Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .help("Copy the code")
            }
            .padding(8)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// "123456" → "123 456"; "12345678" → "1234 5678".
    static func grouped(_ code: String) -> String {
        let size = code.count % 3 == 0 ? 3 : 4
        var out = ""
        for (i, c) in code.enumerated() {
            if i > 0, i % size == 0 { out.append(" ") }
            out.append(c)
        }
        return out
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
