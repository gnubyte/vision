import XCTest
import AppKit
@testable import VisionMacApp
@testable import VisionHarnessCore

/// Pictures and files pasted or dropped into the composer, the pictures a sent message carried, and copying a picture.
@MainActor
final class ComposerMediaHostTests: XCTestCase {
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("vision-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
    }

    private func png() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    // MARK: Pasting

    func testAPictureOnTheClipboardIsAttachedNotTyped() {
        let data = png()
        pasteboard.setData(data, forType: .png)
        guard case .image(let read) = ComposerPasteboard.media(in: pasteboard) else {
            return XCTFail("a picture should be taken as a picture")
        }
        XCTAssertEqual(read, data)

        // The prompt's own Paste offers it (a plain-text view on its own doesn't read pictures) and hands it over.
        let field = ComposerTextView()
        field.isEditable = true
        var taken: [ComposerMedia] = []
        field.onMedia = { taken.append($0) }
        XCTAssertTrue(field.readablePasteboardTypes.contains(.png))
        XCTAssertTrue(field.readablePasteboardTypes.contains(.tiff))
        XCTAssertTrue(field.takeMedia(from: pasteboard))
        XCTAssertEqual(taken.count, 1)

        // Not while the field takes no typing.
        field.isEditable = false
        XCTAssertFalse(field.takeMedia(from: pasteboard))
    }

    func testTextIsLeftToTheTextSystem() {
        pasteboard.setString("just words", forType: .string)
        XCTAssertNil(ComposerPasteboard.media(in: pasteboard))
        let field = ComposerTextView()
        field.isEditable = true
        field.onMedia = { _ in XCTFail("text isn't media") }
        XCTAssertFalse(field.takeMedia(from: pasteboard))
    }

    func testFilesFromFinderAreFiles() throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vision-\(UUID().uuidString).txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        pasteboard.writeObjects([file as NSURL])
        guard case .files(let urls) = ComposerPasteboard.media(in: pasteboard) else {
            return XCTFail("a file from Finder should be taken as a file")
        }
        XCTAssertEqual(urls.map(\.standardizedFileURL.path), [file.standardizedFileURL.path])
    }

    func testEachDroppedFileJoinsByWhatItIs() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vision-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("api", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let picture = root.appendingPathComponent("shot.png")
        try png().write(to: picture)
        let notes = root.appendingPathComponent("plan.md")
        try "# plan".write(to: notes, atomically: true, encoding: .utf8)

        let roles = await ComposerPasteboard.roles(of: [folder, picture, notes])
        XCTAssertEqual(roles.map(\.url), [folder, picture, notes])
        XCTAssertEqual(roles.map { "\($0.role)" }, ["folder", "image", "file"])
    }

    // MARK: Under a sent message

    func testAMessageShowsWhatItCarriedAndKeepsItWhenMessagesMerge() {
        let shot = AttachmentReference(name: "shot.png", kind: .image, bytes: 10, path: "/kept/shot.png")
        let log = AttachmentReference(name: "log.txt", kind: .file, bytes: 4, path: "/kept/log.txt")
        let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
        let id = vm.appendMessage(.user, "Fix this")
        vm.setAttachments(id: id, [shot])
        XCTAssertEqual(vm.entries.first?.message?.attachments, [shot])

        // Two messages the agent read as one keep both messages' attachments.
        vm.appendSteer(id: "m1", text: "and this")
        vm.setAttachments(id: "m1", [shot])
        vm.appendSteer(id: "m2", text: "and the log")
        vm.setAttachments(id: "m2", [log])
        vm.markSteersRead(ids: ["m1", "m2"])
        XCTAssertEqual(vm.entries.first { $0.id == "m1" }?.message?.attachments, [shot, log])

        // A copy that lands after its message was read with another goes to the bubble holding both.
        let late = AttachmentReference(name: "late.png", kind: .image, bytes: 3, path: "/kept/late.png")
        vm.appendSteer(id: "m3", text: "first")
        vm.appendSteer(id: "m4", text: "second")
        vm.markSteersRead(ids: ["m3", "m4"])
        vm.setAttachments(id: "m4", [late])
        vm.setAttachments(id: "m3", [shot])
        XCTAssertEqual(vm.entries.first { $0.id == "m3" }?.message?.attachments, [late, shot])
    }

    // MARK: Pictures a prompt names by path

    func testAPictureNamedByPathGoesAsAPictureAgain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appendingPathComponent("0123456789abcdef-Pasted-Image-1.png")
        try png().write(to: kept)
        let notPicture = folder.appendingPathComponent("notes.txt")
        try Data("words".utf8).write(to: notPicture)
        let gone = folder.appendingPathComponent("gone.png").path

        let loaded = await ReferencedPictures.load([kept.path, gone, notPicture.path])
        XCTAssertEqual(loaded.attachments, [MessageAttachment(kind: .image, name: "Pasted-Image-1.png", data: png())])
        XCTAssertEqual(loaded.missing, [gone, notPicture.path])
    }

    func testFilesTheCardsLinkToAreReadOffTheDisk() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("plan.md")
        try Data(repeating: 7, count: 1234).write(to: file)
        let read = await LinkedFileInfo.read(file.path)
        XCTAssertEqual(read, LinkedFileInfo(exists: true, isFolder: false, bytes: 1234, packageKind: nil))
        let dir = await LinkedFileInfo.read(folder.path)
        XCTAssertTrue(dir.exists && dir.isFolder)
        let missing = await LinkedFileInfo.read(folder.appendingPathComponent("nope").path)
        XCTAssertFalse(missing.exists)
    }

    // MARK: Copying a picture

    func testAPictureKnowsItsOwnType() {
        XCTAssertEqual(ImageClipboard.type(of: png()), "public.png")
        XCTAssertNil(ImageClipboard.type(of: Data("not a picture".utf8)))
    }
}
