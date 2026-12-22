import Foundation
import VisionHarnessCore

// MARK: - What a sent message carried, under its bubble
//
// The pictures and files a prompt carried show as thumbnails under the user's bubble. They are kept on disk the way
// the prompt history keeps them (`AttachmentStore`, stored once by content), so the bubble loads them from there —
// while the chat runs and when it is opened again, when the prompt history says which prompt carried what.

extension AppTransport {
    /// Keep `items` (off the main thread: a screenshot can be megabytes) and show them under message `id`.
    func showAttachments(_ items: [MessageAttachment], onMessage id: String, in vm: SessionVM) {
        guard !items.isEmpty else { return }
        let store = attachments
        Task { [weak vm] in
            let kept = await Task.detached(priority: .utility) { items.map { store.reference($0) } }.value
            vm?.setAttachments(id: id, kept)
        }
    }

    /// Messages that never reached the model, back to the composer: the words at once, and the pictures and files
    /// they carried as lines with their kept paths ("Attached image: /…", `ComposerLinks.recallText`) once they are
    /// kept (off the main thread) — the box shows them as cards and sends them as pictures again.
    func returnToBox(_ text: String, attachments items: [MessageAttachment], in vm: SessionVM) {
        guard !items.isEmpty else {
            handBack(text, to: vm)
            return
        }
        let store = attachments
        // Until it is back, the chat isn't an unused one that may go.
        returningToBox.insert(vm.id)
        Task { [weak self, weak vm] in
            let kept = await Task.detached(priority: .userInitiated) { items.map { store.reference($0) } }.value
            guard let self, let vm else { return }
            self.returningToBox.remove(vm.id)
            self.handBack(ComposerLinks.recallText(text, attachments: kept), to: vm)
        }
    }

    /// What a queue task's first bubble starts with, before its goal (see `goalLoop`).
    static let queueKickoffMarker = "🚀 queue: "

    /// A chat opened again: its log keeps only the words, so the prompt history's records say which of its messages
    /// carried which files (`SentAttachments.match`).
    func showKeptAttachments(in vm: SessionVM) {
        let records = promptHistory.records(inChat: vm.id).compactMap { record -> (text: String, files: [AttachmentReference])? in
            guard let files = record.attachmentFiles, !files.isEmpty else { return nil }
            return (record.text, files)
        }
        guard !records.isEmpty else { return }
        // Only prompts have records: a message sent into a running turn has none, so it never takes a later
        // prompt's files just because the words are the same.
        let users = vm.entries.filter { $0.message?.role == .user && $0.message?.steer == nil }
        // A queue task's record holds its goal; its bubble shows it after the queue marker.
        let texts = users.map { entry -> String in
            let text = entry.message?.text ?? ""
            return text.hasPrefix(Self.queueKickoffMarker) ? String(text.dropFirst(Self.queueKickoffMarker.count)) : text
        }
        let matched = SentAttachments.match(messages: texts, records: records)
        for (index, files) in matched { vm.setAttachments(id: users[index].id, files) }
    }
}
