import XCTest
@testable import VisionHarnessCore

/// The builtin skills for making private model variants (model-workshop) and for writing
/// Godot 4 gameplay code that moves the way the camera looks (godot-4-gameplay).
final class WorkshopSkillsTests: XCTestCase {
    private var base: URL!

    override func setUp() {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("workshop-\(UUID().uuidString.prefix(6))", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: base)
    }

    private func installed() throws -> URL {
        let dir = base.appendingPathComponent("skills-builtin", isDirectory: true)
        try SkillBuiltin.install(into: dir)
        return dir
    }

    private func read(_ dir: URL, _ path: String) throws -> String {
        try String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)
    }

    func testBothSkillsInstallParseAndAreFound() throws {
        let dir = try installed()
        for slug in ["godot-4-gameplay", "model-workshop"] {
            let doc = SkillDocument.parse(try read(dir, "\(slug)/SKILL.md"))
            XCTAssertEqual(doc.fields["name"], slug)
            let description = doc.fields["description"] ?? ""
            XCTAssertFalse(description.isEmpty, slug)
            XCTAssertLessThanOrEqual(description.count, 300, "the skill catalog shows 300 characters of \(slug)'s description")
        }
        let found = SkillCatalog.loadAll(project: nil, locations: SkillLocations(home: base, appSupport: base), sources: [])
        let workshop = try XCTUnwrap(found.first { $0.name == "model-workshop" })
        XCTAssertEqual(workshop.origin, .builtin)
        XCTAssertTrue(workshop.userInvocable)
        XCTAssertTrue(workshop.modelInvocable)
        XCTAssertEqual(workshop.argumentHint, "[path to a .gguf model file] [what it should learn]")
        XCTAssertTrue(workshop.resources().contains("reference.md"))
        let godot = try XCTUnwrap(found.first { $0.name == "godot-4-gameplay" })
        let files = godot.resources()
        for name in ["third_person.gd", "first_person.gd", "topdown2d.gd", "platformer2d.gd", "input_setup.gd",
                     "movement_check.gd", "godot3-to-4.md", "art-and-style.md"] {
            XCTAssertTrue(files.contains(name), name)
        }
    }

    func testTheGodotFilesAreGodot4AndCameraRelative() throws {
        let dir = try installed()
        let scripts = ["third_person.gd", "first_person.gd", "topdown2d.gd", "platformer2d.gd", "input_setup.gd", "movement_check.gd"]
        // The Godot 3 habits the skill exists to stamp out never appear in its own code.
        let godot3 = ["yield(", "KinematicBody", "move_and_slide(velocity", "setget",
                      "deg2rad", "rand_range(", ".instance()", "connect(\"", "Spatial"]
        for name in scripts {
            let code = try read(dir, "godot-4-gameplay/\(name)")
            for bad in godot3 { XCTAssertFalse(code.contains(bad), "\(name) contains Godot 3 code: \(bad)") }
            for line in code.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                // Godot 4 spells these as annotations: @onready, @export, @tool.
                XCTAssertFalse(t.hasPrefix("onready ") || t.hasPrefix("export ") || t.hasPrefix("export(") || t == "tool",
                               "\(name): Godot 3 keyword in “\(t)”")
            }
            XCTAssertFalse(code.contains("    \t") || code.contains("\t    "), "\(name) mixes tabs and spaces (a GDScript parse error)")
        }
        let third = try read(dir, "godot-4-gameplay/third_person.gd")
        XCTAssertTrue(third.contains("Basis(Vector3.UP, pivot.global_rotation.y) * Vector3(input.x, 0.0, input.y)"),
                      "movement is rotated by the camera's yaw, not the body's basis")
        XCTAssertTrue(third.contains("move_and_slide()"))
        XCTAssertTrue(third.contains("clampf(pivot.rotation.x"))
        let topdown = try read(dir, "godot-4-gameplay/topdown2d.gd")
        XCTAssertTrue(topdown.contains("\"move_up\", \"move_down\""), "2D up is -Y: get_vector's third argument is up")
        let platformer = try read(dir, "godot-4-gameplay/platformer2d.gd")
        XCTAssertTrue(platformer.contains("JUMP_VELOCITY := -"), "a 2D jump is a negative y velocity")

        let check = try read(dir, "godot-4-gameplay/movement_check.gd")
        XCTAssertTrue(check.hasPrefix("extends SceneTree"))
        XCTAssertTrue(check.contains("OS.get_cmdline_user_args()"))
        XCTAssertTrue(check.contains("print(\"RESULT \" + JSON.stringify("))
        XCTAssertTrue(check.contains("const YAWS := [0.0, 90.0, 180.0, -45.0]"))

        let skill = try read(dir, "godot-4-gameplay/SKILL.md")
        XCTAssertTrue(skill.contains("--check-only --script"))
        XCTAssertTrue(skill.contains("movement_check.gd -- res://player.tscn"))
        XCTAssertTrue(skill.contains("Vector3.MODEL_FRONT"))
    }

    func testTheWorkshopSkillCoversTheFlowAndTheRules() throws {
        let dir = try installed()
        let skill = try read(dir, "model-workshop/SKILL.md")
        for route in ["/variants/inspect", "/variants/plan", "/variants/explain", "/variants/build", "/rebuild",
                      "/packs/seed/godot-docs", "/import/book", "/godot/verify", "/godot/loop", "/facts/confirm"] {
            XCTAssertTrue(skill.contains(route), route)
        }
        XCTAssertTrue(skill.contains("No DRM removal, ever."))
        XCTAssertTrue(skill.contains("personal-copy"))
        XCTAssertTrue(skill.contains("allow_hosted: true"))
        XCTAssertTrue(skill.contains("GLM-5.3-Flash: retrieval only"))
        let reference = try read(dir, "model-workshop/reference.md")
        XCTAssertTrue(reference.contains("python -m periscope.packs variant build NAME --model MODEL.gguf --packs a,b"))
        XCTAssertTrue(reference.contains("model-variant/1"))
    }

    func testWorkshopIsAShortNameForTheSkill() {
        let available: Set<String> = ["model-workshop", "godot-debugging"]
        XCTAssertEqual(SkillBuiltin.resolve("workshop", available: available), "model-workshop")
        XCTAssertEqual(SkillBuiltin.resolve("godot-debugging", available: available), "godot-debugging")
        XCTAssertEqual(SkillBuiltin.resolve("workshop", available: available.union(["workshop"])), "workshop",
                       "a user's own skill called workshop wins")
        XCTAssertEqual(SkillBuiltin.resolve("workshop", available: ["godot-debugging"]), "workshop",
                       "no alias when the workshop skill is switched off")
        XCTAssertTrue(SlashCommand.catalog.contains { $0.usage.hasPrefix("/workshop") })
        XCTAssertNil(SlashCommand.parse("/workshop ~/models/qwen.gguf"), "it runs as a skill, not a built-in command")
    }

    func testVariantBuildsAskLikeOtherWeightChanges() {
        XCTAssertTrue(PeriscopeEngine.changesWeights(method: "POST", path: "/variants/build", body: [:]))
        XCTAssertTrue(PeriscopeEngine.changesWeights(method: "POST", path: "/variants/my-qwen/rebuild", body: [:]))
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: "/variants/plan", body: [:]))
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: "/variants/inspect", body: [:]))
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "GET", path: "/variants", body: nil))
        XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: "/packs/godot/godot/loop", body: [:]))
    }

    func testBookPagesGoingToAHostedReaderAreFlagged() {
        XCTAssertTrue(PeriscopeEngine.sendsBookPagesOut(method: "POST", path: "/packs/godot/import/book",
                                                        body: ["paths": ["/b.epub"], "allow_hosted": true]))
        XCTAssertFalse(PeriscopeEngine.sendsBookPagesOut(method: "POST", path: "/packs/godot/import/book",
                                                         body: ["paths": ["/b.epub"]]))
        XCTAssertFalse(PeriscopeEngine.sendsBookPagesOut(method: "POST", path: "/packs/godot/import/book",
                                                         body: ["allow_hosted": false]))
        XCTAssertFalse(PeriscopeEngine.sendsBookPagesOut(method: "POST", path: "/packs/godot/import/pdf",
                                                         body: ["allow_hosted": true]))
    }

    func testThePeriscopeToolDescribesTheNewRoutes() {
        let text = PeriscopeTool.spec.description
        for route in ["/variants/inspect", "/variants/build", "/godot/check", "/packs/seed/godot-docs", "/import/book"] {
            XCTAssertTrue(text.contains(route), route)
        }
    }
}
