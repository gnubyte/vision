import XCTest
@testable import VisionHarnessCore

/// The editor's line numbers and caret come from this index, patched on every edit — it must always agree with a
/// fresh count of the text.
final class LineStartIndexTests: XCTestCase {
    func testBuildsLineStarts() {
        let index = LineStartIndex("one\ntwo\n\nfour" as NSString)
        XCTAssertEqual(index.starts, [0, 4, 8, 9])
        XCTAssertEqual(index.lineCount, 4)
        XCTAssertEqual(index.line(containing: 0), 0)
        XCTAssertEqual(index.line(containing: 3), 0, "the newline belongs to its line")
        XCTAssertEqual(index.line(containing: 4), 1)
        XCTAssertEqual(index.line(containing: 8), 2)
        XCTAssertEqual(index.line(containing: 100), 3, "past the end is the last line")
        XCTAssertEqual(index.start(ofLine: 3), 9)
    }

    func testCaretMatchesTheWalkingCount() {
        let text = "let a = 1\n\tlet b = \"é😀\"\n\nend"
        let index = LineStartIndex(text as NSString)
        for offset in 0...(text as NSString).length {
            XCTAssertEqual(index.caret(at: offset), EditorBuffer.Caret.at(offset, in: text), "offset \(offset)")
        }
    }

    /// Random inserts and deletes, each patched in, must leave the same index a rebuild would.
    func testPatchedIndexMatchesARebuild() {
        var generator = SeededGenerator(seed: 42)
        let text = NSMutableString(string: "alpha\nbeta\ngamma\n\ndelta")
        var index = LineStartIndex(text)
        let pieces = ["", "x", "\n", "ab\ncd", "\n\n", "😀", "line\n"]
        for step in 0..<500 {
            let location = Int.random(in: 0...text.length, using: &generator)
            let length = Int.random(in: 0...min(6, text.length - location), using: &generator)
            let insert = pieces.randomElement(using: &generator)!
            text.replaceCharacters(in: NSRange(location: location, length: length), with: insert)
            let inserted = (insert as NSString).length
            index.apply(editedRange: NSRange(location: location, length: inserted),
                        changeInLength: inserted - length, in: text)
            XCTAssertEqual(index, LineStartIndex(text), "step \(step)")
        }
    }

    func testTextDiffFindsTheChangedSpan() throws {
        XCTAssertNil(TextDiff.changedRange(from: "same", to: "same"))
        let insert = try XCTUnwrap(TextDiff.changedRange(from: "abcdef", to: "abcXYdef"))
        XCTAssertEqual(insert.old, NSRange(location: 3, length: 0))
        XCTAssertEqual(insert.new, NSRange(location: 3, length: 2))
        let delete = try XCTUnwrap(TextDiff.changedRange(from: "abcdef", to: "abef"))
        XCTAssertEqual(delete.old, NSRange(location: 2, length: 2))
        XCTAssertEqual(delete.new, NSRange(location: 2, length: 0))
        let whole = try XCTUnwrap(TextDiff.changedRange(from: "", to: "new"))
        XCTAssertEqual(whole.new, NSRange(location: 0, length: 3))
    }

    func testTextDiffAppliedGivesTheNewText() throws {
        let pairs = [("hello world", "hello brave world"), ("aaaa", "aa"), ("x😀y", "x😃y"), ("abc", ""),
                     ("line1\nline2\n", "line1\nchanged\nline2\n")]
        for (old, new) in pairs {
            let diff = try XCTUnwrap(TextDiff.changedRange(from: old as NSString, to: new as NSString))
            let patched = NSMutableString(string: old)
            patched.replaceCharacters(in: diff.old, with: (new as NSString).substring(with: diff.new))
            XCTAssertEqual(patched as String, new)
        }
    }

    func testTextDiffNeverSplitsASurrogatePair() throws {
        // 😀 and 😃 share their lead surrogate: the span must still cover the whole character.
        let diff = try XCTUnwrap(TextDiff.changedRange(from: "a😀b" as NSString, to: "a😃b" as NSString))
        XCTAssertEqual(diff.old, NSRange(location: 1, length: 2))
        XCTAssertEqual(diff.new, NSRange(location: 1, length: 2))
    }
}

/// Deterministic randomness for the patch test.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class ChunkCoalescerTests: XCTestCase {
    func testOnlyTheFirstAppendSchedulesADrain() {
        let coalescer = ChunkCoalescer()
        XCTAssertTrue(coalescer.append(Data("a".utf8)))
        XCTAssertFalse(coalescer.append(Data("b".utf8)), "a drain is already owed")
        let (data, more) = coalescer.drain()
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ab")
        XCTAssertFalse(more)
        XCTAssertTrue(coalescer.append(Data("c".utf8)), "after a full drain the next append schedules again")
    }

    func testDrainHandsOverAtMostTheLimit() {
        let coalescer = ChunkCoalescer()
        _ = coalescer.append(Data(repeating: 1, count: 10))
        let first = coalescer.drain(limit: 4)
        XCTAssertEqual(first.data.count, 4)
        XCTAssertTrue(first.more)
        XCTAssertFalse(coalescer.append(Data([2])), "still scheduled while more is owed")
        let second = coalescer.drain(limit: 100)
        XCTAssertEqual(second.data.count, 7)
        XCTAssertFalse(second.more)
        XCTAssertEqual(coalescer.pendingCount, 0)
    }
}
