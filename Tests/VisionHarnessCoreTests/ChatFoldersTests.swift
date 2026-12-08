import XCTest
@testable import VisionHarnessCore

/// The folders a chat works in besides its own: the line a message carries for each, which folders may join, and how
/// the list grows.
final class ChatFoldersTests: XCTestCase {
    private let home = "/Users/pat"

    func testEachFolderBecomesALineAtTheEnd() {
        XCTAssertEqual(ChatFolders.compose("Merge the two", folders: ["/code/api", "/code/web"]),
                       "Merge the two\n\nAttached folder: /code/api\nAttached folder: /code/web")
        // Trailing space and newlines go; what was typed stays as it was.
        XCTAssertEqual(ChatFolders.compose("  Look at this \n\n", folders: ["/code/api"]),
                       "  Look at this\n\nAttached folder: /code/api")
        // Only folders: the lines are the message.
        XCTAssertEqual(ChatFolders.compose("", folders: ["/code/api"]), "Attached folder: /code/api")
        // No folders: the text as typed (trailing whitespace trimmed).
        XCTAssertEqual(ChatFolders.compose("Hello\n", folders: []), "Hello")
    }

    func testARecalledPromptDoesntGetItsLineTwice() {
        let sent = ChatFolders.compose("Merge the two", folders: ["/code/api"])
        XCTAssertEqual(ChatFolders.compose(sent, folders: ["/code/api"]), sent)
        XCTAssertEqual(ChatFolders.compose(sent, folders: ["/code/api", "/code/web"]),
                       sent + "\nAttached folder: /code/web")
        XCTAssertEqual(ChatFolders.compose("x", folders: ["/code/api", "/code/api"]), "x\n\nAttached folder: /code/api")
    }

    func testTheLinesAreReadBack() {
        let text = "Merge\r\n\r\nAttached folder: /code/api\r\nAttached folder: /code/web \nAttached folder: code/rel\nnot: /x"
        XCTAssertEqual(ChatFolders.named(in: text), ["/code/api", "/code/web"])
        XCTAssertEqual(ChatFolders.named(in: "Nothing here"), [])
    }

    func testPathsAreNormalizedAsText() {
        XCTAssertEqual(ChatFolders.normalize("/code/app/", home: home), "/code/app")
        XCTAssertEqual(ChatFolders.normalize("/code//app/./src/..", home: home), "/code/app")
        XCTAssertEqual(ChatFolders.normalize("~/code", home: home), "/Users/pat/code")
        XCTAssertEqual(ChatFolders.normalize("~", home: home), "/Users/pat")
        XCTAssertEqual(ChatFolders.normalize("  /code/app \n", home: home), "/code/app")
        // Links aren't followed: the folder is kept as it was given.
        XCTAssertEqual(ChatFolders.normalize("/private/var/folders/x", home: home), "/private/var/folders/x")
        XCTAssertEqual(ChatFolders.normalize("/", home: home), "/")
    }

    func testFoldersTooWideToWorkInAreRefused() {
        XCTAssertNotNil(ChatFolders.refusal("/", home: home))
        XCTAssertNotNil(ChatFolders.refusal("/Volumes", home: home))
        XCTAssertNotNil(ChatFolders.refusal("/Volumes/Backup", home: home))
        XCTAssertNil(ChatFolders.refusal("/Volumes/Backup/work", home: home))
        XCTAssertEqual(ChatFolders.refusal("/Users/pat/", home: home),
                       "/Users/pat is your whole home folder. Add the folder you're working in instead.")
        XCTAssertNotNil(ChatFolders.refusal("~", home: home))
        XCTAssertNotNil(ChatFolders.refusal("/Users", home: home))
        XCTAssertNotNil(ChatFolders.refusal("/System/Library", home: home))
        XCTAssertNotNil(ChatFolders.refusal("/etc", home: home))
        XCTAssertNotNil(ChatFolders.refusal("/private/etc", home: home))
        XCTAssertNotNil(ChatFolders.refusal("/usr/bin", home: home))
        XCTAssertNotNil(ChatFolders.refusal("code/app", home: home))
        // Folders people work in are fine, including under /usr/local and the temporary folders.
        XCTAssertNil(ChatFolders.refusal("/Users/pat/code", home: home))
        XCTAssertNil(ChatFolders.refusal("/Users/pat/code/app", home: home))
        XCTAssertNil(ChatFolders.refusal("/usr/local/src/thing", home: home))
        XCTAssertNil(ChatFolders.refusal("/private/var/folders/ab/T/work", home: home))
        XCTAssertNil(ChatFolders.refusal("/Users/sam/shared", home: home))
        XCTAssertNil(ChatFolders.refusal("/Systemic", home: home))
    }

    func testTheListGrowsWithoutRepeatsOrOverlaps() {
        // Kept once, in order; trailing slashes don't make a second folder.
        XCTAssertEqual(ChatFolders.merge(["/code/api"], adding: ["/code/web", "/code/api/"], project: nil, home: home),
                       ["/code/api", "/code/web"])
        // Inside the project or inside a listed folder: covered already.
        XCTAssertEqual(ChatFolders.merge([], adding: ["/code/app/src", "/code/api"], project: "/code/app", home: home),
                       ["/code/api"])
        XCTAssertEqual(ChatFolders.merge(["/code/api"], adding: ["/code/api/v2"], project: nil, home: home), ["/code/api"])
        // One that holds listed folders takes their place.
        XCTAssertEqual(ChatFolders.merge(["/code/api", "/code/web", "/notes"], adding: ["/code"], project: nil, home: home),
                       ["/notes", "/code"])
        // A sibling with a longer name isn't inside.
        XCTAssertEqual(ChatFolders.merge(["/code/app"], adding: ["/code/app2"], project: nil, home: home),
                       ["/code/app", "/code/app2"])
        // Refused folders never join, even from a stored list.
        XCTAssertEqual(ChatFolders.merge(["/Users/pat", "/code/api"], adding: ["/", ""], project: nil, home: home),
                       ["/code/api"])
        // /private/var and /var are the same place.
        XCTAssertEqual(ChatFolders.merge([], adding: ["/private/var/folders/x/T/a/sub"], project: "/var/folders/x/T/a",
                                         home: home), [])
    }

    func testTheEnvironmentNamesTheFolders() {
        XCTAssertEqual(ChatFolders.environmentLines([]), [])
        let lines = ChatFolders.environmentLines(["/code/api", "/code/web"])
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("Also this chat's folders"))
        XCTAssertEqual(Array(lines.dropFirst()), ["- /code/api", "- /code/web"])
    }

    func testThePlainChatEnvironmentListsTheChatsFolders() {
        let scratch = URL(fileURLWithPath: "/tmp/chat", isDirectory: true)
        let block = ChatPrompt.environment(scratch: scratch, model: "qwen", preset: .workspaceWrite,
                                           folders: ["/code/api"])
        XCTAssertTrue(block.contains("Also this chat's folders"))
        XCTAssertTrue(block.contains("- /code/api"))
        XCTAssertFalse(ChatPrompt.environment(scratch: scratch, model: "qwen", preset: .workspaceWrite)
            .contains("Also this chat's folders"))
    }
}
