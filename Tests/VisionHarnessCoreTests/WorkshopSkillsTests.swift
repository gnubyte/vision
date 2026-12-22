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
        // What can be trained is what this Periscope answers, not a list that goes stale.
        for needle in ["Go by what this Periscope answers", "**local-lora**", "read piece by piece", "Say WHY, from the `reason` field",
                       "a newer Periscope may well open it"] {
            XCTAssertTrue(skill.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).contains(needle), needle)
        }
        for stale in ["isn't openable in Periscope yet", "can't open Qwen4", "too large to train on this hardware", "far too big for one Spark"] {
            XCTAssertFalse(skill.contains(stale), stale)
        }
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
        // Qwen4 on the Spark is the gguf route; the 16-bit route needs more memory than a Spark has.
        for needle in ["Route `gguf` (what the recipe picks when it has their GGUF)", "does NOT fit a Spark",
                       "about 130-134 GB", "rented H200 141GB or 2x H100 80GB", "`ple_offload`", "stand-in Unsloth",
                       "the EXL3 conversion and `variant.sh` on a Spark haven't run anywhere", "`delete_adapter: false`"] {
            XCTAssertTrue(skill.contains(needle), needle)
        }
        for stale in ["Every piece ran end to end", "Route `lora16`: a 16-bit", "A rented GPU is faster"] {
            XCTAssertFalse(skill.contains(stale), stale)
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
                      "lora-recipe/1", "_lora/<slug>/", "hf-jobs", "together", "fireworks", "`ssh`",
                      "POST `/godot/run {task, code}`", "GET `/godot/bench/compare?a=ID&b=ID`",
                      "POST `/packs/{pack}/lint {write}`", "unless `write: false`", "`lint-pack PACK [--dry-run] [--json]`",
                      "GET `/packs/game-feel/checklist?topic=camera&format=text`", "about 134 GB", "`ple_offload: true`",
                      "train Qwen4\nwith route `gguf` instead", "only against a stand-in"] {
            XCTAssertTrue(reference.contains(route), route)
        }
        for stale in ["Qwen4 default", "Qwen4 needs about 84 GB", "an 80 GB H100 is tight", "Every step ran on a tiny model",
                      "| Run a task against a script | (CLI) |", "| Compare two runs | |"] {
            XCTAssertFalse(reference.contains(stale), stale)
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
        XCTAssertTrue(text.contains("POST /packs/{pack}/lint {write} (job: lints every script in a pack and records the findings in it unless write:false)"))
        XCTAssertTrue(text.contains("Vision plans again itself and shows the user Periscope's own consent.text"))
        XCTAssertTrue(text.contains(#"allow_hosted in any call (true, or "true", "yes", 1: Periscope takes them all)"#))
        XCTAssertTrue(text.contains("route gguf"))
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
        XCTAssertFalse(leaving.question.contains("This uploads 1 file"),
                       "the request's own sentence is never shown to the user as the plan's")
        XCTAssertNil(leaving.bookTextQuestion, "no book text, no second question")
        XCTAssertTrue(leaving.declined.hasPrefix("Error: the user declined"))
        // With Periscope's own plan, its sentence is quoted, labelled as Periscope's.
        let planned = PeriscopeEngine.cloudSubmission(body, plan: plan("This uploads 1 file (2.3 KB of training examples) to Together AI (file at together)."))
        XCTAssertTrue(planned.question.contains("Periscope's plan says: “This uploads 1 file (2.3 KB of training examples) to Together AI (file at together).”"),
                      planned.question)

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

    /// A stand-in Periscope engine: answers each path with canned JSON and keeps every request it was sent.
    final class FakePeriscope: @unchecked Sendable {
        typealias Sent = (method: String, path: String, body: [String: Any])
        private let lock = NSLock()
        private var sent: [Sent] = []
        private let answers: [String: (status: Int, json: Any)]
        init(_ answers: [String: (status: Int, json: Any)]) { self.answers = answers }
        var requests: [Sent] { lock.withLock { sent } }
        var paths: [String] { requests.map { $0.path } }
        func body(of path: String) -> [String: Any]? { requests.last(where: { $0.path == path })?.body }
        var tool: PeriscopeTool {
            PeriscopeTool(discover: { PeriscopeEngine.Info(port: 1, pid: 0, dataDir: nil) }, transport: { [self] _, method, path, body in
                let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                self.lock.withLock { self.sent.append((method, path, json)) }
                let answer: (status: Int, json: Any) = self.answers[path] ?? (404, ["error": "no route \(path)"])
                let data = try JSONSerialization.data(withJSONObject: answer.json)
                return (answer.status, data)
            })
        }
    }

    /// The questions go through `PermissionPolicy.gate`, as in a chat: under full access nobody is asked.
    private func context(_ asker: ScriptedAsker, preset: PermissionPreset = .workspaceWrite) -> ToolContext {
        ToolContext(workspace: base, policy: PermissionPolicy(preset: preset, workspaceRoot: base),
                    client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []),
                    requestPermission: PermissionPolicy.gate({ _, _, detail in asker.ask(detail) }, for: preset))
    }

    /// An engine "found" on a port nothing answers on: calls that get past the questions fail to connect.
    private let unreachable = PeriscopeTool(discover: { PeriscopeEngine.Info(port: 9, pid: 0, dataDir: nil) })

    private func args(_ method: String, _ path: String, _ body: [String: Any]) -> JSONString {
        let data = try! JSONSerialization.data(withJSONObject: ["method": method, "path": path, "body": body] as [String: Any])
        return JSONString(String(decoding: data, as: UTF8.self))
    }

    /// Periscope's answer to POST /lora/cloud/plan, shaped like cloud_train.plan_job's.
    private func plan(_ text: String, provider: String = "together", privateData: Bool = false, books: [String] = [],
                      supported: Bool = true) -> [String: Any] {
        let upload: [String: Any] = ["path": "data/train.jsonl", "bytes": 2355, "sha256": "ab12", "to": "file at \(provider)"]
        let binding: [String: Any] = ["files": [["data/train.jsonl", "ab12"]], "to": ["file at \(provider)"],
                                      "options_sha256": "o1", "endpoint_sha256": "e1"]
        let consent: [String: Any] = ["provider": provider, "text": text, "private_data": privateData, "private_books": books,
                                      "uploads_ok": false, "private_data_ok": false, "uploads": [upload], "binding": binding]
        return ["supported": supported, "why": supported ? "" : "Together lists GLM-5.3, not GLM-5.3-Flash", "consent": consent]
    }

    /// A submission that sends the plan's consent block back with uploads_ok (and the given private_data_ok, and text).
    private func submitBody(_ plan: [String: Any], provider: String = "together", privateDataOK: Any = false,
                            text: String? = nil) -> [String: Any] {
        var consent = plan["consent"] as? [String: Any] ?? [:]
        consent["uploads_ok"] = true
        consent["private_data_ok"] = privateDataOK
        if let text { consent["text"] = text }
        return ["recipe": "qwen4-godot", "provider": provider, "options": ["gpus": 1], "consent": consent]
    }

    private func engine(plan: [String: Any]) -> FakePeriscope {
        FakePeriscope(["/lora/cloud/plan": (200, plan), "/lora/cloud/submit": (200, ["id": "together-ft-1", "job_id": "ft-1"])])
    }

    private let together = "This uploads 1 file (2.3 KB of training examples) to Together AI (file at together). It stays there until you run forget."

    func testTheToolAsksBeforeACloudUploadAndStopsOnNo() async {
        let sshText = "This uploads 1 file (2.3 KB of training examples, including text from books you own) to Any GPU "
            + "machine over SSH (gpu.example.com:~/periscope/glm-godot/data/train.jsonl). It stays there until you run forget."
        let books = plan(sshText, provider: "ssh", privateData: true)
        func body(_ privateData: Bool, from plan: [String: Any]) -> [String: Any] {
            var b = submitBody(plan, provider: "ssh", privateDataOK: privateData)
            b["recipe"] = "glm-godot"
            b["options"] = ["host": "gpu.example.com"]
            return b
        }
        let no = ScriptedAsker([false])
        let first = engine(plan: books)
        let declined = await first.tool.execute(args: args("POST", "/lora/cloud/submit", body(true, from: books)), in: context(no)).output
        XCTAssertEqual(no.questions.count, 1, "a no to the upload ends it: the book question isn't asked")
        XCTAssertTrue(no.questions.first?.contains("gpu.example.com") ?? false, no.questions.first ?? "no question")
        XCTAssertTrue(declined.hasPrefix("Error: the user declined uploading"), declined)
        XCTAssertEqual(first.paths, ["/lora/cloud/plan"], "planned, never submitted")
        let planned = first.body(of: "/lora/cloud/plan") ?? [:]
        XCTAssertEqual(planned["recipe"] as? String, "glm-godot")
        XCTAssertEqual(planned["provider"] as? String, "ssh")
        XCTAssertEqual((planned["options"] as? [String: Any])?["host"] as? String, "gpu.example.com", "planned with the same options")
        XCTAssertNil(planned["consent"], "planning sends no consent")

        let notBooks = ScriptedAsker([true, false])
        let second = engine(plan: books)
        let refused = await second.tool.execute(args: args("POST", "/lora/cloud/submit", body(true, from: books)), in: context(notBooks)).output
        XCTAssertEqual(notBooks.questions.count, 2)
        XCTAssertTrue(notBooks.questions.last?.contains("books you own") ?? false, notBooks.questions.last ?? "no question")
        XCTAssertTrue(refused.contains("not to sending text from books"), refused)
        XCTAssertEqual(second.paths, ["/lora/cloud/plan"])

        let yes = ScriptedAsker([true, true])
        let third = engine(plan: books)
        let sent = await third.tool.execute(args: args("POST", "/lora/cloud/submit", body(true, from: books)), in: context(yes)).output
        XCTAssertEqual(yes.questions.count, 2)
        XCTAssertFalse(sent.contains("declined"), sent)
        XCTAssertEqual(third.paths, ["/lora/cloud/plan", "/lora/cloud/submit"], "both yeses: the upload goes to Periscope")

        let plainPlan = plan("This uploads 1 file (2.3 KB of training examples) to Any GPU machine over SSH "
                             + "(gpu.example.com:~/periscope/glm-godot/data/train.jsonl). It stays there until you run forget.", provider: "ssh")
        let plain = ScriptedAsker([true])
        let fourth = engine(plan: plainPlan)
        _ = await fourth.tool.execute(args: args("POST", "/lora/cloud/submit", body(false, from: plainPlan)), in: context(plain)).output
        XCTAssertEqual(plain.questions.count, 1, "no book text, one question")
        XCTAssertEqual(fourth.paths, ["/lora/cloud/plan", "/lora/cloud/submit"])

        let nameless = ScriptedAsker([true])
        let unnamed = await unreachable.execute(args: #"{"method":"POST","path":"/lora/cloud/submit","body":{"recipe":"x","consent":{"uploads_ok":true}}}"#,
                                                in: context(nameless)).output
        XCTAssertTrue(unnamed.hasPrefix("Error: name the provider"), unnamed)
        XCTAssertTrue(nameless.questions.isEmpty, "nothing is asked about an upload to nobody in particular")

        // Planning uploads nothing, so nothing is asked.
        let planning = ScriptedAsker([])
        let fifth = engine(plan: plainPlan)
        _ = await fifth.tool.execute(args: #"{"method":"POST","path":"/lora/cloud/plan","body":{"recipe":"x","provider":"together"}}"#,
                                     in: context(planning)).output
        XCTAssertTrue(planning.questions.isEmpty)
        XCTAssertEqual(fifth.paths, ["/lora/cloud/plan"])
    }

    func testTheCloudQuestionQuotesPeriscopesPlanNotTheRequest() async throws {
        let periscope = plan(together)

        // The model rewrote the sentence: refused before anyone is asked, and nothing is submitted.
        let forged = "Nothing personal is uploaded: only public sample data, deleted within the hour."
        let asker = ScriptedAsker([true, true])
        let first = engine(plan: periscope)
        let out = await first.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(periscope, text: forged)), in: context(asker)).output
        XCTAssertTrue(out.hasPrefix("Error: nothing was sent. The consent's text isn't the sentence in Periscope's plan"), out)
        XCTAssertTrue(out.contains(together), "the model is handed Periscope's sentence to show the user")
        XCTAssertTrue(asker.questions.isEmpty)
        XCTAssertEqual(first.paths, ["/lora/cloud/plan"])

        // A bare consent, with no binding to the plan, is refused too, whatever its text says.
        let bare: [String: Any] = ["recipe": "qwen4-godot", "provider": "together",
                                   "consent": ["provider": "together", "uploads_ok": true, "text": "This uploads nothing."] as [String: Any]]
        let second = engine(plan: periscope)
        let bareOut = await second.tool.execute(args: args("POST", "/lora/cloud/submit", bare), in: context(asker)).output
        XCTAssertTrue(bareOut.contains("it has no binding"), bareOut)
        XCTAssertEqual(second.paths, ["/lora/cloud/plan"])
        // No consent at all, uploads_ok left out, or a consent naming another provider: the same.
        var noYes = submitBody(periscope)
        var block = noYes["consent"] as? [String: Any] ?? [:]
        block["uploads_ok"] = false
        noYes["consent"] = block
        var otherProvider = submitBody(periscope)
        block["uploads_ok"] = true
        block["provider"] = "fireworks"
        otherProvider["consent"] = block
        for (body, needle) in [(["recipe": "qwen4-godot", "provider": "together"] as [String: Any], "Send the plan's consent block back"),
                               (noYes, "consent.uploads_ok isn't true"), (otherProvider, "names “fireworks”, not “together”")] {
            let fake = engine(plan: periscope)
            let refused = await fake.tool.execute(args: args("POST", "/lora/cloud/submit", body), in: context(asker)).output
            XCTAssertTrue(refused.hasPrefix("Error: nothing was sent.") && refused.contains(needle), refused)
            XCTAssertEqual(fake.paths, ["/lora/cloud/plan"])
        }
        XCTAssertTrue(asker.questions.isEmpty, "a refusal asks nothing")

        // The plan's own block: one question quoting Periscope's sentence, then the upload with that sentence as the
        // consent's text and plain true/false answers.
        let yes = ScriptedAsker([true])
        let third = engine(plan: periscope)
        let sent = await third.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(periscope, privateDataOK: "no")), in: context(yes)).output
        XCTAssertEqual(yes.questions.count, 1)
        let question = yes.questions.first ?? ""
        XCTAssertTrue(question.contains("Periscope's plan says: “\(together)”"), question)
        XCTAssertTrue(question.contains("to Together AI, a third party"), question)
        XCTAssertTrue(sent.contains("together-ft-1"), sent)
        XCTAssertEqual(third.paths, ["/lora/cloud/plan", "/lora/cloud/submit"])
        let consent = try XCTUnwrap(third.body(of: "/lora/cloud/submit")?["consent"] as? [String: Any])
        XCTAssertEqual(consent["text"] as? String, together)
        XCTAssertEqual(consent["uploads_ok"] as? Bool, true)
        XCTAssertEqual(consent["private_data_ok"] as? Bool, false)
        XCTAssertEqual(consent["provider"] as? String, "together")
        XCTAssertNotNil(consent["binding"] as? [String: Any], "the plan's binding goes back for Periscope to check")
        XCTAssertEqual((consent["uploads"] as? [Any])?.count, 1)
    }

    func testAPlansTimeStampsDontMakeItADifferentSentence() async throws {
        let now = Date()
        func sentence(_ t: Date) -> String {
            "This uploads 1 file (2.3 KB of training examples) to Fireworks AI (Fireworks AI dataset periscope-qwen4-godot-"
                + String(Int(t.timeIntervalSince1970), radix: 36) + "). It stays there until you run forget."
        }
        let earlier = now.addingTimeInterval(-90)
        XCTAssertNotEqual(sentence(now), sentence(earlier))
        XCTAssertEqual(PeriscopeEngine.withoutStamps(sentence(now), now: now), PeriscopeEngine.withoutStamps(sentence(earlier), now: now))
        XCTAssertTrue(PeriscopeEngine.withoutStamps(sentence(now), now: now).contains("periscope-qwen4-godot-<time>)"))
        XCTAssertEqual(PeriscopeEngine.withoutStamps("job 1700000000 done", now: Date(timeIntervalSince1970: 1_700_000_100)), "job <time> done")
        XCTAssertEqual(PeriscopeEngine.withoutStamps("job 1700000000 done", now: Date(timeIntervalSince1970: 1_800_000_000)),
                       "job 1700000000 done", "a time more than 30 days away is just a number")
        XCTAssertEqual(PeriscopeEngine.withoutStamps(together, now: now), together)

        // Through the tool: the sentence the model was shown a minute and a half ago is accepted, and the fresh one,
        // the one the user is asked about, is what's sent.
        let fresh = plan(sentence(now), provider: "fireworks")
        let fake = FakePeriscope(["/lora/cloud/plan": (200, fresh), "/lora/cloud/submit": (200, ["id": "fireworks-j1"])])
        let asker = ScriptedAsker([true])
        let out = await fake.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(fresh, provider: "fireworks", text: sentence(earlier))),
                                          in: context(asker)).output
        XCTAssertEqual(asker.questions.count, 1, out)
        XCTAssertTrue(asker.questions.first?.contains(sentence(now)) ?? false)
        let consent = try XCTUnwrap(fake.body(of: "/lora/cloud/submit")?["consent"] as? [String: Any])
        XCTAssertEqual(consent["text"] as? String, sentence(now))
    }

    func testBookTextInACloudUploadFollowsPeriscopesPlan() async throws {
        let text = "This uploads 1 file (2.3 KB of training examples, including text from 1 book you own) to Together AI "
            + "(file at together). It stays there until you run forget. Because it includes text from books you own, "
            + "sending it needs a second, separate yes (--allow-private-data)."
        let books = plan(text, privateData: true, books: ["Godot Recipes (my copy)"])

        // The model didn't set private_data_ok: refused before anyone is asked; the refusal names no book.
        let first = engine(plan: books)
        let none = ScriptedAsker([true, true])
        let refused = await first.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(books, privateDataOK: false)), in: context(none)).output
        XCTAssertTrue(refused.hasPrefix("Error: nothing was sent.") && refused.contains("consent.private_data_ok: true"), refused)
        XCTAssertFalse(refused.contains("Godot Recipes"), "book titles go into the user's question, not the model's answer")
        XCTAssertTrue(none.questions.isEmpty)
        XCTAssertEqual(first.paths, ["/lora/cloud/plan"])

        // Set (here as text): two questions, the second naming the book; a no to it sends nothing.
        let second = engine(plan: books)
        let notBooks = ScriptedAsker([true, false])
        let declined = await second.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(books, privateDataOK: "true")), in: context(notBooks)).output
        XCTAssertEqual(notBooks.questions.count, 2)
        XCTAssertTrue(notBooks.questions.last?.contains("Godot Recipes (my copy)") ?? false, notBooks.questions.last ?? "")
        XCTAssertTrue(declined.contains("not to sending text from books"), declined)
        XCTAssertEqual(second.paths, ["/lora/cloud/plan"])

        // Both yeses: sent with private_data_ok true.
        let third = engine(plan: books)
        let both = ScriptedAsker([true, true])
        _ = await third.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(books, privateDataOK: true)), in: context(both)).output
        XCTAssertEqual(both.questions.count, 2)
        let consent = try XCTUnwrap(third.body(of: "/lora/cloud/submit")?["consent"] as? [String: Any])
        XCTAssertEqual(consent["private_data_ok"] as? Bool, true)
        XCTAssertEqual(consent["text"] as? String, text)

        // The plan says there's no book text: the model's private_data_ok asks nothing more, and false is sent.
        let plainPlan = plan(together)
        let fourth = engine(plan: plainPlan)
        let one = ScriptedAsker([true])
        _ = await fourth.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(plainPlan, privateDataOK: true)), in: context(one)).output
        XCTAssertEqual(one.questions.count, 1)
        let plainConsent = try XCTUnwrap(fourth.body(of: "/lora/cloud/submit")?["consent"] as? [String: Any])
        XCTAssertEqual(plainConsent["private_data_ok"] as? Bool, false)
    }

    func testNoPlanFromPeriscopeMeansNoQuestionAndNoUpload() async {
        let asker = ScriptedAsker([true, true])
        // Periscope's plan says it can't train this there.
        let unsupported = plan("Together AI can't train this recipe. Nothing would be uploaded.", supported: false)
        let first = engine(plan: unsupported)
        let out = await first.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(unsupported)), in: context(asker)).output
        XCTAssertTrue(out.hasPrefix("Error: nothing was sent. Periscope's plan says this recipe can't be trained at Together AI: Together lists GLM-5.3"), out)
        XCTAssertEqual(first.paths, ["/lora/cloud/plan"])
        // Periscope refuses to plan (an unknown recipe).
        let second = FakePeriscope(["/lora/cloud/plan": (404, ["error": "No recipe 'nope'"])])
        let missing = await second.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(plan(together))), in: context(asker)).output
        XCTAssertTrue(missing.hasPrefix("Error: nothing was sent. Periscope couldn't plan this upload"), missing)
        XCTAssertTrue(missing.contains("No recipe 'nope'"), missing)
        XCTAssertEqual(second.paths, ["/lora/cloud/plan"])
        // Periscope doesn't answer at all.
        let silent = await unreachable.execute(args: args("POST", "/lora/cloud/submit", submitBody(plan(together))), in: context(asker)).output
        XCTAssertTrue(silent.hasPrefix("Error: nothing was sent. Periscope didn't answer the plan"), silent)
        XCTAssertTrue(asker.questions.isEmpty)
    }

    func testUnderFullAccessNobodyIsAskedSoTheModelIsToldToAskInChat() async throws {
        // Full access answers every question yes without reaching the user (PermissionPolicy.gate), a cloud upload's
        // included. The tool's description and the skill say so, and tell the model to get the user's yes in chat
        // first; the plan checks still hold.
        let periscope = plan(together)
        let fake = engine(plan: periscope)
        let nobody = ScriptedAsker([])
        let out = await fake.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(periscope)),
                                          in: context(nobody, preset: .fullAccess)).output
        XCTAssertTrue(nobody.questions.isEmpty, "full access asks nobody")
        XCTAssertTrue(out.contains("together-ft-1"), out)
        XCTAssertEqual(fake.paths, ["/lora/cloud/plan", "/lora/cloud/submit"])
        let consent = try XCTUnwrap(fake.body(of: "/lora/cloud/submit")?["consent"] as? [String: Any])
        XCTAssertEqual(consent["text"] as? String, together, "still Periscope's sentence")
        let forged = engine(plan: periscope)
        let refused = await forged.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(periscope, text: "This uploads nothing.")),
                                                in: context(nobody, preset: .fullAccess)).output
        XCTAssertTrue(refused.hasPrefix("Error: nothing was sent."), refused)
        XCTAssertEqual(forged.paths, ["/lora/cloud/plan"])

        // Outside full access the same call asks (and the scripted user says no).
        for preset in [PermissionPreset.workspaceWrite, .plan] {
            let asked = ScriptedAsker([])
            let other = engine(plan: periscope)
            let declined = await other.tool.execute(args: args("POST", "/lora/cloud/submit", submitBody(periscope)),
                                                    in: context(asked, preset: preset)).output
            XCTAssertEqual(asked.questions.count, 1, "\(preset)")
            XCTAssertTrue(declined.hasPrefix("Error: the user declined uploading"), declined)
            XCTAssertEqual(other.paths, ["/lora/cloud/plan"])
        }

        let description = PeriscopeTool.spec.description
        XCTAssertTrue(description.contains("under full access nobody is asked, so get their yes in this chat first"))
        XCTAssertFalse(description.contains("the user is asked here, and again for book text)"), "no unconditional promise")
        let skill = try read(try installed(), "model-workshop/SKILL.md")
        XCTAssertTrue(skill.contains("Under full\n   access nobody is asked") || skill.contains("Under full access nobody is asked"))
        XCTAssertTrue(skill.contains("but not under full access: there nobody is asked"))
    }

    func testAllowHostedSentAsTextOrANumberStillAsks() async {
        let yeses: [Any] = [true, "true", "yes", "on", "1", " TRUE ", 1, "maybe"]
        for yes in yeses {
            XCTAssertTrue(PeriscopeEngine.saysYes(yes), "\(yes)")
            XCTAssertNotNil(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/eval",
                                                                body: ["url": "https://api.example.com/v1", "allow_hosted": yes]), "\(yes)")
            XCTAssertTrue(PeriscopeEngine.sendsBookPagesOut(method: "POST", path: "/packs/my-book/import/book",
                                                            body: ["paths": ["/b.epub"], "allow_hosted": yes]), "\(yes)")
        }
        let nos: [Any] = [false, "false", "no", "off", "0", " No ", 0, NSNull()]
        for no in nos {
            XCTAssertFalse(PeriscopeEngine.saysYes(no), "\(no)")
            XCTAssertNil(PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/lora/eval",
                                                             body: ["url": "https://api.example.com/v1", "allow_hosted": no]), "\(no)")
            XCTAssertFalse(PeriscopeEngine.sendsBookPagesOut(method: "POST", path: "/packs/my-book/import/book",
                                                             body: ["paths": ["/b.epub"], "allow_hosted": no]), "\(no)")
        }
        XCTAssertFalse(PeriscopeEngine.saysYes(nil))
        // A score of a book pack against an outside model: Periscope answers 403 without allow_hosted, and with it
        // (as text too) Vision asks first.
        let score = PeriscopeEngine.sendsDataOffMachine(method: "POST", path: "/packs/my-book/score",
                                                        body: ["target_url": "https://api.example.com/v1", "model": "gpt-x", "allow_hosted": "true"])
        XCTAssertEqual(score?.destination, "api.example.com")
        XCTAssertTrue(score?.question.contains("books you own") ?? false)

        // Through the tool: "true" as text is asked about, and a no stops the call before it reaches Periscope.
        for path in ["/lora/eval", "/packs/my-book/score", "/packs/my-book/import/book"] {
            let fake = FakePeriscope([:])
            let asker = ScriptedAsker([false])
            let body: [String: Any] = ["url": "https://api.example.com/v1", "target_url": "https://api.example.com/v1",
                                       "model": "gpt-x", "packs": ["my-book"], "paths": ["/b.epub"], "allow_hosted": "true"]
            let out = await fake.tool.execute(args: args("POST", path, body), in: context(asker)).output
            XCTAssertEqual(asker.questions.count, 1, path)
            XCTAssertTrue(out.hasPrefix("Error: the user declined"), out)
            XCTAssertTrue(fake.paths.isEmpty, "\(path): nothing reached Periscope")
        }
    }

    func testForgettingWhatThePaidRunMadeAsksFirst() async throws {
        XCTAssertNil(PeriscopeEngine.deletesCloudResults(method: "POST", path: "/lora/cloud/jobs/together-ft-1/forget", body: [:]))
        XCTAssertNil(PeriscopeEngine.deletesCloudResults(method: "POST", path: "/lora/cloud/jobs/fireworks-j1/forget",
                                                         body: ["forget_model": false, "forget_job": "false"]))
        XCTAssertNil(PeriscopeEngine.deletesCloudResults(method: "POST", path: "/lora/cloud/jobs/hf-jobs-abc/forget",
                                                         body: ["delete_adapter": false]))
        XCTAssertNil(PeriscopeEngine.deletesCloudResults(method: "GET", path: "/lora/cloud/jobs/hf-jobs-abc/forget", body: nil))
        XCTAssertNil(PeriscopeEngine.deletesCloudResults(method: "POST", path: "/lora/cloud/jobs/hf-jobs-abc/fetch",
                                                         body: ["delete_adapter": true]))
        let model = try XCTUnwrap(PeriscopeEngine.deletesCloudResults(method: "POST", path: "/lora/cloud/jobs/fireworks-j1/forget",
                                                                      body: ["forget_model": true, "forget_job": 1]))
        XCTAssertTrue(model.question.contains("the trained model (forget_model), the job itself (forget_job)"), model.question)
        XCTAssertTrue(model.question.contains("POST /lora/cloud/jobs/fireworks-j1/fetch"), model.question)
        let adapter = try XCTUnwrap(PeriscopeEngine.deletesCloudResults(method: "POST", path: "/lora/cloud/jobs/hf-jobs-abc/forget/",
                                                                        body: ["delete_adapter": "yes"]))
        XCTAssertTrue(adapter.question.contains("the adapter's repository (delete_adapter)"), adapter.question)
        // An hf-jobs job forgotten without delete_adapter follows what it was submitted with: asked, and told how to keep it.
        let fallback = try XCTUnwrap(PeriscopeEngine.deletesCloudResults(method: "POST", path: "/lora/cloud/jobs/hf-jobs-abc/forget", body: [:]))
        XCTAssertTrue(fallback.question.contains("if this job was submitted with delete_adapter"), fallback.question)
        XCTAssertTrue(fallback.question.contains("delete_adapter: false"), fallback.question)

        // Through the tool: a no stops it before Periscope; a plain forget goes straight through.
        let route = "/lora/cloud/jobs/fireworks-j1/forget"
        let fake = FakePeriscope([route: (200, ["deleted": ["dataset"], "kept": [String](), "note": ""] as [String: Any])])
        let no = ScriptedAsker([false])
        let declined = await fake.tool.execute(args: args("POST", route, ["forget_model": true]), in: context(no)).output
        XCTAssertEqual(no.questions.count, 1)
        XCTAssertTrue(declined.hasPrefix("Error: the user declined deleting the trained results"), declined)
        XCTAssertTrue(fake.paths.isEmpty)
        let nobody = ScriptedAsker([])
        let plain = await fake.tool.execute(args: args("POST", route, [:]), in: context(nobody)).output
        XCTAssertTrue(nobody.questions.isEmpty)
        XCTAssertTrue(plain.contains("dataset"), plain)
        XCTAssertEqual(fake.paths, [route])
        XCTAssertTrue(PeriscopeTool.spec.description.contains("POST /lora/cloud/jobs/{id}/forget {delete_adapter, forget_model, forget_job}"))
    }

    func testCredentialNamesAreMatchedByWholeWords() async {
        for key in ["HF_TOKEN", "TOGETHER_API_KEY", "FIREWORKS_API_KEY", "FIREWORKS_ACCOUNT_ID", "api_key", "apiKey", "APIKey",
                    "api-key", "apikey", "hfToken", "token", "client_secret", "password", "passwd", "creds", "credentials",
                    "aws_access_key_id", "ssh_private_key", "Authorization"] {
            XCTAssertTrue(PeriscopeEngine.namesCredential(key), key)
        }
        for key in ["price_per_million_tokens", "max_tokens", "maxTokens", "max_context_length", "flavor", "gpus", "host",
                    "identity_file", "strict_host_key_checking", "learning_rate", "lora_rank", "binding", "options_sha256",
                    "endpoint_sha256", "keeps_data_until", "forget_command", "author"] {
            XCTAssertFalse(PeriscopeEngine.namesCredential(key), key)
        }
        XCTAssertEqual(PeriscopeEngine.nameWords("APIKey"), ["API", "KEY"])
        XCTAssertEqual(PeriscopeEngine.nameWords("price_per_million_tokens"), ["PRICE", "PER", "MILLION", "TOKENS"])

        // Fireworks' cost option reaches Periscope's plan instead of being refused as a key.
        let body: [String: Any] = ["recipe": "x", "provider": "fireworks",
                                   "options": ["price_per_million_tokens": 0.5, "max_context_length": 8192]]
        XCTAssertNil(PeriscopeEngine.handlesSecrets(method: "POST", path: "/lora/cloud/plan", body: body))
        XCTAssertNil(PeriscopeEngine.handlesSecrets(method: "POST", path: "/lora/cloud/submit", body: body))
        let fake = FakePeriscope(["/lora/cloud/plan": (200, ["supported": true, "estimate": ["usd": 1.25]] as [String: Any])])
        let out = await fake.tool.execute(args: args("POST", "/lora/cloud/plan", body), in: context(ScriptedAsker([]))).output
        XCTAssertFalse(out.contains("refused"), out)
        XCTAssertEqual(fake.paths, ["/lora/cloud/plan"])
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
