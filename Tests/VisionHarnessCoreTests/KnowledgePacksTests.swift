import XCTest
@testable import VisionHarnessCore

/// Knowledge packs: the plain files Vision and Periscope share (`knowledge-pack/1`).
final class KnowledgePacksTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kp-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func context() -> ToolContext {
        ToolContext(workspace: root, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                    client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []))
    }

    func testCreateAddDedupeAndConfirm() throws {
        let pack = try KnowledgePacks.create(name: "Godot 4!", roots: [root])
        XCTAssertEqual(pack.slug, "godot-4")
        XCTAssertEqual(pack.version, 1)
        let mine = try pack.addFacts([["subject": "CharacterBody2D", "relation": "replaces", "object": "KinematicBody2D",
                                       "statement": "In Godot 4, CharacterBody2D replaces KinematicBody2D."]], by: "user")
        XCTAssertEqual(mine.first?["status"] as? String, "confirmed", "the user's own facts are confirmed")
        // The same subject/relation/object again (any case, spacing) is the same fact.
        let again = try pack.addFacts([["subject": "characterbody2d ", "relation": "Replaces", "object": "kinematicbody2d"]], by: "teacher")
        XCTAssertEqual(again.first?["id"] as? String, mine.first?["id"] as? String)
        let proposed = try pack.addFacts([["statement": "Godot 4 uses await instead of yield."]], by: "teacher")
        XCTAssertEqual(proposed.first?["status"] as? String, "proposed", "a teacher's facts wait for the user")
        XCTAssertEqual(pack.facts().count, 1, "only confirmed facts count")
        XCTAssertEqual(pack.summary().proposedFacts, 1)
        XCTAssertEqual(try pack.setStatus("confirmed", facts: [proposed[0]["id"] as! String]), 1)
        XCTAssertEqual(pack.facts().count, 2)
        XCTAssertGreaterThan(pack.version, 3, "every change bumps the version")
        // Reopened from disk, everything is there.
        let reopened = try XCTUnwrap(KnowledgePacks.find("Godot 4!", roots: [root]))
        XCTAssertEqual(reopened.facts().count, 2)
        XCTAssertEqual((reopened.meta["history"] as? [[String: Any]])?.count, reopened.version)
        XCTAssertThrowsError(try pack.addFacts([["subject": "x"]], by: "user"), "a fact needs a statement or a full triple")
    }

    /// Periscope (Python) writes fields Vision doesn't know: they survive Vision's writes.
    func testFieldsFromPeriscopeRoundTrip() throws {
        let dir = root.appendingPathComponent("from-python", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"format": "knowledge-pack/1", "id": "8f2c1a7e90", "slug": "from-python", "name": "From Python", "version": 7, "teacher": {"base_url": "http://127.0.0.1:8337/v1", "model": "big"}, "history": []}"#
            .write(to: dir.appendingPathComponent("pack.json"), atomically: true, encoding: .utf8)
        try #"{"id": "f-1", "subject": "A", "relation": "is", "object": "B", "statement": "A is B.", "status": "confirmed", "source": {"kind": "pdf", "ref": "doc.pdf", "page": 3}, "custom_note": "kept", "valid_to": "2001-01-01"}"#
            .appending("\n").write(to: dir.appendingPathComponent("facts.jsonl"), atomically: true, encoding: .utf8)
        let pack = try KnowledgePack(url: dir)
        XCTAssertTrue(pack.facts().isEmpty, "a fact past its valid_to is not served")
        try pack.addFacts([["statement": "C is D."]], by: "user")
        let raw = try String(contentsOf: dir.appendingPathComponent("facts.jsonl"), encoding: .utf8)
        XCTAssertTrue(raw.contains("\"custom_note\":\"kept\""))
        let meta = try String(contentsOf: dir.appendingPathComponent("pack.json"), encoding: .utf8)
        XCTAssertTrue(meta.contains("\"teacher\""), "pack.json keeps Periscope's teacher setting")
        XCTAssertTrue(meta.contains("\"version\" : 8"))
    }

    func testSupersededFactsAreNotServed() throws {
        let pack = try KnowledgePacks.create(name: "P", roots: [root])
        let old = try pack.addFacts([["statement": "The API key header is X-Key."]], by: "user")
        try pack.addFacts([["statement": "The API key header is Authorization.", "supersedes": [old[0]["id"] as! String]]], by: "user")
        XCTAssertEqual(pack.facts().map { $0["statement"] as? String }, ["The API key header is Authorization."])
    }

    func testBehavioursDedupe() throws {
        let pack = try KnowledgePacks.create(name: "B", roots: [root])
        let rec: [String: Any] = ["turns": [["user", "make the player jump"]], "accepted": "Use velocity.y = JUMP_VELOCITY."]
        XCTAssertEqual(try pack.addBehaviours([rec]).count, 1)
        XCTAssertEqual(try pack.addBehaviours([rec]).count, 0)
        XCTAssertEqual(pack.behaviours().first?["status"] as? String, "confirmed")
        XCTAssertThrowsError(try pack.addBehaviours([["turns": [["user", "q"]]]]))
    }

    func testRetrievalBlock() throws {
        let facts: [[String: Any]] = [
            ["statement": "In Godot 4, CharacterBody2D replaces KinematicBody2D.", "subject": "CharacterBody2D",
             "aliases": ["KinematicBody2D"], "source": ["kind": "pdf", "ref": "godot.pdf", "page": 12]],
            ["statement": "Godot 4 uses await instead of yield.", "subject": "await", "source": ["kind": "note"]],
            ["statement": "The Spark has 128 GB of unified memory.", "subject": "Spark"],
        ]
        let index = KnowledgeIndex(facts: facts)
        let hits = index.search("How do I move a KinematicBody2D in Godot 4?")
        XCTAssertEqual(hits.first?.statement, "In Godot 4, CharacterBody2D replaces KinematicBody2D.")
        let block = index.factsBlock("kinematicbody2d movement", packName: "Godot 4")
        XCTAssertTrue(block.hasPrefix("Known facts (pack Godot 4):\n- In Godot 4, CharacterBody2D replaces KinematicBody2D. [godot.pdf p.12]"), block)
        XCTAssertEqual(index.factsBlock("pasta recipes", packName: "Godot 4"), "", "nothing matching, nothing added")
        XCTAssertTrue(KnowledgeIndex(facts: []).search("anything").isEmpty)
    }

    func testAddToolProposesUnlessConfirmedAndMakesThePack() async throws {
        let tool = KnowledgeAddTool(roots: [root], defaultPack: "My Knowledge", chatID: "chat-1", model: "big-model")
        let out = await tool.execute(args: #"{"facts":[{"statement":"Our build uses Godot 4.4.","quote":"we're on Godot 4.4"}],"behaviour":{"question":"jump?","accepted":"velocity.y = JUMP_VELOCITY"}}"#,
                                     in: context()).output
        XCTAssertTrue(out.contains("proposed"), out)
        let pack = try XCTUnwrap(KnowledgePacks.find("My Knowledge", roots: [root]))
        let fact = try XCTUnwrap(pack.allFacts().first)
        XCTAssertEqual(fact["status"] as? String, "proposed")
        XCTAssertEqual((fact["source"] as? [String: Any])?["span"] as? String, "we're on Godot 4.4")
        XCTAssertEqual((fact["source"] as? [String: Any])?["ref"] as? String, "chat-1")
        XCTAssertEqual(pack.allBehaviours().first?["status"] as? String, "proposed")
        let confirmed = await tool.execute(args: #"{"pack":"My Knowledge","facts":[{"statement":"The game is called Moss."}],"confirmed":true}"#, in: context()).output
        XCTAssertTrue(confirmed.contains("confirmed"), confirmed)
        XCTAssertEqual(pack.facts().map { $0["statement"] as? String }, ["The game is called Moss."])
        let empty = await tool.execute(args: "{}", in: context()).output
        XCTAssertTrue(empty.hasPrefix("Error"))
    }

    func testSearchToolListsAndFinds() async throws {
        let search = KnowledgeSearchTool(roots: [root])
        let none = await search.execute(args: "{}", in: context()).output
        XCTAssertTrue(none.contains("no knowledge packs"), none)
        let pack = try KnowledgePacks.create(name: "Godot 4", roots: [root])
        try pack.addFacts([["statement": "In Godot 4, CharacterBody2D replaces KinematicBody2D.", "subject": "CharacterBody2D"]], by: "user")
        let list = await search.execute(args: #"{"query":""}"#, in: context()).output
        XCTAssertTrue(list.contains("Godot 4 (godot-4): 1 confirmed facts"), list)
        let hit = await search.execute(args: #"{"query":"KinematicBody2D"}"#, in: context()).output
        XCTAssertTrue(hit.contains("CharacterBody2D replaces"), hit)
        let missing = await search.execute(args: #"{"query":"x","pack":"nope"}"#, in: context()).output
        XCTAssertTrue(missing.hasPrefix("Error"))
    }

    func testPeriscopeDiscoveryAndWeightGuard() throws {
        let file = root.appendingPathComponent("engine.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertNil(PeriscopeEngine.discover(file: file), "no file, no engine")
        try #"{"port": 8977, "pid": \#(ProcessInfo.processInfo.processIdentifier), "data_dir": "/tmp/x"}"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(PeriscopeEngine.discover(file: file)?.port, 8977)
        try #"{"port": 8977, "pid": 999999}"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(PeriscopeEngine.discover(file: file), "a stale file from a stopped engine is ignored")
        XCTAssertTrue(PeriscopeEngine.changesWeights(method: "POST", path: "/export", body: nil))
        XCTAssertTrue(PeriscopeEngine.changesWeights(method: "POST", path: "/strands/abc/apply", body: ["mode": "merge"]))
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: "/strands/abc/apply", body: ["mode": "live"]))
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "GET", path: "/export", body: nil))
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: "/packs/x/score", body: nil))
        XCTAssertTrue(PeriscopeEngine.changesWeights(method: "POST", path: "/packs/x/promote", body: nil), "promote writes a model")
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: "/packs/x/compile", body: nil), "compile is reversible (a live strand)")
    }

    func testPeriscopeToolRefusesOddPathsAndNoEngine() async {
        let tool = PeriscopeTool(discover: { nil })
        let bad = await tool.execute(args: #"{"method":"GET","path":"http://evil/x"}"#, in: context()).output
        XCTAssertTrue(bad.hasPrefix("Error"), bad)
        let none = await tool.execute(args: #"{"method":"GET","path":"/status"}"#, in: context()).output
        XCTAssertTrue(none.contains("isn't running"), none)
    }

    func testSlashCommands() {
        XCTAssertEqual(SlashCommand.parse("/teach The game is called Moss."), .teach("The game is called Moss."))
        XCTAssertEqual(SlashCommand.parse("/teach"), .teach(nil))
        XCTAssertEqual(SlashCommand.parse("/packs use Godot 4"), .packs("use Godot 4"))
        XCTAssertEqual(SlashCommand.parse("/knowledge"), .packs(nil))
    }
}
