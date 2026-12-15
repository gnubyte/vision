import XCTest
@testable import VisionHarnessCore

/// Folders and files linked from the composer: the lines a message carries for them, taking a message apart into its
/// words and chips and back, a draft kept with its chips, what a paste is, and which sent message carried which
/// pictures.
final class ComposerLinksTests: XCTestCase {

    // MARK: Lines

    func testEachLinkIsALineWithItsAbsolutePath() {
        XCTAssertEqual(ComposerLink.file("/Users/pat/notes/plan.md").line, "Attached file: /Users/pat/notes/plan.md")
        XCTAssertEqual(ComposerLink.folder("/code/api").line, "Attached folder: /code/api")
        XCTAssertEqual(ComposerLinks.parse(line: "Attached file: /a b/c.txt "), .file("/a b/c.txt"))
        XCTAssertEqual(ComposerLinks.parse(line: "Attached folder: /code/api"), .folder("/code/api"))
        XCTAssertNil(ComposerLinks.parse(line: "Attached file: notes/plan.md"), "only absolute paths")
        XCTAssertNil(ComposerLinks.parse(line: "Look at /code/api"))
        XCTAssertEqual(ComposerLink.file("/Users/pat/notes/plan.md").name, "plan.md")
        XCTAssertEqual(ComposerLink.folder("/").name, "/")
    }

    func testFilesAndFoldersMakeOneBlockAtTheEnd() {
        // The composer writes the file lines; the transport writes the folders' right under them.
        let withFiles = ComposerLinks.compose("Compare these", links: [.file("/a/one.swift"), .file("/b/two.swift")])
        XCTAssertEqual(withFiles, "Compare these\n\nAttached file: /a/one.swift\nAttached file: /b/two.swift")
        let sent = ChatFolders.compose(withFiles, folders: ["/code/api"])
        XCTAssertEqual(sent, withFiles + "\nAttached folder: /code/api")
        // A link the text already names isn't written twice; a folder and a file at one path are different links.
        XCTAssertEqual(ComposerLinks.compose(sent, links: [.file("/a/one.swift")]), sent)
        XCTAssertEqual(ComposerLinks.compose("x", links: [.file("/p"), .folder("/p"), .file("/p")]),
                       "x\n\nAttached file: /p\nAttached folder: /p")
        // Only links: the lines are the message.
        XCTAssertEqual(ComposerLinks.compose("  \n", links: [.file("/a")]), "Attached file: /a")
    }

    // MARK: Chips and lines agree

    func testASentMessageComesApartIntoWordsAndChipsAndBack() {
        let draft = "Merge the two\n\nkeep the tests"
        let sent = ChatFolders.compose(ComposerLinks.compose(draft, links: [.file("/a/one.swift")]),
                                       folders: ["/code/api", "/code/web"])
        let parts = ComposerLinks.split(sent)
        XCTAssertEqual(parts.body, draft)
        XCTAssertEqual(parts.links, [.file("/a/one.swift"), .folder("/code/api"), .folder("/code/web")])
        XCTAssertEqual(ComposerLinks.compose(parts.body, links: parts.links), sent)

        // The recalled prompt carries every path in full, and sending it again changes nothing.
        for link in parts.links { XCTAssertTrue(sent.contains(link.path)) }
        XCTAssertEqual(ChatFolders.compose(sent, folders: []), sent)
        XCTAssertEqual(ChatFolders.compose(sent, folders: ["/code/api"]), sent)
        XCTAssertEqual(ComposerLinks.compose(sent, links: parts.links), sent)
    }

    func testOnlyTheBlockAtTheEndBecomesChips() {
        let text = "Attached file: /mid/one.txt\nis what I meant\n\nAttached folder: /code/api"
        let parts = ComposerLinks.split(text)
        XCTAssertEqual(parts.body, "Attached file: /mid/one.txt\nis what I meant")
        XCTAssertEqual(parts.links, [.folder("/code/api")])
        // No block: the text as it is.
        XCTAssertEqual(ComposerLinks.split("Just words").body, "Just words")
        XCTAssertEqual(ComposerLinks.split("Just words").links, [])
        // Only links.
        let only = ComposerLinks.split("Attached file: /a\nAttached folder: /b\n")
        XCTAssertEqual(only.body, "")
        XCTAssertEqual(only.links, [.file("/a"), .folder("/b")])
        // A relative path isn't a link, so it ends the block.
        XCTAssertEqual(ComposerLinks.split("x\nAttached file: rel.txt\nAttached file: /abs").links, [.file("/abs")])
    }

