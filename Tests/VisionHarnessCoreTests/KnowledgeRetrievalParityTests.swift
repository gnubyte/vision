import XCTest
@testable import VisionHarnessCore

/// Vision's retrieval must show a model exactly what Periscope's does (packs/retrieval.py): these cases were produced
/// by Periscope's `facts_block` and are checked character for character.
final class KnowledgeRetrievalParityTests: XCTestCase {
    static let golden = #"""
{"facts": [{"statement": "In Godot 4, CharacterBody2D replaces KinematicBody2D.", "subject": "CharacterBody2D", "aliases": ["KinematicBody2D"], "object": "KinematicBody2D", "source": {"kind": "pdf", "ref": "godot.pdf", "page": 12}}, {"statement": "Godot 4 uses await instead of yield.", "subject": "await", "object": "yield", "source": {"kind": "note"}}, {"statement": "The DGX Spark has 128 GB of unified memory.", "subject": "DGX Spark", "aliases": ["Spark"], "source": {"kind": "chat", "ref": "chat-7"}}, {"statement": "move_and_slide() takes no arguments in Godot 4.", "subject": "move_and_slide", "source": {"ref": "notes.md", "page": 0}}, {"statement": "Qwen4  35B-A3B has\n40 layers.", "subject": "Qwen4", "aliases": "Qwen 4"}, {"statement": "   ", "subject": "Godot", "aliases": ["Godot 4", "KinematicBody2D"], "source": {"ref": "empty.md"}}], "cases": [["How do I move a KinematicBody2D in Godot 4?", "Known facts (pack Godot 4):\n- In Godot 4, CharacterBody2D replaces KinematicBody2D. [godot.pdf p.12]\n- move_and_slide() takes no arguments in Godot 4. [notes.md p.0]\n- Godot 4 uses await instead of yield.\n- Qwen4 35B-A3B has 40 layers."], ["how much memory does a DGX Spark have", "Known facts (pack Godot 4):\n- The DGX Spark has 128 GB of unified memory. [chat-7]"], ["why does move_and_slide(velocity) fail?", "Known facts (pack Godot 4):\n- move_and_slide() takes no arguments in Godot 4. [notes.md p.0]"], ["tell me about qwen 4", "Known facts (pack Godot 4):\n- Qwen4 35B-A3B has 40 layers.\n- In Godot 4, CharacterBody2D replaces KinematicBody2D. [godot.pdf p.12]\n- Godot 4 uses await instead of yield.\n- move_and_slide() takes no arguments in Godot 4. [notes.md p.0]"], ["pasta recipes", ""], ["Godot", "Known facts (pack Godot 4):\n- In Godot 4, CharacterBody2D replaces KinematicBody2D. [godot.pdf p.12]\n- Godot 4 uses await instead of yield.\n- move_and_slide() takes no arguments in Godot 4. [notes.md p.0]"], ["Spark", "Known facts (pack Godot 4):\n- The DGX Spark has 128 GB of unified memory. [chat-7]"], ["Ünïcödé ＫｉｎｅｍａｔｉｃＢｏｄｙ２Ｄ", "Known facts (pack Godot 4):\n- In Godot 4, CharacterBody2D replaces KinematicBody2D. [godot.pdf p.12]"]]}
"""#

    func testBlocksMatchPeriscopeExactly() throws {
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.golden.utf8)) as? [String: Any])
        let facts = try XCTUnwrap(obj["facts"] as? [[String: Any]])
        let cases = try XCTUnwrap(obj["cases"] as? [[String]])
        let index = KnowledgeIndex(facts: facts)
        XCTAssertEqual(cases.count, 8)
        for c in cases {
            XCTAssertEqual(index.factsBlock(c[0], k: 6, packName: "Godot  4"), c[1], "query: \(c[0])")
        }
    }
}

/// The same fact, by Periscope's rule: the triple when all three parts are there, else the statement.
final class KnowledgeFactKeyTests: XCTestCase {
    func testFactKeyMatchesPeriscope() {
        XCTAssertEqual(KnowledgePacks.factKey(["subject": "A", "relation": "is", "object": "B"]), "a|is|b")
        XCTAssertEqual(KnowledgePacks.factKey(["subject": "A", "statement": "A is  big."]), "s:a is big.")
        XCTAssertEqual(KnowledgePacks.factKey([:]), "")
    }
}
