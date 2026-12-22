import XCTest
@testable import VisionHarnessCore

/// The pictures and clips a chat makes of its work, on disk: they go with the chat, and what nobody looks at again doesn't
/// fill the disk.
final class WorkFilesTests: XCTestCase {
    private func isThere(_ path: String?) -> Bool { path.map { FileManager.default.fileExists(atPath: $0) } ?? false }

    /// A clip as `record_video` leaves it, `daysOld`.
    private func take(_ text: String, in files: WorkFiles, of chat: String, from folder: FleetTestDirectory,
                      daysOld: Double = 0) throws -> AttachmentReference {
        let made = try folder.write("recorded.mp4", text)
        let kept = try XCTUnwrap(files.takes(of: chat).keep(fileAt: made, name: "Godot.mp4", moving: true))
        let date = Date(timeIntervalSinceNow: -daysOld * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: try XCTUnwrap(kept.path))
        return kept
    }

    func testATakeThatGoesOnACardOutlivesTheTakes() throws {
        let folder = FleetTestDirectory("vision-work-files")
        defer { folder.remove() }
        let files = WorkFiles(attachments: folder.folder("attachments"))
        let clip = try take("the good one", in: files, of: "chat-1", from: folder)
        XCTAssertTrue(try XCTUnwrap(clip.path).contains("/attachments/work/chat-1/takes/"), clip.path ?? "")

        let card = files.putOnCard(clip, of: "chat-1")
        XCTAssertNotEqual(card.path, clip.path)
        XCTAssertEqual(card.name, clip.name)
        XCTAssertEqual(files.putOnCard(clip, of: "chat-1"), card, "once is enough")
        files.trimTakes(to: 0)
        XCTAssertFalse(isThere(clip.path))
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(card.url), encoding: .utf8), "the good one")
        // A video the work made lies in the project, and stays there.
        let own = AttachmentReference(name: "trailer.mp4", kind: .file, bytes: 1, path: "/p/out/trailer.mp4")
        XCTAssertEqual(files.putOnCard(own, of: "chat-1"), own)
    }

    func testTheOldestTakesAreClearedOutWhenTheyFillTooMuch() throws {
        let folder = FleetTestDirectory("vision-work-files")
        defer { folder.remove() }
        let files = WorkFiles(attachments: folder.folder("attachments"))
        let old = try take(String(repeating: "a", count: 1_000), in: files, of: "chat-1", from: folder, daysOld: 9)
        let newer = try take(String(repeating: "b", count: 1_000), in: files, of: "chat-2", from: folder, daysOld: 5)
        let newest = try take(String(repeating: "c", count: 1_000), in: files, of: "chat-1", from: folder)
        files.trimTakes(to: 3_000)
        XCTAssertTrue(isThere(old.path), "they fit")
        files.trimTakes(to: 2_500)
        XCTAssertEqual([old, newer, newest].map { isThere($0.path) }, [false, true, true], "over all chats")
    }

    func testADeletedChatTakesItsOwnAndNoOthers() throws {
        let folder = FleetTestDirectory("vision-work-files")
        defer { folder.remove() }
        let files = WorkFiles(attachments: folder.folder("attachments"))
        let picture = MessageAttachment(kind: .image, name: "page.png", data: Data([1, 2, 3]))
        let mine = files.cards(of: "chat-1").reference(picture)
        let clip = try take("mine", in: files, of: "chat-1", from: folder)
        let other = files.cards(of: "chat-2").reference(picture)
        // What the user attached lies above these folders, and is shared by every chat.
        let attached = AttachmentStore(root: folder.folder("attachments")).reference(picture)
        files.remove("chat-1")
        XCTAssertEqual([mine, clip, other, attached].map { isThere($0.path) }, [false, false, true, true])
    }
}