    func testWindowsLineEndingsComeBackAsTheyWere() {
        let draft = "line one\r\nline two"
        let sent = ComposerLinks.compose(draft, links: [.file("/a")])
        XCTAssertEqual(ComposerLinks.split(sent).body, draft)
        let pasted = "line one\r\nline two\r\n\r\nAttached file: /a\r\nAttached folder: /b"
        XCTAssertEqual(ComposerLinks.split(pasted).body, draft)
        XCTAssertEqual(ComposerLinks.split(pasted).links, [.file("/a"), .folder("/b")])
    }

    // MARK: A draft kept with its chips

    func testADraftKeptOnDiskSpellsOutItsChips() {
        let chips: [ComposerLink] = [.folder("/code/api"), .file("/n/plan.md")]
        let kept = ComposerLinks.compose("Half a thought", links: chips)
        // Back in the same box, chips and all: the lines come off.
        XCTAssertEqual(ComposerLinks.restore(kept, chips: chips), "Half a thought")
        // After a relaunch the chips are gone: the paths stay in the text.
        XCTAssertEqual(ComposerLinks.restore(kept, chips: []), kept)
        // Only the lines the chips stand for come off.
        XCTAssertEqual(ComposerLinks.restore(kept, chips: [.folder("/code/api")]),
                       "Half a thought\n\nAttached file: /n/plan.md")
        // Nothing but chips was in the box.
        XCTAssertEqual(ComposerLinks.restore(ComposerLinks.compose("", links: chips), chips: chips), "")
    }

    // MARK: Pictures written out as lines (a recalled prompt)

    func testAPictureIsALineToo() {
        XCTAssertEqual(ComposerLink.image("/kept/ab-shot.png").line, "Attached image: /kept/ab-shot.png")
        XCTAssertEqual(ComposerLinks.parse(line: "Attached image: /My Shots/a b.png "), .image("/My Shots/a b.png"))
        XCTAssertNil(ComposerLinks.parse(line: "Attached image: shots/a.png"), "only absolute paths")
        XCTAssertNil(ComposerLinks.parse(line: "attached image: /a.png"), "the prefix as written")
        // The older lines read as they always did.
        XCTAssertEqual(ComposerLinks.parse(line: "Attached folder: /code/api"), .folder("/code/api"))
        XCTAssertEqual(ComposerLinks.parse(line: "Attached file: /n/plan.md"), .file("/n/plan.md"))
    }

    func testPicturesFilesAndFoldersRoundTrip() {
        let links: [ComposerLink] = [.image("/Users/pat/Library/Vision/attachments/0123456789abcdef-Pasted-Image-1.png"),
                                     .image("/Volumes/My Disk/shots/before & after.jpg"),
                                     .file("/Users/pat/notes/plan v2.md"),
                                     .folder("/Users/pat/code/my api")]
        let draft = "Why does the second one look off?\n\nCompare with the plan"
        let sent = ComposerLinks.compose(draft, links: links)
        XCTAssertEqual(sent, draft + "\n\n" + links.map(\.line).joined(separator: "\n"))
        let parts = ComposerLinks.split(sent)
        XCTAssertEqual(parts.body, draft)
        XCTAssertEqual(parts.links, links)
        XCTAssertEqual(ComposerLinks.compose(parts.body, links: parts.links), sent)
        // Sending it again with the same pictures doesn't write them twice.
        XCTAssertEqual(ComposerLinks.compose(sent, links: links), sent)
        // A kept draft whose pictures are still in the box loses their lines; after a relaunch it keeps them.
        XCTAssertEqual(ComposerLinks.restore(sent, chips: links), draft)
        XCTAssertEqual(ComposerLinks.restore(sent, chips: []), sent)
        XCTAssertEqual(ComposerLinks.restore(sent, chips: [links[0]]),
                       ComposerLinks.compose(draft, links: Array(links.dropFirst())))
    }

