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

    /// The note a row shows in place of blob `ref` it couldn't read. The blob's name rides along at its end, so the
    /// next write of the chat stores the reference again rather than the note: a blob that was only unreadable for a
    /// moment (out of file descriptors, a permission glitch) is back at the next load instead of being swept away.
    /// The note goes through the timeline, the model's transcript and a resync's rebuilt rows as plain text, which
    /// is why the name is in the text and not beside it.
    public static func unavailable(_ ref: String) -> String {
        isValidRef(ref) ? "\(unavailableNote) [\(ref)]" : unavailableNote
    }

    /// The blob a row's text says couldn't be read (`unavailable(_:)`), if that is what the text is.
    public static func unavailableRef(_ text: String) -> String? {
        let tail = 67   // " [" + 64 hex digits + "]"
        guard text.utf8.count == unavailableNote.utf8.count + tail, text.hasPrefix(unavailableNote + " ["),
              text.hasSuffix("]") else { return nil }
        let ref = String(text.dropFirst(unavailableNote.count + 2).dropLast())
        return isValidRef(ref) ? ref : nil
    }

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
        try write(data: Data(text.utf8), ref: ref, in: directory)
    }

    /// The blob name for raw bytes: the SHA-256 of all of them, in hex.
    public static func ref(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Write `data` as the blob `ref` unless it is already there. Throws when the disk refuses.
    public static func write(data: Data, ref: String, in directory: URL) throws -> Int {
        let target = url(ref, in: directory)
        if FileManager.default.fileExists(atPath: target.path) { return 0 }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        return data.count
    }

    // MARK: Sealed rows
    //
    // Rows only ever change near the end of a chat (a tool row getting its output, an answer its footer), so the
    // older ones are sealed in runs of a fixed size: each run is written once as a blob holding a JSON array of rows,
    // and the chat's file lists the runs (`sealed`) before its own `items`. A save then rewrites only the newest rows,
    // however long the chat has grown; before this, every save of a multi-hour chat rewrote all of it.

    /// The rows of the sealed runs `refs`, oldest first, decoded as `Row`. Nil when one can't be read or decoded:
    /// the chat is then incomplete, and is treated like a file that can't be read rather than shown with a gap. One
    /// failed read is tried again after a moment (out of file descriptors for an instant shouldn't lose a chat).
    public static func readSealed<Row: Decodable>(_ refs: [String], as: Row.Type, in directory: URL) -> [Row]? {
        var rows: [Row] = []
        for ref in refs {
            guard isValidRef(ref) else { return nil }
            var data = try? Data(contentsOf: url(ref, in: directory))
            if data == nil {
                usleep(50_000)
                data = try? Data(contentsOf: url(ref, in: directory))
            }
            guard let data, let run = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
            rows += run
        }
        return rows
    }
}
