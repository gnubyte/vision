import XCTest
@testable import VisionMacApp

/// A permission card shows a few short lines of a long command, so it never grows past the window and pushes its
/// own buttons out of sight.
final class GatePreviewTests: XCTestCase {

    func testShortDetailIsShownWhole() {
        let preview = GatePreview("Run command: ls -la")
        XCTAssertEqual(preview.shown, "Run command: ls -la")
        XCTAssertFalse(preview.isCut)
        XCTAssertEqual(preview.full, "Run command: ls -la")
    }

    func testLongScriptIsCutToAFewLines() {
        let script = (1...400).map { "echo line \($0)" }.joined(separator: "\n")
        let preview = GatePreview("Run command: " + script)
        XCTAssertTrue(preview.isCut)
        XCTAssertEqual(preview.shown.split(separator: "\n", omittingEmptySubsequences: false).count, GatePreview.maxLines)
        XCTAssertEqual(preview.totalLines, 400)
        XCTAssertEqual(preview.moreLabel, "Show all \(400.formatted()) lines")
    }

    func testOneVeryLongLineIsCut() {
        let line = String(repeating: "x", count: 5_000)
        let preview = GatePreview(line)
        XCTAssertTrue(preview.isCut)
        XCTAssertEqual(preview.shown.count, GatePreview.maxLineLength + 1)
        XCTAssertTrue(preview.shown.hasSuffix("…"))
        XCTAssertEqual(preview.moreLabel, "Show all")
    }

    func testExpandedTextHasACeiling() {
        let huge = String(repeating: "y", count: GatePreview.maxFullLength + 10_000)
        let preview = GatePreview(huge)
        XCTAssertLessThan(preview.full.count, GatePreview.maxFullLength + 100)
        XCTAssertTrue(preview.full.contains("more characters not shown"))
    }
}