    func testThePicturesAndFilesATextNames() {
        let text = """
        Attached image: /a/one.png
        look at both
        Attached folder: /code/api
        Attached file: /n/plan.md
        Attached image: /a/one.png
        Attached image: /b/two words.png
        """
        XCTAssertEqual(ComposerLinks.referenced(in: text), [.image("/a/one.png"), .file("/n/plan.md"),
                                                            .image("/b/two words.png")])
        XCTAssertEqual(ComposerLinks.referenced(in: "nothing here"), [])
        XCTAssertFalse(ComposerLinks.mayName("plain words"))
    }

    func testARecalledPromptWritesOutWhatItCarried() {
        let shot = AttachmentReference(name: "shot.png", kind: .image, bytes: 10,
                                       path: "/kept/0123456789abcdef-shot.png")
        let log = AttachmentReference(name: "build log.txt", kind: .file, bytes: 4, path: "/kept/fedcba9876543210-build-log.txt")
        let lost = AttachmentReference(name: "gone.png", kind: .image, bytes: 3, path: nil)
        let back = ComposerLinks.recallText("Fix this", attachments: [shot, log, lost])
        XCTAssertEqual(back, "Fix this\n\nAttached image: /kept/0123456789abcdef-shot.png\n"
                       + "Attached file: /kept/fedcba9876543210-build-log.txt")
        // A prompt that was sent with its lines comes back the same.
        XCTAssertEqual(ComposerLinks.recallText(back, attachments: [shot, log]), back)
        // Nothing kept: the words as they were.
        XCTAssertEqual(ComposerLinks.recallText("Just words ", attachments: [lost]), "Just words ")
        // Folder lines stay under the words, pictures go under them.
        XCTAssertEqual(ComposerLinks.recallText("x\n\nAttached folder: /code", attachments: [shot]),
                       "x\n\nAttached folder: /code\nAttached image: /kept/0123456789abcdef-shot.png")
    }

    func testAPictureTypedByPathComesBackOnce() {
        // "Attached image: /Users/pat/Desktop/shot 1.png" typed into a prompt went as a picture, kept as a copy.
        let typed = "Look\n\nAttached image: /Users/pat/Desktop/shot 1.png"
        let copy = AttachmentReference(name: "shot 1.png", kind: .image, bytes: 9,
                                       path: "/kept/0123456789abcdef-shot-1.png")
        XCTAssertTrue(ComposerLinks.covers(.image("/Users/pat/Desktop/shot 1.png"), copy))
        XCTAssertEqual(ComposerLinks.recallText(typed, attachments: [copy]), typed, "not a second line for the copy")
        // A HEIC named by path went re-encoded as PNG.
        let heic = AttachmentReference(name: "IMG_1.png", kind: .image, bytes: 9, path: "/kept/fedcba9876543210-IMG_1.png")
        XCTAssertTrue(ComposerLinks.covers(.image("/p/IMG_1.HEIC"), heic))
        // A different picture that only shares the name with a kept file's line stays its own.
        let other = AttachmentReference(name: "shot.png", kind: .image, bytes: 9, path: "/kept/1111111111111111-shot.png")
        XCTAssertFalse(ComposerLinks.covers(.image("/kept/0123456789abcdef-shot.png"), other))
        XCTAssertEqual(ComposerLinks.recallText("x\n\nAttached image: /kept/0123456789abcdef-shot.png", attachments: [other]),
                       "x\n\nAttached image: /kept/0123456789abcdef-shot.png\nAttached image: /kept/1111111111111111-shot.png")
        // A picture not kept by the store is only ever its own path.
        XCTAssertFalse(ComposerLinks.covers(.image("/a/shot.png"),
                                            AttachmentReference(name: "shot.png", kind: .image, bytes: 1, path: "/b/shot.png")))
    }

