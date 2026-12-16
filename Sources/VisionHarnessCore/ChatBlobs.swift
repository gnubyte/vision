import Foundation
import CryptoKit

// MARK: - Large tool output, kept beside a chat's file
//
// A chat's file is rewritten whole each time it is saved. Tool output is most of its bytes (a row keeps up to 40 KB of
// it), so a long chat used to rewrite megabytes of output that never changed, every time a row was added. Output over
// `threshold` is written once, to a file named by the SHA-256 of its bytes, in a folder next to the chat's file
// (`<id>.json` → `<id>.blobs/<hash>.txt`); the row keeps only the hash. The same bytes always land in the same file, so
// writing one again is a no-op, and a file is never changed once written.
//
// Shared by the app's conversation log, which writes and reads these, and `chat_search`, which reads them.

public enum ChatBlobs {
    /// Output at least this many UTF-8 bytes long goes to a blob; anything shorter stays in the row.
    public static let threshold = 4 * 1024

    /// What a row shows when its blob is gone (deleted by hand, a partial backup): a short note, never a failure.
    public static let unavailableNote = "(This output is no longer available: its stored copy is missing.)"

    /// The folder a chat file's blobs live in: `<id>.json` → `<id>.blobs`.
    public static func directory(forChatFile file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("blobs")
    }

    /// The file one blob is stored in.
    public static func url(_ ref: String, in directory: URL) -> URL {
        directory.appendingPathComponent(ref + ".txt")
    }

    /// Whether `text` is long enough to be stored as a blob.
    public static func belongsInBlob(_ text: String) -> Bool {
        text.utf8.count >= threshold
    }

    /// The blob name for `text`: the SHA-256 of all its UTF-8 bytes, in hex.
    public static func ref(for text: String) -> String {
        var text = text
        // A native string hashes in place; a bridged one is made contiguous first.
        return text.withUTF8 { bytes in
            SHA256.hash(data: UnsafeRawBufferPointer(bytes)).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// A name this build could have written: 64 hex digits. Anything else in a row is ignored rather than turned
    /// into a path.
    public static func isValidRef(_ ref: String) -> Bool {
        ref.utf8.count == 64 && ref.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A blob's text, or nil when it can't be read.
    public static func read(_ ref: String, in directory: URL) -> String? {
        guard isValidRef(ref), let data = try? Data(contentsOf: url(ref, in: directory)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Write `text` as the blob `ref` unless it is already there. Throws when the disk refuses.
    public static func write(_ text: String, ref: String, in directory: URL) throws -> Int {
        let target = url(ref, in: directory)
        if FileManager.default.fileExists(atPath: target.path) { return 0 }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = Data(text.utf8)
        try data.write(to: target, options: .atomic)
        return data.count
    }
}
