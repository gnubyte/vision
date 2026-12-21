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
                     "movement_check.gd", "godot3-to-4.md", "art-and-style.md",
                     "platformer2d_feel.gd", "follow_camera_3d.gd", "screen_shake_2d.gd", "save_game.gd",
                     "framerate_check.gd", "godot-habits.md"] {
            XCTAssertTrue(files.contains(name), name)
        }
    }

    func testTheGodotFilesAreGodot4AndCameraRelative() throws {
        let dir = try installed()
        let scripts = ["third_person.gd", "first_person.gd", "topdown2d.gd", "platformer2d.gd", "input_setup.gd", "movement_check.gd",
                       "platformer2d_feel.gd", "follow_camera_3d.gd", "screen_shake_2d.gd", "save_game.gd", "framerate_check.gd"]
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

    func testTheGodotHabitsAndTheFrameRateCheck() throws {
        let dir = try installed()
        let skill = try read(dir, "godot-4-gameplay/SKILL.md")
        XCTAssertLessThan(skill.utf8.count, 9_216, "SKILL.md stays short; detail goes in godot-habits.md")
        for needle in ["# Habits that make Godot code right", "godot-habits.md", "1.0 - exp(-k * delta)",
                       "add_excluded_object(get_rid())", "1 << (N - 1)", "set_collision_mask_value(3, true)",
                       "FileAccess.store_var", "framerate_check.gd -- res://player.tscn"] {
            XCTAssertTrue(skill.contains(needle), needle)
        }

        // Each habit is wrong code, right code and why.
        let habits = try read(dir, "godot-4-gameplay/godot-habits.md")
        XCTAssertGreaterThanOrEqual(habits.components(separatedBy: "\n### ").count - 1, 20)
        XCTAssertGreaterThanOrEqual(habits.components(separatedBy: "Wrong:").count - 1, 15)
        XCTAssertGreaterThanOrEqual(habits.components(separatedBy: "Why:").count - 1, 20)
        for needle in ["1.0 - exp(-smoothing * delta)", "move_toward(velocity.x, axis * MAX_SPEED, rate * delta)",
                       "COYOTE_TIME", "JUMP_BUFFER_TIME", "add_excluded_object(get_rid())", "floor_snap_length",
                       "one_way_collision", "set_collision_mask_value", "health_changed.emit(health)",
                       "duplicate()", "store_var", "JSON.parse_string", "enum State", "cooldown.is_stopped()",
                       "Dictionary[String, int]"] {
            XCTAssertTrue(habits.contains(needle), needle)
        }
        let godot3 = ["yield(", "KinematicBody", "move_and_slide(velocity", "setget", "deg2rad", "rand_range(", ".instance()", "connect(\""]
        for bad in godot3 { XCTAssertFalse(habits.contains(bad), "godot-habits.md contains Godot 3 code: \(bad)") }

        // The starting points never smooth with a constant weight.
        for name in ["third_person.gd", "follow_camera_3d.gd", "platformer2d_feel.gd", "screen_shake_2d.gd"] {
            let code = try read(dir, "godot-4-gameplay/\(name)")
            for line in code.split(separator: "\n") where line.contains("lerp") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("#") { continue }
                XCTAssertTrue(t.contains("exp(-"), "\(name): frame-rate dependent lerp in “\(t)”")
            }
        }
        let third = try read(dir, "godot-4-gameplay/third_person.gd")
        XCTAssertTrue(third.contains("spring_arm.add_excluded_object(get_rid())"))
        let feel = try read(dir, "godot-4-gameplay/platformer2d_feel.gd")
        for needle in ["coyote_time", "jump_buffer_time", "Input.is_action_just_released(\"jump\")", "fall_gravity_scale",
                       "move_toward(velocity.x, axis * max_speed, rate * delta)", "## Scene:"] {
            XCTAssertTrue(feel.contains(needle), needle)
        }
        let camera = try read(dir, "godot-4-gameplay/follow_camera_3d.gd")
        XCTAssertTrue(camera.contains("1.0 - exp(-smoothing * delta)"))
        XCTAssertTrue(camera.contains("## Scene:"))
        let shake = try read(dir, "godot-4-gameplay/screen_shake_2d.gd")
        XCTAssertTrue(shake.contains("trauma * trauma"))
        XCTAssertTrue(shake.contains("offset = _rest_offset"), "the shake ends exactly at rest")
        XCTAssertTrue(shake.contains("## Scene:"))
        let save = try read(dir, "godot-4-gameplay/save_game.gd")
        XCTAssertTrue(save.contains("file.store_var("))
        XCTAssertTrue(save.contains("file.get_var()"))
        XCTAssertTrue(save.contains("ConfigFile"))
        XCTAssertTrue(save.contains("## Scene:"))

        let check = try read(dir, "godot-4-gameplay/framerate_check.gd")
        XCTAssertTrue(check.hasPrefix("extends SceneTree"))
        XCTAssertTrue(check.contains("OS.get_cmdline_user_args()"))
        XCTAssertTrue(check.contains("print(\"RESULT \" + JSON.stringify("))
        XCTAssertTrue(check.contains("const RATES := [30, 60, 144]"))
        XCTAssertTrue(check.contains("Engine.physics_ticks_per_second = rate"))
        XCTAssertTrue(check.contains("const TOLERANCE := 0.05"))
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

    func testTheWorkshopSkillKnowsTheGodotKnowledgeAndTheBenchmark() throws {
        let dir = try installed()
        let skill = try read(dir, "model-workshop/SKILL.md")
        for route in ["/packs/seed/godot-manual", "/packs/seed/godot-demos", "/packs/seed/game-feel",
                      "/packs/{pack}/godot/references", "/godot/lint", "/godot/bench", "/godot/bench/{id}",
                      #"strict: "typed""#, #""rules+retrieval""#] {
            XCTAssertTrue(skill.contains(route), route)
        }
        XCTAssertTrue(skill.contains("The Godot benchmark"))
        let reference = try read(dir, "model-workshop/reference.md")
        let cli = [
            "python -m periscope.packs seed-godot-manual [--version 4.8-stable] [--pages PATH,...]",
            #"python -m periscope.packs import-godot-demos [--pack "Godot 4.8 (official demos)"] [--demos curated|all|a,b] [--version 4.8-stable]"#,
            "python -m periscope.packs seed-game-feel [--confirm] [--no-references]",
            "python -m periscope.packs seed-godot-references PACK [--tasks a,b]",
            "python -m periscope.packs godot check FILE.gd [--strict typed|all]",
            "python -m periscope.packs godot lint FILE.gd [--json]",
            "python -m periscope.packs godot bench --target-url URL --model NAME [--tasks a,b] [--n 3] [--conditions closed,rules,retrieval,rules+retrieval] [--packs a,b] [--thinking]",
            "python -m periscope.packs godot bench-compare A.json B.json",
            "python -m periscope.packs godot bench-list",
        ]
        for line in cli { XCTAssertTrue(reference.contains(line), line) }
        for route in ["POST `/packs/seed/godot-manual {version, pages}`", "POST `/packs/seed/godot-demos {version, demos, pack}`",
                      "POST `/packs/seed/game-feel {confirm, with_references}`", "POST `/packs/{pack}/godot/references {tasks}`",
                      "POST `/godot/check {code, strict}`", "POST `/godot/lint {code}`",
                      "POST `/godot/bench {target_url, model, tasks, n, conditions, packs, thinking}`",
                      "GET `/godot/bench`", "GET `/godot/bench/{id}`", "godot-bench/1", #""Game feel & 3Cs""#] {
            XCTAssertTrue(reference.contains(route), route)
        }
        // Seeding and benchmarking read and score; they never change a model's weights.
        for path in ["/godot/bench", "/packs/seed/game-feel", "/packs/seed/godot-manual", "/packs/seed/godot-demos",
                     "/packs/godot/godot/references", "/godot/lint", "/godot/check"] {
            XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: path, body: [:]), path)
        }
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
        for route in ["/variants/inspect", "/variants/build", "/godot/check", "/packs/seed/godot-docs", "/import/book",
                      "/packs/seed/godot-manual", "/packs/seed/godot-demos", "/packs/seed/game-feel",
                      "/packs/{pack}/godot/references", "/godot/lint", "/godot/bench", "/godot/bench/{id}"] {
            XCTAssertTrue(text.contains(route), route)
        }
        XCTAssertTrue(text.contains(#"strict:"typed"|"all""#))
        XCTAssertTrue(text.contains(#"conditions:["closed","rules","retrieval","rules+retrieval"]"#))
    }
}
