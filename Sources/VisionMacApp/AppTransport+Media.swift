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

    /// A chat opened again: its log keeps only the words, so the prompt history's records say which of its messages
    /// carried which files (`SentAttachments.match`).
    func showKeptAttachments(in vm: SessionVM) {
        let records = promptHistory.records(inChat: vm.id).compactMap { record -> (text: String, files: [AttachmentReference])? in
            guard let files = record.attachmentFiles, !files.isEmpty else { return nil }
            return (record.text, files)
        }
        guard !records.isEmpty else { return }
        let users = vm.entries.filter { $0.message?.role == .user }
        let matched = SentAttachments.match(messages: users.map { $0.message?.text ?? "" }, records: records)
        for (index, files) in matched { vm.setAttachments(id: users[index].id, files) }
    }
}
