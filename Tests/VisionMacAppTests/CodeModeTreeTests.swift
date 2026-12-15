import XCTest
@testable import VisionMacApp

/// The file tree refreshes several times a second while agents write files: a refresh that changed nothing must
/// leave the tree's arrays alone, and the listing must keep Finder order and skip what the tree never shows.
@MainActor
final class CodeModeTreeTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vision-tree-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Sources/App"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent(".build"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("b.swift"))
        try Data().write(to: root.appendingPathComponent("A.md"))
        try Data().write(to: root.appendingPathComponent(".DS_Store"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testListingIsFilteredAndInFinderOrder() {
        let names = FileNode.listing(of: root).map(\.url.lastPathComponent)
        XCTAssertEqual(names, ["Sources", "A.md", "b.swift"], "folders first, then by name; ignored entries skipped")
    }

    func testAnUnchangedListingKeepsTheSameChildren() throws {
        let node = FileNode(url: root, isDirectory: true)
        node.load()
        let before = try XCTUnwrap(node.children)
        node.apply(FileNode.listing(of: root))
        let after = try XCTUnwrap(node.children)
        XCTAssertEqual(before.count, after.count)
        XCTAssertTrue(zip(before, after).allSatisfy { $0 === $1 }, "surviving entries keep their nodes")
    }

    func testANewFileAppearsAndKeepsExpandedFolders() throws {
        let node = FileNode(url: root, isDirectory: true)
        node.load()
        let sources = try XCTUnwrap(node.children?.first { $0.name == "Sources" })
        sources.load()
        sources.isExpanded = true
        try Data().write(to: root.appendingPathComponent("c.txt"))
        node.load(force: true)
        XCTAssertEqual(node.children?.map(\.name), ["Sources", "A.md", "b.swift", "c.txt"])
        XCTAssertTrue(node.children?.first === sources, "the open folder is the same node, still open")
        XCTAssertTrue(sources.isExpanded)
    }

    func testOpenDirectoriesListsParentsBeforeChildren() throws {
        let node = FileNode(url: root, isDirectory: true)
        node.load()
        node.isExpanded = true
        let sources = try XCTUnwrap(node.children?.first { $0.name == "Sources" })
        sources.load()
        sources.isExpanded = true
        XCTAssertEqual(node.openDirectories().map(\.name), [root.lastPathComponent, "Sources"])
        sources.isExpanded = false
        XCTAssertEqual(node.openDirectories().count, 1, "a closed folder's listing is not refreshed")
    }

    func testNoiseIsJudgedByPathComponent() {
        XCTAssertTrue(FileFilter.isNoise(path: "/.build/debug/x.o"))
        XCTAssertTrue(FileFilter.isNoise(path: "/web/node_modules/react/index.js"))
        XCTAssertTrue(FileFilter.isNoise(path: "/Sources/.DS_Store"))
        XCTAssertTrue(FileFilter.isNoise(path: "/.git"))
        XCTAssertFalse(FileFilter.isNoise(path: "/Sources/build.swift"), "a file merely named like a folder is fine")
        XCTAssertFalse(FileFilter.isNoise(path: "/Sources/App/main.swift"))
        XCTAssertFalse(FileFilter.isNoise(path: "/distribution/notes.md"))
        XCTAssertEqual(FileFilter.isNoise(URL(fileURLWithPath: "/p/.build/a")), true)
    }
}
