import Foundation

// MARK: - The pictures and clips of a chat's work, on disk
//
// A chat shows its work after each turn, so these add up in a way that attachments never did. They are kept by chat, and go
// when the chat is deleted: `attachments/work/<chat>/`. The clips have one more folder in there, `takes`, for every one
// the agent recorded, also the tries nobody looked at again. A take that goes on a card is kept with the cards too, under
// a second name for the same file, so the oldest takes can be cleared out when they fill more than `roomForTakes`.

public struct WorkFiles: Sendable {
    /// `attachments/work`.
    public let root: URL

    static let folderName = "work"
    static let takesName = "takes"
    /// The most the takes of all chats may fill, in bytes.
    public static let roomForTakes = 2 << 30

    public init(attachments: URL) {
        root = attachments.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    /// What is on the chat's cards.
    public func cards(of chat: String) -> AttachmentStore { AttachmentStore(root: folder(of: chat)) }

    /// Where `record_video` keeps the clips it makes in the chat.
    public func takes(of chat: String) -> AttachmentStore {
        AttachmentStore(root: folder(of: chat).appendingPathComponent(Self.takesName, isDirectory: true))
    }

    private func folder(of chat: String) -> URL {
        root.appendingPathComponent(AttachmentStore.keptName(chat), isDirectory: true)
    }

    static func isTakes(_ folder: URL) -> Bool {
        folder.lastPathComponent == takesName
            && folder.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == folderName
    }

    /// A take that goes on a card of the chat: kept with the cards from now on. A clip that is somewhere else stays there,
    /// and so does one the disk refuses a second name for.
    public func putOnCard(_ clip: AttachmentReference, of chat: String) -> AttachmentReference {
        guard let path = clip.path else { return clip }
        let take = URL(fileURLWithPath: path)
        guard Self.isTakes(take.deletingLastPathComponent()) else { return clip }
        let place = folder(of: chat).appendingPathComponent(take.lastPathComponent)
        let files = FileManager.default
        if !files.fileExists(atPath: place.path) {
            do {
                try files.linkItem(at: take, to: place)
            } catch {
                // (A disk that knows no second names: a copy, then.)
                guard (try? files.copyItem(at: take, to: place)) != nil else {
                    try? files.removeItem(at: place)
                    return clip
                }
            }
        }
        var kept = clip
        kept.path = place.path
        return kept
    }

    /// The chat was deleted.
    public func remove(_ chat: String) {
        try? FileManager.default.removeItem(at: folder(of: chat))
    }

    /// Clear out the oldest takes, of any chat, until the rest fits. Reads the disk.
    public func trimTakes(to room: Int = WorkFiles.roomForTakes) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        var takes: [(file: URL, bytes: Int, at: Date)] = []
        for chat in (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let folder = chat.appendingPathComponent(Self.takesName, isDirectory: true)
            for file in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? [] {
                let values = try? file.resourceValues(forKeys: keys)
                takes.append((file: file, bytes: values?.fileSize ?? 0, at: values?.contentModificationDate ?? .distantPast))
            }
        }
        var filled = takes.reduce(0) { $0 + $1.bytes }
        for take in takes.sorted(by: { $0.at < $1.at }) {
            guard filled > room else { return }
            try? files.removeItem(at: take.file)
            filled -= take.bytes
        }
    }
}