    func testTakingALineOutOfThePrompt() {
        let text = "Look\n\nAttached image: /a.png\nAttached file: /b c.md"
        XCTAssertEqual(ComposerLinks.removing(.file("/b c.md"), from: text), "Look\n\nAttached image: /a.png")
        XCTAssertEqual(ComposerLinks.removing(.image("/a.png"), from: text), "Look\n\nAttached file: /b c.md")
        // The last line goes with the blank line above it.
        XCTAssertEqual(ComposerLinks.removing(.image("/a.png"), from: "Look\n\nAttached image: /a.png"), "Look")
        // In the middle, the rest stays as it was.
        XCTAssertEqual(ComposerLinks.removing(.image("/a.png"), from: "one\r\nAttached image: /a.png\r\ntwo"),
                       "one\r\ntwo")
        XCTAssertEqual(ComposerLinks.removing(.image("/a.png"), from: "Attached image: /a.png\nrest"), "rest")
        // A line it doesn't name: nothing changes.
        XCTAssertEqual(ComposerLinks.removing(.image("/z.png"), from: text), text)
    }

    func testAKeptFileGoesBackUnderItsOwnName() {
        XCTAssertEqual(AttachmentStore.attachedName(ofKeptFile: "/s/attachments/0123456789abcdef-Pasted-Image-1.png"),
                       "Pasted-Image-1.png")
        XCTAssertEqual(AttachmentStore.attachedName(ofKeptFile: "/Users/pat/Desktop/shot.png"), "shot.png")
        XCTAssertEqual(AttachmentStore.attachedName(ofKeptFile: "/x/0123456789abcdeg-a.png"), "0123456789abcdeg-a.png")
        // Sent again under that name, a picture is kept at the very same path.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AttachmentStore(root: root)
        let first = store.reference(MessageAttachment(kind: .image, name: "Pasted Image 1.png", data: Data([1, 2, 3])))
        let path = try! XCTUnwrap(first.path)
        let again = store.reference(MessageAttachment(kind: .image, name: AttachmentStore.attachedName(ofKeptFile: path),
                                                      data: Data([1, 2, 3])))
        XCTAssertEqual(again.path, path)
    }

    // MARK: What a paste is

    func testWhatAPasteIs() {
        // Finder: the files, never the name it puts beside them.
        XCTAssertEqual(ComposerPaste.choice(types: ["public.file-url", "public.utf8-plain-text"], string: "plan.md"),
                       .files)
        // A screenshot or Preview's Copy: the picture.
        XCTAssertEqual(ComposerPaste.choice(types: ["public.png", "public.tiff"], string: nil), .image)
        XCTAssertEqual(ComposerPaste.choice(types: ["NeXT TIFF v4.0 pasteboard type"], string: ""), .image)
        // A browser's Copy Image puts the picture's address beside it.
        XCTAssertEqual(ComposerPaste.choice(types: ["public.tiff", "public.utf8-plain-text"],
                                            string: "https://example.com/cat.png"), .image)
        // A spreadsheet puts a picture of the cells beside the words: the words.
        XCTAssertEqual(ComposerPaste.choice(types: ["public.utf8-plain-text", "public.tiff"],
                                            string: "Q1\t1200\nQ2\t1400"), .text)
        XCTAssertEqual(ComposerPaste.choice(types: ["public.utf8-plain-text"], string: "hello"), .text)
        XCTAssertEqual(ComposerPaste.choice(types: [], string: nil), .text)
    }

    // MARK: Which sent message carried which pictures

    func testKeptAttachmentsGoBackToTheMessagesThatCarriedThem() {
        let shot = AttachmentReference(name: "shot.png", kind: .image, bytes: 10, path: "/kept/shot.png")
        let log = AttachmentReference(name: "log.txt", kind: .file, bytes: 4, path: "/kept/log.txt")
        let messages = ["Fix this", "Thanks", "Fix this", "And this"]
        let matched = SentAttachments.match(messages: messages, records: [
            (text: "Fix this", files: [shot]),
            (text: "Thanks", files: []),
            (text: "Gone after compaction", files: [log]),
            (text: "Fix this", files: [log]),
        ])
        XCTAssertEqual(matched, [0: [shot], 2: [log]])
        XCTAssertEqual(SentAttachments.match(messages: [], records: [(text: "x", files: [shot])]), [:])
    }
}
