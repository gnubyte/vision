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
