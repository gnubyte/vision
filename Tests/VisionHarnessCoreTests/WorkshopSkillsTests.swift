import XCTest
@testable import VisionHarnessCore

/// The builtin skills for making private model variants (model-workshop), for writing
/// Godot 4 gameplay code that moves the way the camera looks (godot-4-gameplay), and for
/// making a game feel good to play (game-feel).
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
        for slug in ["godot-4-gameplay", "model-workshop", "game-feel"] {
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

    func testTheGameFeelSkillInstallsParsesAndCarriesTheCatalog() throws {
        let dir = try installed()
        let text = try read(dir, "game-feel/SKILL.md")
        let doc = SkillDocument.parse(text)
        XCTAssertEqual(doc.fields["name"], "game-feel")
        let description = try XCTUnwrap(doc.fields["description"])
        XCTAssertLessThanOrEqual(description.count, 300, "the skill catalog shows 300 characters of the description")
        for word in ["controls", "camera", "coyote time", "screen shake", "Godot 4"] {
            XCTAssertTrue(description.contains(word), word)
        }
        let found = SkillCatalog.loadAll(project: nil, locations: SkillLocations(home: base, appSupport: base), sources: [])
        let skill = try XCTUnwrap(found.first { $0.name == "game-feel" })
        XCTAssertEqual(skill.origin, .builtin)
        XCTAssertTrue(skill.modelInvocable)
        XCTAssertTrue(skill.resources().contains("reference.md"))

        // The skill: the numbers, Godot 4 code, the checks Godot can make, and what needs a playtest.
        for needle in ["# The numbers that matter", "# Godot 4 patterns", "# Review my game", "reference.md",
                       "godot-4-gameplay", "movement_check.gd", "--check-only --script", "Needs a playtest",
                       "python -m periscope.packs godot run TASK FILE.gd", "python -m periscope.packs seed-game-feel",
                       "1 - exp(-k * delta)", "coyote_time_2d", "jump_buffer_2d", "screen_shake", "springarm_no_clip",
                       "create_timer(duration, true, false, true)"] {
            XCTAssertTrue(text.contains(needle), needle)
        }
        XCTAssertGreaterThanOrEqual(text.components(separatedBy: "```gdscript").count - 1, 3)
        XCTAssertTrue(text.contains("extends CharacterBody2D"))
        XCTAssertTrue(text.contains("move_and_slide()"))

        // reference.md is Periscope's game-feel catalog, rendered: about a hundred notes in nine topics.
        let reference = try read(dir, "game-feel/reference.md")
        XCTAssertTrue(reference.hasPrefix("# Game feel and the 3Cs: reference"))
        XCTAssertTrue(reference.contains("Generated from Periscope's game-feel catalog"))
        for topic in ["## Character", "## Camera", "## Controls", "## Feedback and juice", "## Readability",
                      "## Physics setup", "## Performance feel", "## Level and difficulty", "## Accessibility"] {
            XCTAssertTrue(reference.contains("\n\(topic)\n"), topic)
        }
        let notes = reference.split(separator: "\n").filter { $0.hasPrefix("- **") }.count
        XCTAssertGreaterThanOrEqual(notes, 100)
        for needle in ["**Coyote time**", "**Jump buffering**", "**Hit-stop**", "**Trauma-based screen shake**",
                       "Godot task `coyote_time_2d`", "**Limit flashing**"] {
            XCTAssertTrue(reference.contains(needle), needle)
        }
        // Godot 4 throughout: none of the Godot 3 spellings the skills exist to stamp out.
        for bad in ["yield(", "KinematicBody", "move_and_slide(velocity", "setget", "deg2rad", "rand_range(",
                    ".instance()", "connect(\"", "Spatial"] {
            XCTAssertFalse(text.contains(bad), "SKILL.md: \(bad)")
            XCTAssertFalse(reference.contains(bad), "reference.md: \(bad)")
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

    // MARK: - Private LoRA and cloud training

    func testTheWorkshopSkillCoversThePrivateLoRAPathAndCloudTraining() throws {
        let dir = try installed()
        let skill = try read(dir, "model-workshop/SKILL.md")
        XCTAssertTrue(skill.contains("# Private LoRA: Qwen4 and GLM-5.3-Flash (only after the benchmark)"))
        XCTAssertTrue(skill.contains("**Benchmark first.**"))
        for route in ["/lora/recipe", "/lora/recipes", "/lora/eval", "toggle_lora: true", "save_base_report: true",
                      #"against_report: "latest""#, "/lora/cloud/providers", "/lora/cloud/plan", "/lora/cloud/submit",
                      "/lora/cloud/jobs/{id}", "/lora/cloud/jobs/{id}/fetch", "/lora/cloud/jobs/{id}/forget"] {
            XCTAssertTrue(skill.contains(route), route)
        }
        for step in ["lora fuse adapter.gguf --base SERVED.gguf", "llama-server -m SERVED.gguf --lora adapter-fused.gguf",
                     "lora merge --base-hf", "lora exl3-command", "./scripts/variant.sh", "./start.sh restart",
                     "`verdict.keep`", "routed experts"] {
            XCTAssertTrue(skill.contains(step), step)
        }
        // Consent: the user decides, book text needs its own yes, keys never pass through the model.
        for rule in ["`consent.text` word for word", "`uploads_ok: true`", "`private_data_ok: true`", "second, separate yes",
                     "Never ask for an API key", "lora cloud login PROVIDER", "The tool refuses", "not yet run against the real services",
                     "nothing has run on Qwen4, GLM-5.3-Flash, a DGX Spark"] {
            XCTAssertTrue(skill.contains(rule), rule)
        }
        let reference = try read(dir, "model-workshop/reference.md")
        let cli = [
            "python -m periscope.packs export-training PACK[,PACK...] --out DIR [--prefs] [--replay FILE.jsonl] [--no-facts] [--system TEXT]",
            "python -m periscope.packs lora recipe --packs a,b [--model auto|qwen4|glm] [--out DIR] [--base-gguf FILE.gguf] [--base-hf ID|DIR] [--route auto|lora16|gguf|merge|cloud]",
            "python -m periscope.packs lora list",
            "python -m periscope.packs lora fuse ADAPTER.gguf --base BASE.gguf --out FUSED.gguf [--dry-run] [--inspect] [--verify FUSED.gguf]",
            "python -m periscope.packs lora merge --base-hf DIR --adapter DIR --out DIR [--dtype bf16|fp16|fp32|base] [--dry-run]",
            "python -m periscope.packs lora exl3-command --merged DIR --out DIR [--bits 2.5] [--head-bits 6]",
            "python -m periscope.packs lora eval --url URL --model NAME (--adapter-url URL --adapter-model NAME | --toggle-lora | --save-base-report | --against-report ID|PATH|latest) [--packs a,b] [--recipe-dir DIR] [--kind openai|llama-server|tensorfold] [--api-key-env VAR] [--no-godot] [--n 3] [--allow-hosted]",
            "python -m periscope.packs lora cloud providers",
            "python -m periscope.packs lora cloud login PROVIDER",
            "python -m periscope.packs lora cloud plan RECIPE --provider P [--flavor F] [--gpus N] [--host H ...]",
            "python -m periscope.packs lora cloud submit RECIPE --provider P --i-understand-this-uploads-my-data [--allow-private-data]",
            "python -m periscope.packs lora cloud status|logs|fetch|cancel|forget JOB",
            "python -m periscope.packs lora cloud list",
        ]
        for line in cli { XCTAssertTrue(reference.contains(line), line) }
        for route in ["POST `/packs/training-export {packs, out, prefs, replay, facts}`",
                      "POST `/lora/recipe {model, packs, out, base_gguf, base_hf, route}`",
                      "GET `/lora/recipes`, GET `/lora/recipes/{slug}`",
                      "POST `/lora/eval {url, model, adapter_url, adapter_model, toggle_lora, packs, godot, n}`",
                      "GET `/lora/cloud/providers`", "POST `/lora/cloud/plan {recipe, provider, options}`",
                      "POST `/lora/cloud/submit {recipe, provider, options, consent}`",
                      "GET `/lora/cloud/jobs`, GET `/lora/cloud/jobs/{id}`", "POST `/lora/cloud/jobs/{id}/fetch`",
                      "GET `/lora/cloud/providers/{name}?check=true`", "`<provider>-<job id>`",
                      "lora-recipe/1", "_lora/<slug>/", "hf-jobs", "together", "fireworks", "`ssh`"] {
            XCTAssertTrue(reference.contains(route), route)
        }
    }

    func testThePeriscopeToolDescribesTheLoRAAndCloudRoutes() {
        let text = PeriscopeTool.spec.description
        for route in ["/packs/training-export", "/lora/recipe", "/lora/recipes", "/lora/recipes/{slug}", "/lora/eval",
                      "toggle_lora:true", "/lora/cloud/providers", "/lora/cloud/plan", "/lora/cloud/submit",
                      "/lora/cloud/jobs", "/lora/cloud/jobs/{id}", "/lora/cloud/jobs/{id}/fetch",
                      "/lora/cloud/jobs/{id}/cancel", "/lora/cloud/jobs/{id}/forget", "/lora/cloud/providers/{name}?check=true",
                      "/godot/bench/compare?a=ID&b=ID", "POST /godot/run {task, code}", "/packs/{pack}/lint",
                      "/packs/game-feel/checklist", "save_base_report:true", #"against_report:"latest""#] {
            XCTAssertTrue(text.contains(route), route)
        }
        XCTAssertTrue(text.contains("consent.text word for word"))
        XCTAssertTrue(text.contains("/lora/cloud/login is refused"), "the model is told keys don't go through it")
    }

    func testLoRAAndCloudCallsDontCountAsWeightChanges() {
        // The weights a LoRA changes are trained and loaded outside Periscope's engine; its routes only plan,
        // export, score and fetch. Uploads ask for their own reason (below).
        for path in ["/packs/training-export", "/lora/recipe", "/lora/eval", "/lora/cloud/plan", "/lora/cloud/submit",
                     "/lora/cloud/jobs/abc/fetch", "/lora/cloud/jobs/abc/forget"] {
            XCTAssertFalse(PeriscopeEngine.changesWeights(method: "POST", path: path, body: [:]), path)
        }
    }

    func testACloudSubmissionAsksLikeBookPagesForAHostedReader() throws {
        let consent: [String: Any] = ["provider": "together", "uploads_ok": true, "private_data_ok": false,
                                      "text": "This uploads 1 file (2.3 KB of training examples) to Together AI."]
        let body: [String: Any] = ["recipe": "qwen4-godot", "provider": "together", "options": [String: Any](), "consent": consent]
        let leaving = try XCTUnwrap(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/cloud/submit", body: body))
        XCTAssertEqual(leaving.destination, "Together AI")
        XCTAssertTrue(leaving.question.contains("Together AI"))
        XCTAssertTrue(leaving.question.contains("third party"))
        XCTAssertTrue(leaving.question.contains("qwen4-godot"))
        XCTAssertTrue(leaving.question.contains("This uploads 1 file"), "the plan's own sentence is shown")
        XCTAssertNil(leaving.bookTextQuestion, "no book text, no second question")
        XCTAssertTrue(leaving.declined.hasPrefix("Error: the user declined"))

        // Book text: a second, separate question.
        var books = body
        books["consent"] = ["provider": "together", "uploads_ok": true, "private_data_ok": true] as [String: Any]
        let both = try XCTUnwrap(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/cloud/submit", body: books))
        XCTAssertTrue(try XCTUnwrap(both.bookTextQuestion).contains("books you own"))
        XCTAssertTrue(try XCTUnwrap(both.bookTextDeclined).contains("private_data_ok"))

        // Each provider is named; an SSH box by its host.
        XCTAssertEqual(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/cloud/submit",
                                                           body: ["provider": "hf-jobs"])?.destination, "Hugging Face (Hugging Face Jobs)")
        XCTAssertEqual(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/cloud/submit",
                                                           body: ["provider": "fireworks"])?.destination, "Fireworks AI")
        let ssh = PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/cloud/submit",
                                                      body: ["provider": "ssh", "options": ["host": "203.0.113.7"]])
        XCTAssertTrue(ssh?.destination.contains("203.0.113.7") ?? false, ssh?.destination ?? "nil")

        // The same route spelled differently still asks; planning and fetching don't upload.
        for path in ["/lora/cloud/submit/", "/lora/cloud//submit", "/lora/cloud/%73ubmit", "/lora/cloud/submit?x=1"] {
            XCTAssertNotNil(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: path, body: body), path)
        }
        XCTAssertNil(PeriscopeEngine.sendsDataOffMachine(method: "GET", path: "/lora/cloud/submit", body: nil))
        for path in ["/lora/cloud/plan", "/lora/cloud/jobs/abc/fetch", "/lora/recipe", "/lora/eval", "/packs/training-export"] {
            XCTAssertNil(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: path, body: body), path)
        }
        // Book pages for a hosted reader go through the same check.
        XCTAssertEqual(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/packs/godot/import/book",
                                                           body: ["paths": ["/b.epub"], "allow_hosted": true])?.destination,
                       "a hosted reader model")
        XCTAssertNil(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/packs/godot/import/book", body: ["paths": ["/b.epub"]]))

        // So does book text going to a hosted model through any other call (allow_hosted: a LoRA eval, a benchmark).
        let hosted = try XCTUnwrap(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/eval",
                                                                       body: ["url": "https://api.example.com/v1", "allow_hosted": true]))
        XCTAssertEqual(hosted.destination, "api.example.com")
        XCTAssertTrue(hosted.question.contains("books you own"), hosted.question)
        XCTAssertEqual(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/godot/bench",
                                                           body: ["target": ["base_url": "https://x.example/v1"], "allow_hosted": true])?.destination,
                       "x.example")
        XCTAssertNil(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/eval", body: ["url": "https://api.example.com/v1"]))
    }

    /// Answers the user's questions from a script and keeps them.
    final class ScriptedAsker: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Bool]
        private var asked: [String] = []
        init(_ answers: [Bool]) { self.answers = answers }
        var questions: [String] { lock.withLock { asked } }
        func ask(_ detail: String) -> Bool {
            lock.withLock {
                asked.append(detail)
                return answers.isEmpty ? false : answers.removeFirst()
            }
        }
    }

    private func context(_ asker: ScriptedAsker) -> ToolContext {
        ToolContext(workspace: base, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: base),
                    client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []),
                    requestPermission: { _, _, detail in asker.ask(detail) })
    }

    /// An engine "found" on a port nothing answers on: calls that get past the questions fail to connect.
    private let unreachable = PeriscopeTool(discover: { PeriscopeEngine.Info(port: 9, pid: 0, dataDir: nil) })

    private func submitArgs(privateData: Bool) -> String {
        #"{"method":"POST","path":"/lora/cloud/submit","body":{"recipe":"glm-godot","provider":"ssh","options":{"host":"gpu.example.com"},"consent":{"provider":"ssh","uploads_ok":true,"private_data_ok":"#
            + (privateData ? "true" : "false") + "}}}"
    }

    func testTheToolAsksBeforeACloudUploadAndStopsOnNo() async {
        let no = ScriptedAsker([false])
        let declined = await unreachable.execute(args: JSONString(submitArgs(privateData: true)), in: context(no)).output
        XCTAssertEqual(no.questions.count, 1, "a no to the upload ends it: the book question isn't asked")
        XCTAssertTrue(no.questions.first?.contains("gpu.example.com") ?? false, no.questions.first ?? "no question")
        XCTAssertTrue(declined.hasPrefix("Error: the user declined uploading"), declined)

        let notBooks = ScriptedAsker([true, false])
        let refused = await unreachable.execute(args: JSONString(submitArgs(privateData: true)), in: context(notBooks)).output
        XCTAssertEqual(notBooks.questions.count, 2)
        XCTAssertTrue(notBooks.questions.last?.contains("books you own") ?? false, notBooks.questions.last ?? "no question")
        XCTAssertTrue(refused.contains("not to sending text from books"), refused)

        let yes = ScriptedAsker([true, true])
        let sent = await unreachable.execute(args: JSONString(submitArgs(privateData: true)), in: context(yes)).output
        XCTAssertEqual(yes.questions.count, 2)
        XCTAssertFalse(sent.contains("declined"), "both yeses: the call goes to Periscope (unreachable here): \(sent)")

        let plain = ScriptedAsker([true])
        _ = await unreachable.execute(args: JSONString(submitArgs(privateData: false)), in: context(plain)).output
        XCTAssertEqual(plain.questions.count, 1, "no book text, one question")

        let nameless = ScriptedAsker([true])
        let unnamed = await unreachable.execute(args: #"{"method":"POST","path":"/lora/cloud/submit","body":{"recipe":"x","consent":{"uploads_ok":true}}}"#,
                                                in: context(nameless)).output
        XCTAssertTrue(unnamed.hasPrefix("Error: name the provider"), unnamed)
        XCTAssertTrue(nameless.questions.isEmpty, "nothing is asked about an upload to nobody in particular")

        // Planning uploads nothing, so nothing is asked.
        let plan = ScriptedAsker([])
        _ = await unreachable.execute(args: #"{"method":"POST","path":"/lora/cloud/plan","body":{"recipe":"x","provider":"together"}}"#,
                                      in: context(plan)).output
        XCTAssertTrue(plan.questions.isEmpty)
    }

    func testTheToolRefusesCloudLoginAndCredentialsOutright() async {
        let asker = ScriptedAsker([true, true])
        for path in ["/lora/cloud/login", "/lora/cloud/login/", "/lora/cloud/%6Cogin", "/lora/cloud/login?provider=together",
                     "/lora/cloud/providers/together/login", "/lora/cloud/credentials"] {
            for method in ["POST", "GET"] {
                let args = JSONString(#"{"method":"\#(method)","path":"\#(path)","body":{"provider":"together","values":{"TOGETHER_API_KEY":"tgp_v1_secret123"}}}"#)
                let out = await unreachable.execute(args: args, in: context(asker)).output
                XCTAssertTrue(out.hasPrefix("Error: refused"), "\(method) \(path): \(out)")
                XCTAssertTrue(out.contains("lora cloud login PROVIDER"), out)
                XCTAssertFalse(out.contains("tgp_v1_secret123"), "the key is never echoed")
            }
        }
        // Refused even when Periscope isn't running: nothing to discover, nothing sent.
        let offline = await PeriscopeTool(discover: { nil }).execute(args: #"{"method":"POST","path":"/lora/cloud/login","body":{}}"#,
                                                                     in: context(asker)).output
        XCTAssertTrue(offline.hasPrefix("Error: refused"), offline)
        // A key smuggled into any cloud call's body is refused too, by its name, never its value.
        let smuggled = await unreachable.execute(args: #"{"method":"POST","path":"/lora/cloud/plan","body":{"recipe":"x","provider":"together","options":{"creds":{"TOGETHER_API_KEY":"tgp_v1_secret123"}}}}"#,
                                                 in: context(asker)).output
        XCTAssertTrue(smuggled.hasPrefix("Error: refused"), smuggled)
        XCTAssertFalse(smuggled.contains("tgp_v1_secret123"))
        XCTAssertTrue(asker.questions.isEmpty, "refusals ask nothing: there is nothing the user could approve here")

        XCTAssertNotNil(PeriscopeEngine.handlesSecrets(method: "POST", path: "/lora/cloud/submit",
                                                       body: ["options": ["env": ["HF_TOKEN": "hf_x"]]]))
        XCTAssertNil(PeriscopeEngine.handlesSecrets(method: "POST", path: "/lora/cloud/plan",
                                                    body: ["recipe": "x", "provider": "hf-jobs", "options": ["flavor": "h200"]]))
        XCTAssertNil(PeriscopeEngine.handlesSecrets(method: "POST", path: "/lora/cloud/submit",
                                                    body: ["provider": "together", "consent": ["provider": "together", "uploads_ok": true,
                                                           "private_data_ok": false, "binding": ["options_sha256": "ab"]] as [String: Any]]),
                     "a plan's consent block isn't mistaken for a credential")
        XCTAssertNil(PeriscopeEngine.handlesSecrets(method: "POST", path: "/godot/bench", body: ["max_tokens": 3000]),
                     "only cloud calls are scanned")
    }
}
